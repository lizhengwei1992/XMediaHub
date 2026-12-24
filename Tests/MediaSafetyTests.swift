import XCTest
@testable import XMediaHub

final class MediaSafetyTests: XCTestCase {
    func testTraversalAndAbsolutePathsAreRejected() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["../outside.mp4", "/etc/hosts", "a/../../outside.mp4"] {
            XCTAssertThrowsError(try MediaPath.validate(relativePath: path, root: root, requireSMB: false, expectedMountSource: nil))
        }
    }

    func testSymlinkCannotEscapeAuthorizedRoot() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let outside = base.appendingPathComponent("outside.txt")
        try Data("private".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("escape.txt"), withDestinationURL: outside)
        XCTAssertThrowsError(try MediaPath.validate(relativePath: "escape.txt", root: root, requireSMB: false, expectedMountSource: nil))
    }

    func testLocalDirectoryCannotMasqueradeAsNAS() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("fixture".utf8).write(to: root.appendingPathComponent("sample.mp4"))
        XCTAssertThrowsError(try MediaPath.validate(relativePath: "sample.mp4", root: root, requireSMB: true, expectedMountSource: nil))
    }
}
