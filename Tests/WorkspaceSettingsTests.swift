import XCTest
import Foundation
@testable import XMediaHub

final class WorkspaceSettingsTests: XCTestCase {
    private func directory() throws -> URL {
        // macOS Foundation keeps /var in temporaryDirectory even after resolving;
        // use a real local directory, since production rejects symlink ancestors.
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("WorkspaceSettingsTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testSavePreservesSecretAndUnknownDeploymentFieldsAndUsesPrivatePermissions() throws {
        let root = try directory(), file = root.appendingPathComponent("provider.json")
        let fixture: [String: Any] = ["provider": "deepseek", "model": "deepseek-chat", "apiKey": "fixture-secret",
                                      "future": ["deployment": 7, "enabled": true]]
        try JSONSerialization.data(withJSONObject: fixture).write(to: file)
        var document = try WorkspaceSettingsDocument(url: file)
        try document.save(["model": "deepseek-reasoner"], kind: .text)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(saved["apiKey"] as? String, "fixture-secret")
        XCTAssertEqual(saved["model"] as? String, "deepseek-reasoner")
        XCTAssertEqual((saved["future"] as? [String: Any])?["deployment"] as? Int, 7)
        let permissions = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
        XCTAssertEqual(permissions & 0o777, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["provider.json"])
    }

    func testConcurrentDeploymentUpdateIsNotOverwritten() throws {
        let file = try directory().appendingPathComponent("provider.json")
        let first = Data(#"{"provider":"deepseek","model":"first","apiKey":"fixture-key"}"#.utf8)
        let newer = Data(#"{"provider":"deepseek","model":"newer-deployment","apiKey":"new-fixture-key","new_field":true}"#.utf8)
        try first.write(to: file)
        var document = try WorkspaceSettingsDocument(url: file)
        try newer.write(to: file)
        XCTAssertThrowsError(try document.save(["model": "edited-from-stale-form"], kind: .text))
        XCTAssertEqual(try Data(contentsOf: file), newer)
    }

    func testSymlinkCannotRedirectSecretWrites() throws {
        let root = try directory(), target = root.appendingPathComponent("real.json"), link = root.appendingPathComponent("link.json")
        let sentinel = Data("do not alter".utf8)
        try sentinel.write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try WorkspaceSettingsDocument(url: link))
        XCTAssertEqual(try Data(contentsOf: target), sentinel)
    }

    func testInvalidValuesLeaveExistingConfigUntouched() throws {
        let file = try directory().appendingPathComponent("provider.json")
        let original = Data(#"{"provider":"deepseek","model":"deepseek-chat","apiKey":"fixture-key"}"#.utf8)
        try original.write(to: file)
        var document = try WorkspaceSettingsDocument(url: file)
        XCTAssertThrowsError(try document.save(["apiKey": ""], kind: .text))
        XCTAssertThrowsError(try document.save(["model": "model\ninjection"], kind: .text))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testSSHOptionsAndEmptyOptionalFieldsAreRejected() throws {
        let root = try directory(), knownHosts = root.appendingPathComponent("known_hosts")
        try Data("fixture host key".utf8).write(to: knownHosts)
        var values: [String: Any] = ["sshTarget": "-oProxyCommand=unsafe", "expectedHostname": "fixture-worker",
                                     "knownHosts": knownHosts.path, "remoteRunner": "/worker/run.py", "remoteConfig": "/worker/config.json",
                                     "remoteStatePath": "/worker/state", "localOutputRoot": "/Volumes/fixture/generated", "remoteOutputRoot": "/mnt/generated"]
        XCTAssertThrowsError(try WorkspaceSettingsDocument.validate(values, kind: .creation))
        values["sshTarget"] = "user@fixture-worker"
        XCTAssertNoThrow(try WorkspaceSettingsDocument.validate(values, kind: .creation))
        let incomplete: [String: Any] = ["batchPath": "/local/batch.json", "libraryPath": "/local/library", "sourceRoot": "/Volumes/fixture", "sshTarget": ""]
        XCTAssertThrowsError(try WorkspaceSettingsDocument.validate(incomplete, kind: .analysis))
    }
}
