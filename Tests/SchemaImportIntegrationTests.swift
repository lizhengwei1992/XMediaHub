import XCTest
import CryptoKit
@testable import XMediaHub

final class SchemaImportIntegrationTests: XCTestCase {
    @MainActor
    func testRealMediaRegistrationDoesNotChangeSourcesOrInventAnalysis() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = try await DemoMediaFactory.prepare(at: root.appendingPathComponent("Originals"))
        func hashes() throws -> [String: String] {
            try sources.mapValues { url in SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined() }
        }
        let before = try hashes()
        let library = root.appendingPathComponent("Test.xmhlibrary")
        let store = LibraryStore(libraryURL: library, seed: false)
        await store.importFiles(Array(sources.values))
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.snapshot.assets.count, 3)
        XCTAssertEqual(Set(store.snapshot.assets.map(\.kind)), Set(["video", "image", "audio"]))
        XCTAssertTrue(store.snapshot.observations.isEmpty, "File import never invents AI understanding")
        XCTAssertEqual(try hashes(), before)
        let video = try XCTUnwrap(store.snapshot.assets.first { $0.kind == "video" })
        XCTAssertNotNil(store.mediaURL(for: video))
        store.saveRange(asset: video, startMS: 1000, endMS: 3000, reason: "手动选择")
        store.saveNote("人工整理", for: video)
        let reopened = LibraryStore(libraryURL: library, seed: false)
        XCTAssertEqual(reopened.snapshot.id, store.snapshot.id)
        XCTAssertEqual(reopened.snapshot.selections.count, 1)
        XCTAssertEqual(reopened.note(for: video), "人工整理")
        XCTAssertEqual(try hashes(), before, "Source selection and notes are database changes only")
        try reopened.exportCollection(to: root.appendingPathComponent("selected.json"))
        let export = try String(contentsOf: root.appendingPathComponent("selected.json"), encoding: .utf8)
        XCTAssertFalse(export.contains(root.path), "Exports contain stable references, not private absolute source paths")
        // Mutate only our disposable fixture to model a file replaced externally.
        try Data("replaced fixture".utf8).write(to: sources["video"]!)
        XCTAssertNil(reopened.mediaURL(for: video), "Old-version selections must not play replaced content")
        XCTAssertEqual(reopened.snapshot.selections.count, 1)
        XCTAssertEqual(reopened.note(for: video), "人工整理")
    }
}
