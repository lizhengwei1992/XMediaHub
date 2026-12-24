import Foundation
import XCTest
@testable import XMediaHub

final class WorkbenchExportTests: XCTestCase {
    @MainActor func testRestorePinnedClipsAndStreamCopyWithoutEncoding() async throws {
        guard (try? LibraryExportJob.executable("ffmpeg")) != nil, (try? LibraryExportJob.executable("ffprobe")) != nil else {
            throw XCTSkip("FFmpeg is required for the export integration check")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = root.appendingPathComponent("source")
        _ = try await DemoMediaFactory.prepare(at: media)
        let db = try CatalogDatabase(url: root.appendingPathComponent("library/catalog.sqlite"))
        let src = try db.addSource(root: media)
        _ = try db.scan(sourceID: src.id, relativeFolder: "")
        let assets = try db.assets(sourceID: src.id, folder: "")
        let image = try XCTUnwrap(assets.first { $0.kind == "image" })
        let video = try XCTUnwrap(assets.first { $0.kind == "video" })
        let first = WorkbenchExportQueue()
        first.bind(to: db)
        first.append(image, from: nil, to: nil)
        first.append(image, from: nil, to: nil)
        first.append(video, from: 200, to: Int((try XCTUnwrap(video.duration) * 1000).rounded()))
        let queue = WorkbenchExportQueue()
        queue.bind(to: db)
        XCTAssertEqual(queue.clips.count, 2)
        let destination = root.appendingPathComponent("exports")
        await queue.run(db: db, destination: destination)
        let output = try XCTUnwrap(queue.exporter.outputURL, queue.error ?? queue.exporter.errorMessage ?? "")
        let data = try Data(contentsOf: output.appendingPathComponent("manifest.json"))
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let files = try XCTUnwrap(manifest["files"] as? [[String: Any]])
        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(manifest["reencoded"] as? Bool, false)
        XCTAssertEqual(files.last?["version_id"] as? String, video.versionID)
        XCTAssertEqual(files.last?["requested_start_seconds"] as? Double, 0.2)
        XCTAssertEqual(files.last?["mode"] as? String, "stream-copy")
        try Data("changed".utf8).write(to: image.url)
        await queue.run(db: db, destination: destination)
        XCTAssertNotNil(queue.error)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path).count, 1)
    }
}
