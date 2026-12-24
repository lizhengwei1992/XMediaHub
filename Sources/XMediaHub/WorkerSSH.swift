import Foundation
import Darwin

/// Fixed worker command over SSH. User data goes through stdin, never the shell.
struct WorkerSSH: Sendable {
    let sshTarget: String
    let knownHosts: String
    let expectedHostname: String
    let python: String
    let runner: String
    let config: String

    func run(action: String, input: Data) async throws -> Data {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = try arguments(for: action)
        return try await WorkerSSHProcess(process).run(input: input)
    }

    func arguments(for action: String) throws -> [String] {
        func path(_ value: String) -> Bool {
            value.hasPrefix("/") && value != "/" &&
                value.rangeOfCharacter(from: .newlines.union(.controlCharacters)) == nil
        }
        func quote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
        }
        // Only an optional username and a hostname/address are accepted, never an
        // option, a URI, or a port. Keep existing SSH aliases and identity selection.
        let target = sshTarget.split(separator: "@", omittingEmptySubsequences: false)
        let host = String(target.last ?? "")
        let hostname = #"\A[A-Za-z0-9][A-Za-z0-9._-]*\z"#
        var ipv6 = in6_addr()
        guard target.count == 1 || (target.count == 2 && target[0].range(of: #"\A[A-Za-z0-9_][A-Za-z0-9._-]*\z"#, options: .regularExpression) != nil),
              !host.contains("\0"), host.range(of: hostname, options: .regularExpression) != nil || inet_pton(AF_INET6, host, &ipv6) == 1,
              expectedHostname.range(of: hostname, options: .regularExpression) != nil,
              action.range(of: #"\A[A-Za-z][A-Za-z0-9_-]*\z"#, options: .regularExpression) != nil,
              python == "python3" || path(python), path(runner), path(config) else {
            throw HubError.message("计算节点的地址、主机名或执行命令配置无效。")
        }

        // OpenSSH expands tokens and environment references even inside quotes.
        guard path(knownHosts), knownHosts.rangeOfCharacter(from: CharacterSet(charactersIn: "%$\"\\")) == nil,
              let attrs = try? FileManager.default.attributesOfItem(atPath: knownHosts),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.size] as? NSNumber)?.intValue ?? 0 > 0,
              FileManager.default.isReadableFile(atPath: knownHosts) else {
            throw HubError.message("请检查计算节点的已验证主机密钥文件。")
        }
        let command = "test \"$(hostname)\" = " + quote(expectedHostname) + " && exec " +
            [python, runner, "--config", config, action].map(quote).joined(separator: " ")
        return ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=5",
                "-o", "ServerAliveCountMax=2", "-o", "ControlPath=none", "-o", "ClearAllForwardings=yes",
                "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no", "-o", "VerifyHostKeyDNS=no",
                "-o", "GlobalKnownHostsFile=/dev/null", "-o", "KnownHostsCommand=none",
                "-o", "UserKnownHostsFile=\"\(knownHosts)\"", sshTarget, command]
    }
}

/// One process per request. Reading and writing concurrently prevents a full
/// pipe on either side from blocking the other side or bypassing the deadline.
final class WorkerSSHProcess: @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var cancelled = false
    private let finished = DispatchSemaphore(value: 0)

    init(_ process: Process) { self.process = process }

    func run(input: Data, timeout: TimeInterval = 30) async throws -> Data {
        let deadline = DispatchTime.now() + timeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do { continuation.resume(returning: try self.execute(input, deadline: deadline)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { self.cancel() }
    }

    private func cancel() {
        lock.lock()
        cancelled = true
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        lock.unlock()
        finished.signal()
    }

    private func execute(_ input: Data, deadline: DispatchTime) throws -> Data {
        let stdin = Pipe(), stdout = Pipe()
        // An early SSH disconnect must fail the write without signalling the app.
        guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw HubError.message("无法建立计算节点的输入管道。")
        }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice // May contain private diagnostics.
        let io = Transfer()
        let group = DispatchGroup()
        group.enter()
        process.terminationHandler = { _ in group.leave() }
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            do { try process.run() }
            catch { throw HubError.message("无法启动计算节点连接。") }
        }

        let queue = DispatchQueue.global(qos: .utility)
        queue.async(group: group) { io.read(stdout.fileHandleForReading) }
        queue.async(group: group) { io.write(input, to: stdin.fileHandleForWriting) }
        group.notify(queue: queue) { [finished] in finished.signal() }
        guard finished.wait(timeout: deadline) == .success else {
            cancel()
            throw HubError.message("计算节点暂未响应。远端已开始的任务可能仍在运行，请稍后刷新。")
        }
        if lock.withLock({ cancelled }) { throw CancellationError() }
        guard process.terminationStatus == 0 else {
            throw HubError.message("无法完成计算节点请求（退出码 \(process.terminationStatus)）。请检查连接与节点配置。")
        }
        guard !io.writeFailed, !io.readFailed else {
            throw HubError.message("计算节点请求或响应不完整，或返回数据超出限制。")
        }
        return io.data
    }

    /// Each side owns its fields until the dispatch group has completed.
    private final class Transfer: @unchecked Sendable {
        var data = Data()
        var readFailed = false
        var writeFailed = false

        func write(_ bytes: Data, to handle: FileHandle) {
            defer { try? handle.close() }
            do { try handle.write(contentsOf: bytes) }
            catch { writeFailed = true }
        }

        func read(_ handle: FileHandle) {
            do {
                while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
                    if data.count + chunk.count > 4 * 1024 * 1024 { readFailed = true }
                    if !readFailed { data.append(chunk) }
                }
            } catch { readFailed = true }
        }
    }
}
