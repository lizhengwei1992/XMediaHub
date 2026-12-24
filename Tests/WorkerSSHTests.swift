import Foundation
import XCTest
@testable import XMediaHub

/// Argument tests never launch SSH. Pipe behavior is exercised with local processes only.
final class WorkerSSHTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("fixture".utf8).write(to: directory.appendingPathComponent("known hosts"))
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func worker(target: String = "worker@node.local", hostname: String = "node-1",
                        python: String = "/env/bin/python3", hosts: String? = nil,
                        runner: String = "/worker's jobs/runner.py", config: String = "/config.json") -> WorkerSSH {
        WorkerSSH(sshTarget: target, knownHosts: hosts ?? directory.appendingPathComponent("known hosts").path,
                  expectedHostname: hostname, python: python, runner: runner, config: config)
    }

    func testCommandPinsHostsQuotesPathsAndChecksHostnameBeforeExecution() throws {
        let args = try worker().arguments(for: "lookup_request")
        XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
        XCTAssertTrue(args.contains("GlobalKnownHostsFile=/dev/null"))
        XCTAssertTrue(args.contains("ControlPath=none"))
        XCTAssertTrue(args.contains("UserKnownHostsFile=\"\(directory.path)/known hosts\""))
        XCTAssertEqual(args.dropLast().last, "worker@node.local")
        XCTAssertEqual(args.last, #"test "$(hostname)" = 'node-1' && exec '/env/bin/python3' '/worker'"'"'s jobs/runner.py' '--config' '/config.json' 'lookup_request'"#)
        XCTAssertNoThrow(try worker(python: "python3").arguments(for: "status"))
    }

    func testRejectsMalformedDestinationsPathsAndHostFilesBeforeConnecting() throws {
        for target in ["", "@node", "u@-node", "u@@node", "u@n\n", "a b", "-oBad", "user@x;cmd", "ssh://host"] {
            XCTAssertThrowsError(try worker(target: target).arguments(for: "status"))
        }
        for bad in [worker(hostname: "node\r2"), worker(hostname: "-host"), worker(python: "bin/python"),
                    worker(runner: "/etc\n/run"), worker(config: "/cfg\u{2028}X"), worker(hosts: directory.path),
                    worker(hosts: "/dev/null"), worker(hosts: "known_hosts"), worker(hosts: "/tmp/%h")] {
            XCTAssertThrowsError(try bad.arguments(for: "status"))
        }
        let link = directory.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory.appendingPathComponent("known hosts"))
        XCTAssertThrowsError(try worker(hosts: link.path).arguments(for: "status"))
        XCTAssertThrowsError(try worker().arguments(for: "status\nextra"))
    }

    private func local(_ script: String) -> WorkerSSHProcess {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        return WorkerSSHProcess(process)
    }

    func testDrainsOutputWhileSendingLargeInputAndClosesStdin() async throws {
        let bytes = Data(repeating: 42, count: 524_288)
        let output = try await local("/bin/dd if=/dev/zero bs=4096 count=64; exec /bin/cat").run(input: bytes, timeout: 4)
        XCTAssertEqual(output.count, 262_144 + bytes.count)
        XCTAssertEqual(output.suffix(bytes.count), bytes)
        let empty = try await local("exec /bin/cat").run(input: Data(), timeout: 4)
        XCTAssertTrue(empty.isEmpty)
    }

    func testTimeoutIncludesBlockedInputAndTaskCancellationStopsProcess() async throws {
        let large = Data(repeating: 1, count: 524_288)
        do {
            _ = try await local("exec /bin/sleep 10").run(input: large, timeout: 0.2)
            XCTFail("Expected a timeout")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("暂未响应"))
        }
        let process = local("exec /bin/sleep 10")
        let request = Task { try await process.run(input: large, timeout: 4) }
        try await Task.sleep(for: .milliseconds(100))
        request.cancel()
        do {
            _ = try await request.value
            XCTFail("Expected a cancellation")
        } catch is CancellationError { }
    }

    func testDisconnectDoesNotExposeStderrAndOversizedOutputIsRejected() async throws {
        do {
            _ = try await local("echo private-detail >&2; exit 7").run(input: Data(repeating: 1, count: 524_288), timeout: 4)
            XCTFail("Unexpected success")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("退出码 7"))
            XCTAssertFalse(error.localizedDescription.contains("private-detail"))
        }
        do {
            _ = try await local("exec /bin/dd if=/dev/zero bs=4096 count=1025").run(input: Data(), timeout: 4)
            XCTFail("Unexpected success")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("超出限制"))
        }
    }
}
