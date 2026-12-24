import Foundation
import XCTest
@testable import XMediaHub

final class LibraryMediaExportTests: XCTestCase {
    func testStreamCopyArgumentsNeverSelectEncoderAndKeepMediaMaps() {
        let args = LibraryExportJob.copyArguments(source: URL(fileURLWithPath: "/tmp/input file.mp4"), output: URL(fileURLWithPath: "/tmp/output.mov"), start: 2, end: 6, video: true)
        XCTAssertEqual(args[args.firstIndex(of: "-c")! + 1], "copy")
        XCTAssertEqual(args[args.firstIndex(of: "-ss")! + 1], "2.000000")
        XCTAssertEqual(args[args.firstIndex(of: "-t")! + 1], "4.000000")
        XCTAssertTrue(args.contains("-n")); XCTAssertTrue(args.contains("0:V?")); XCTAssertTrue(args.contains("0:a?"))
        XCTAssertFalse(args.contains("-vf")); XCTAssertFalse(args.contains("-af")); XCTAssertFalse(args.contains("-y"))
    }

    func testKeyframeExpansionAndMissingBoundaries() throws {
        let packets = [0.0, 2.0, 4.0, 6.0].map { LibraryExportPacket(stream_index: 0, pts_time: String($0), duration_time: "0.04", flags: "K_", data_hash: nil) }
        let actual = try LibraryExportJob.alignedRange(start: 2.4, end: 4.3, duration: 8, packets: packets)
        XCTAssertEqual(actual.0, 2); XCTAssertEqual(actual.1, 6)
        XCTAssertThrowsError(try LibraryExportJob.alignedRange(start: 7, end: 7.5, duration: 8, packets: packets))
        let end = try LibraryExportJob.alignedRange(start: 7, end: 8, duration: 8, packets: packets)
        XCTAssertEqual(end.0, 6); XCTAssertEqual(end.1, 8)
    }

    func testProtectedDestinationAndPinnedVersionFailure() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("xmh-export-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let original = scratch.appendingPathComponent("original.png")
        try Data("image fixture".utf8).write(to: original)
        let fp = try MediaVersion.fingerprint(original)
        var snapshot = LibrarySnapshot(id: "test", name: "Test")
        snapshot.assets = [.init(id: "a", name: "original.png", kind: "image", currentVersionID: "new-version", isExample: false)]
        snapshot.versions = [.init(id: "v", assetID: "a", revision: 1, durationMS: nil, width: 1, height: 1, byteSize: 13, fingerprint: fp, fingerprintMethod: "test")]
        snapshot.sources = [.init(id: "s", name: "Source", kind: "folder", rootPath: scratch.path)]
        snapshot.locations = [.init(id: "l", versionID: "v", sourceID: "s", relativePath: "original.png", available: true)]
        snapshot.targets = [.init(id: "t", versionID: "v", kind: "whole", startMS: nil, endMS: nil)]
        snapshot.selections = [.init(id: "pick", collectionID: "c", targetID: "t", observationID: nil, reason: "", addedAt: Date())]
        XCTAssertEqual(try LibraryExportPlan.make(snapshot: snapshot).first?.version.id, "v")
        let library = scratch.appendingPathComponent("Library.xmhlibrary")
        XCTAssertThrowsError(try LibraryExportPlan.validateDestination(scratch, snapshot: snapshot, libraryURL: library))
        XCTAssertThrowsError(try LibraryExportPlan.validateDestination(scratch.appendingPathComponent("exports"), snapshot: snapshot, libraryURL: library))
        // A symlink into the source must also be rejected.
        let alias = FileManager.default.temporaryDirectory.appendingPathComponent("xmh-export-alias-" + UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: scratch)
        defer { try? FileManager.default.removeItem(at: alias) }
        XCTAssertThrowsError(try LibraryExportPlan.validateDestination(alias.appendingPathComponent("exports"), snapshot: snapshot, libraryURL: library))
        try Data("changed".utf8).write(to: original)
        XCTAssertThrowsError(try LibraryExportPlan.make(snapshot: snapshot))
    }

    func testRealNASStreamCopyOptIn() throws {
        try realExport(startMS: 500, endMS: 3200, evidenceSuffix: "")
    }
    func testRealNASMidpointStreamCopyOptIn() throws {
        try realExport(startMS: 2500, endMS: 5200, evidenceSuffix: "-midpoint")
    }
    private func realExport(startMS: Int64, endMS: Int64, evidenceSuffix: String) throws {
        guard let path = ProcessInfo.processInfo.environment["XMH_EXPORT_REAL_LIBRARY"],
              let output = ProcessInfo.processInfo.environment["XMH_EXPORT_REAL_OUTPUT"] else {
            throw XCTSkip("Set XMH_EXPORT_REAL_LIBRARY and XMH_EXPORT_REAL_OUTPUT for isolated NAS export validation.")
        }
        let library = URL(fileURLWithPath: path)
        let db = try LibraryDatabase(url: library.appendingPathComponent("catalog.sqlite"))
        var snapshot = try XCTUnwrap(db.load())
        let asset = try XCTUnwrap(snapshot.assets.first { $0.kind == "video" && !$0.isExample })
        let target = LibraryTarget(id: "qa-export-" + UUID().uuidString, versionID: asset.currentVersionID, kind: "interval", startMS: startMS, endMS: endMS)
        snapshot.targets.append(target)
        snapshot.selections = [.init(id: "qa-selection", collectionID: snapshot.collections[0].id, targetID: target.id, observationID: nil, reason: "Read-only real export QA; snapshot only", addedAt: Date())]
        let job = LibraryExportJob(snapshot: snapshot, libraryURL: library, destinationRoot: URL(fileURLWithPath: output))
        let result = try job.run()
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: result.appendingPathComponent("manifest.json"))) as? [String: Any])
        XCTAssertEqual(manifest["state"] as? String, "completed")
        XCTAssertEqual(manifest["reencoded"] as? Bool, false)
        let record = try XCTUnwrap((manifest["files"] as? [[String: Any]])?.first)
        XCTAssertEqual(record["packet_sha256_match"] as? Bool, true)
        XCTAssertEqual(record["source_unchanged"] as? Bool, true)
        XCTAssertGreaterThan(record["verified_primary_packets"] as? Int ?? 0, 0)
        XCTAssertLessThanOrEqual(record["actual_primary_source_start_seconds"] as? Double ?? 10, Double(startMS) / 1000)
        XCTAssertGreaterThanOrEqual(record["actual_primary_source_end_seconds"] as? Double ?? 0, Double(endMS) / 1000)
        XCTAssertEqual(record["actual_primary_source_start_seconds"] as? Double ?? -10, record["aligned_start_seconds"] as? Double ?? -20, accuracy: 0.001)
        if let evidence = ProcessInfo.processInfo.environment["XMH_EXPORT_REAL_EVIDENCE"] {
            let destination = evidenceSuffix.isEmpty ? URL(fileURLWithPath: evidence) : URL(fileURLWithPath: evidence).deletingPathExtension().appendingPathExtension(evidenceSuffix + ".json")
            try JSONSerialization.data(withJSONObject: ["output": result.path, "manifest": manifest], options: [.prettyPrinted, .sortedKeys]).write(to: destination)
        }
        print("REAL_EXPORT_OUTPUT=" + result.path)
    }
}
