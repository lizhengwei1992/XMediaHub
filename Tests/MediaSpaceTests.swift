import XCTest
import Foundation
@testable import XMediaHub

final class MediaSpaceTests: XCTestCase {
    private func directory() throws -> URL {
        // A real local path, avoiding /var and /tmp's symlink aliases.
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MediaSpaceTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func item(_ id: String = "a", relative: String = "photo.heic") -> MediaSpaceItem {
        .init(id: id, sourceID: "source", relativePath: relative, kind: "image", filename: relative, byteSize: 5, format: "HEIC", metadataStatus: "complete")
    }
    private func manifest(items: [MediaSpaceItem]? = nil, root: String = "/unmounted-synthetic-source", version: Int = 1, thumbnails: [String]? = nil) -> MediaSpaceManifest {
        let values = items ?? [item()]
        return .init(schemaVersion: version, experimentID: "synthetic-experiment", createdAt: "2026-12-03T00:00:00Z", sampleSeed: "fixture-seed", requestedCount: max(values.count, 1), candidateCount: values.count, roots: [.init(id: "source", label: "Synthetic root", macPath: root)], items: values, thumbnailRoots: thumbnails)
    }
    private func write(_ value: MediaSpaceManifest, to file: URL) throws { try JSONEncoder().encode(value).write(to: file) }

    func testUnknownMetadataAndExtraFieldsDecodeWithoutInventedValues() throws {
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest())) as? [String: Any])
        raw["futureProjection"] = ["ignored": true]
        var rows = try XCTUnwrap(raw["items"] as? [[String: Any]])
        rows[0]["captureTime"] = NSNull(); rows[0]["location"] = NSNull(); rows[0]["futureTag"] = [1, 2]
        raw["items"] = rows
        let decoded = try JSONDecoder().decode(MediaSpaceManifest.self, from: JSONSerialization.data(withJSONObject: raw))
        try decoded.validate()
        XCTAssertNil(decoded.items[0].captureTime)
        XCTAssertNil(decoded.items[0].location)
        XCTAssertNil(decoded.items[0].dayKey)
        XCTAssertEqual(decoded.items[0].captureLabel, "拍摄时间未知")
    }
    func testDatePrecisionAndTimeZoneNeverManufactureMidnightOrUTC() throws {
        let dateOnly = MediaSpaceCaptureTime(raw: "2026:08:30", localDate: "2026-08-30", timezoneStatus: "unknown", sourceTag: "fixture:date", precision: "day")
        try dateOnly.validate()
        XCTAssertEqual(dateOnly.dayKey, "2026-08-30")
        XCTAssertNil(dateOnly.clockSortKey)
        XCTAssertTrue(dateOnly.displayLabel.contains("仅日期"))
        XCTAssertFalse(dateOnly.displayLabel.contains("00:00"))
        XCTAssertEqual(dateOnly.timezoneLabel, "时区未知")
        var incorrect = dateOnly; incorrect.offsetMinutes = 480
        XCTAssertThrowsError(try incorrect.validate())
        incorrect = dateOnly; incorrect.localDateTime = "2026-08-30T00:00:00"
        XCTAssertThrowsError(try incorrect.validate())
        let badDay = MediaSpaceCaptureTime(raw: "bad day", localDate: "2026-02-30", timezoneStatus: "unknown", sourceTag: "fixture:date", precision: "day")
        XCTAssertThrowsError(try badDay.validate())
        let clock = MediaSpaceCaptureTime(raw: "2026:08:30 09:12:23", localDate: "2026-08-30", localDateTime: "2026-08-30T09:12:23", timezoneStatus: "known_offset", offsetMinutes: 480, sourceTag: "fixture:clock", precision: "second")
        try clock.validate()
        XCTAssertEqual(clock.dayKey, "2026-08-30")
        XCTAssertEqual(clock.timezoneLabel, "UTC+08:00")
    }
    func testInvalidGPSAndFutureSchemaAreRejected() throws {
        var row = item()
        row.location = .init(latitude: 91, longitude: 10, sourceTag: "fixture:gps")
        XCTAssertThrowsError(try manifest(items: [row]).validate())
        row.location = .init(latitude: 0, longitude: 0, accuracyM: -1, sourceTag: "fixture:gps")
        XCTAssertThrowsError(try manifest(items: [row]).validate())
        row.location = .init(latitude: 0, longitude: 0, sourceTag: "fixture:gps")
        XCTAssertNoThrow(try manifest(items: [row]).validate())
        XCTAssertFalse(row.location!.hasDeclaredDatum)
        XCTAssertEqual(row.location!.datumLabel, "坐标基准未声明")
        XCTAssertThrowsError(try manifest(version: 2).validate())
    }
    @MainActor
    func testZeroCoordinateEvidenceSurvivesButDoesNotAffectDefaultMapCount() async throws {
        var zero = item("zero"), nonzero = item("nonzero")
        zero.location = .init(latitude: 0, longitude: 0, altitudeM: 0, sourceTag: "fixture:camera-gps")
        nonzero.location = .init(latitude: 0, longitude: 12, sourceTag: "fixture:camera-gps")
        XCTAssertTrue(zero.location!.isValid)
        XCTAssertFalse(zero.location!.isMappable)
        XCTAssertTrue(nonzero.location!.isMappable)
        XCTAssertFalse(nonzero.location!.hasDeclaredDatum)
        XCTAssertEqual(nonzero.location!.datumLabel, "坐标基准未声明")
        let root = try directory(), file = root.appendingPathComponent("manifest.json")
        let fixture = manifest(items: [zero, nonzero])
        XCTAssertNoThrow(try fixture.validate())
        try write(fixture, to: file)
        let original = try Data(contentsOf: file)
        let store = MediaSpaceStore(manifestURL: file, activeURL: root.appendingPathComponent("absent.json"), arguments: [])
        await store.load()
        XCTAssertNil(store.error)
        XCTAssertEqual(store.locatedCount, 1)
        XCTAssertEqual(store.items.count, 2)
        XCTAssertEqual(store.items.first { $0.id == "zero" }?.location, zero.location)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }
    func testRelativeEscapesAndUnregisteredThumbnailPathsAreRejectedBeforeIO() throws {
        for path in ["../secret.jpg", "/secret.jpg", "a/../../secret.jpg", "a\\b.jpg", "a/\0b.jpg"] {
            XCTAssertThrowsError(try manifest(items: [item(relative: path)]).validate())
        }
        var row = item(); row.thumbnailPath = "/private/unknown/thumbnail.jpg"
        XCTAssertThrowsError(try manifest(items: [row]).validate())
        XCTAssertNoThrow(try manifest(items: [row], thumbnails: ["/private/unknown"]).validate())
        XCTAssertThrowsError(try manifest(items: [row], thumbnails: ["/private/unk"]).validate())
        XCTAssertThrowsError(try manifest(items: [item("same"), item("same")]).validate())
    }
    @MainActor
    func testLocalLoadGroupsDaysAndPreservesSharedSelectionWithoutScanningSource() async throws {
        let root = try directory(), file = root.appendingPathComponent("manifest.json")
        var early = item("early"), late = item("late"), dateOnly = item("date-only")
        early.captureTime = .init(raw: "early", localDate: "2026-08-30", localDateTime: "2026-08-30T09:00:00", timezoneStatus: "unknown", sourceTag: "fixture", precision: "second")
        late.captureTime = .init(raw: "late", localDate: "2026-08-30", localDateTime: "2026-08-30T17:00:00", timezoneStatus: "unknown", sourceTag: "fixture", precision: "second")
        dateOnly.captureTime = .init(raw: "date only", localDate: "2026-08-30", timezoneStatus: "unknown", sourceTag: "fixture", precision: "day")
        try write(manifest(items: [late, item("unknown"), dateOnly, early]), to: file)
        let store = MediaSpaceStore(manifestURL: file, activeURL: root.appendingPathComponent("absent.json"), arguments: [])
        await store.load()
        XCTAssertNil(store.error); XCTAssertFalse(store.isLoading)
        XCTAssertEqual(store.dayGroups.map(\.id), ["2026-08-30", "unknown-date"])
        XCTAssertEqual(store.dayGroups[0].items.map(\.id), ["early", "late", "date-only"])
        store.selectedID = "early"
        await store.load(force: true)
        XCTAssertEqual(store.selectedItem?.id, "early")
        // The declared source never exists; successful loading proves no required source scan.
        XCTAssertEqual(store.items.count, 4)
        try Data("malformed later file".utf8).write(to: file)
        await store.load() // Already loaded: idempotent, keeps selection and avoids rereading.
        XCTAssertNil(store.error)
        await store.load(force: true)
        XCTAssertNotNil(store.error)
        XCTAssertEqual(store.selectedItem?.id, "early")
        XCTAssertEqual(store.items.count, 4)
    }
    @MainActor
    func testLaunchArgumentOverridesActivePointerAndMissingArgumentIsReported() async throws {
        let root = try directory(), file = root.appendingPathComponent("manifest.json"), pointer = root.appendingPathComponent("active.json")
        try write(manifest(), to: file)
        try JSONSerialization.data(withJSONObject: ["manifestPath": "/not-a-real-manifest.json"]).write(to: pointer)
        let store = MediaSpaceStore(activeURL: pointer, arguments: ["app", "--media-space-manifest", file.path])
        await store.load()
        XCTAssertEqual(store.items.count, 1); XCTAssertNil(store.error)
        let malformed = MediaSpaceStore(activeURL: pointer, arguments: ["app", "--media-space-manifest"])
        await malformed.load()
        XCTAssertNotNil(malformed.error); XCTAssertNil(malformed.manifest)
        try JSONSerialization.data(withJSONObject: ["manifestPath": file.path, "future": true]).write(to: pointer)
        let active = MediaSpaceStore(activeURL: pointer, arguments: [])
        await active.load()
        XCTAssertEqual(active.items.count, 1); XCTAssertNil(active.error)
    }
    @MainActor
    func testActualAccessRejectsSymlinkEscapeForOriginalAndThumbnail() async throws {
        let base = try directory(), source = base.appendingPathComponent("source"), thumbnails = base.appendingPathComponent("thumbnails"), outside = base.appendingPathComponent("outside")
        for path in [source, thumbnails, outside] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        let original = source.appendingPathComponent("safe.heic"), foreign = outside.appendingPathComponent("private.heic"), thumb = thumbnails.appendingPathComponent("safe.jpg")
        for file in [original, foreign, thumb] { try Data("synthetic bytes".utf8).write(to: file) }
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("escape.heic"), withDestinationURL: foreign)
        try FileManager.default.createSymbolicLink(at: thumbnails.appendingPathComponent("escape.jpg"), withDestinationURL: foreign)
        var safe = item("safe", relative: "safe.heic"), escaping = item("escape", relative: "escape.heic")
        safe.thumbnailPath = thumb.path; escaping.thumbnailPath = thumbnails.appendingPathComponent("escape.jpg").path
        let file = base.appendingPathComponent("manifest.json")
        try write(manifest(items: [safe, escaping], root: source.path, thumbnails: [thumbnails.path]), to: file)
        let store = MediaSpaceStore(manifestURL: file, activeURL: base.appendingPathComponent("none.json"), arguments: [])
        await store.load(); XCTAssertNil(store.error)
        let safeURL = await store.sourceURL(for: safe), badURL = await store.sourceURL(for: escaping)
        let safeThumb = await store.thumbnailURL(for: safe), badThumb = await store.thumbnailURL(for: escaping)
        XCTAssertEqual(safeURL, original); XCTAssertNil(badURL)
        XCTAssertEqual(safeThumb, thumb); XCTAssertNil(badThumb)
        XCTAssertEqual(try Data(contentsOf: foreign), Data("synthetic bytes".utf8))
    }
    @MainActor
    func testManifestSymlinkIsRejectedWithoutFollowingItsContent() async throws {
        let root = try directory(), file = root.appendingPathComponent("manifest.json"), link = root.appendingPathComponent("linked.json")
        try write(manifest(), to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let store = MediaSpaceStore(manifestURL: link, activeURL: root.appendingPathComponent("none.json"), arguments: [])
        await store.load()
        XCTAssertNil(store.manifest); XCTAssertNotNil(store.error)
    }
}
