import Foundation
import XCTest
@testable import XMediaHub

final class LibrarySearchTests: XCTestCase {
    private func fixture() -> LibrarySnapshot {
        var snapshot = LibrarySeed.empty()
        snapshot.dimensions = LibraryAnalysisImport.dimensions
        for (id, kind) in [("park", "video"), ("image", "image"), ("summary", "video")] {
            let version = "\(id)-v1"
            snapshot.assets.append(.init(id: id, name: "\(id).media", kind: kind, currentVersionID: version, isExample: true))
            snapshot.versions.append(.init(id: version, assetID: id, revision: 1, durationMS: kind == "image" ? nil : 60000, width: 1280, height: 720, byteSize: 0, fingerprint: nil, fingerprintMethod: "fixture"))
            snapshot.targets.append(.init(id: "\(id)-whole", versionID: version, kind: "whole", startMS: nil, endMS: nil))
        }
        func add(_ id: String, _ asset: String, _ dimension: String, _ text: String, _ start: Int64? = nil, _ end: Int64? = nil, selected: Bool = true) {
            let version = "\(asset)-v1", run = "run-\(id)", result = "result-\(id)"
            let targetID = start == nil ? "\(asset)-whole" : "target-\(id)"
            if start != nil { snapshot.targets.append(.init(id: targetID, versionID: version, kind: "interval", startMS: start, endMS: end)) }
            snapshot.runs.append(.init(id: run, versionID: version, recipeID: "fixture", model: "fixture", provenance: "example", state: "succeeded", createdAt: .distantPast))
            snapshot.resultSets.append(.init(id: result, runID: run, dimensionID: dimension, label: "fixture", createdAt: .distantPast))
            let value = snapshot.dimensions.first { $0.id == dimension }?.valueType == "text" ? String(decoding: try! JSONEncoder().encode(text), as: UTF8.self) : "{}"
            snapshot.observations.append(.init(id: id, resultSetID: result, targetID: targetID, text: text, valueJSON: value))
            if selected { snapshot.preferences.append(.init(versionID: version, dimensionID: dimension, resultSetID: result)) }
        }
        add("visual", "park", "description.visual", "男孩在室外玩耍，旁边停着一辆单车。", 10000, 20000)
        add("actions", "park", "event.action", "孩子骑自行车。", 10000, 20000)
        add("speech", "park", "speech.transcript", "明天一起去海边吧。", 12200, 14700)
        add("park-summary", "park", "summary.short", "家人在公园度过下午。")
        add("old", "park", "description.visual", "失效版本里的宇宙飞船。", 30000, 40000, selected: false)
        add("picture", "image", "description.visual", "海滩上的白色帆船。")
        add("summary-whole", "summary", "summary.short", "海边度假的记录。")
        add("summary-window", "summary", "description.visual", "餐厅里有人用餐。", 0, 10000)
        return snapshot
    }

    func testVisualDimensionsGroupButSpeechKeepsOwnRangeAndChannel() throws {
        let index = LibrarySearchIndex(snapshot: fixture())
        let park = try XCTUnwrap(index.search("").first { $0.asset.id == "park" })
        XCTAssertEqual(park.segments.count, 2)
        let visual = try XCTUnwrap(park.segments.first { $0.channel == "visual" })
        XCTAssertEqual(visual.observations.map(\.id), ["visual", "actions"])
        XCTAssertEqual(visual.target.startMS, 10000)
        XCTAssertEqual(visual.target.endMS, 20000)
        let speech = try XCTUnwrap(park.segments.first { $0.channel == "audio" })
        XCTAssertEqual(speech.target.startMS, 12200)
        XCTAssertEqual(speech.target.endMS, 14700)
        XCTAssertTrue(park.segments.allSatisfy { !$0.matched })
    }

    func testNaturalQueryFindsSynonymWindowWithoutHighlightingOtherChannel() throws {
        let result = try XCTUnwrap(LibrarySearchIndex(snapshot: fixture()).search("帮我找小朋友在户外玩耍的视频").first)
        XCTAssertEqual(result.asset.id, "park")
        XCTAssertEqual(result.matchedSegments.count, 1)
        XCTAssertEqual(result.matchedSegments.first?.channel, "visual")
        XCTAssertEqual(result.matchedSegments.first?.startMS, 10000)
    }

    func testTranscriptSearchAndWholeSummaryDoNotFabricateTimeEvidence() throws {
        let found = LibrarySearchIndex(snapshot: fixture()).search("海边")
        let park = try XCTUnwrap(found.first { $0.asset.id == "park" })
        XCTAssertEqual(park.matchedSegments.count, 1)
        XCTAssertEqual(park.matchedSegments.first?.channel, "audio")
        let summary = try XCTUnwrap(found.first { $0.asset.id == "summary" })
        XCTAssertTrue(summary.wholeAssetMatch)
        XCTAssertTrue(summary.matchedSegments.isEmpty)
        XCTAssertFalse(summary.segments[0].matched)
        let image = try XCTUnwrap(found.first { $0.asset.id == "image" })
        XCTAssertTrue(image.segments.isEmpty)
        XCTAssertTrue(image.wholeAssetMatch)
    }

    func testOnlyPreferredCurrentVersionEvidenceIsIndexed() throws {
        var snapshot = fixture()
        XCTAssertTrue(LibrarySearchIndex(snapshot: snapshot).search("宇宙飞船").isEmpty)
        let assetIndex = try XCTUnwrap(snapshot.assets.firstIndex { $0.id == "park" })
        snapshot.assets[assetIndex].currentVersionID = "park-v2"
        snapshot.versions.append(.init(id: "park-v2", assetID: "park", revision: 2, durationMS: 60000, width: 1280, height: 720, byteSize: 0, fingerprint: nil, fingerprintMethod: "fixture"))
        XCTAssertTrue(LibrarySearchIndex(snapshot: snapshot).search("小朋友").isEmpty)
    }

    func testExpansionMustMatchObservedConceptsNotInventedIntervals() throws {
        let index = LibrarySearchIndex(snapshot: fixture())
        let found = index.search("找适合亲子出游的片段", conceptGroups: [["男孩", "孩子"], ["室外", "户外", "公园"]])
        XCTAssertEqual(found.map(\.asset.id), ["park"])
        XCTAssertEqual(found[0].matchedSegments.first?.channel, "visual")
        XCTAssertTrue(index.search("飞船在太空战斗", conceptGroups: [["飞船", "星舰"], ["太空", "宇宙"], ["战斗", "交战"]]).isEmpty)
        XCTAssertTrue(index.search("飞船在太空战斗").isEmpty)
        XCTAssertTrue(index.search("海边", channel: "visual").first { $0.asset.id == "park" }?.matchedSegments.isEmpty ?? true)
    }

    func testSpeechPresenceAndTraditionalText() throws {
        let index = LibrarySearchIndex(snapshot: fixture())
        let talking = try XCTUnwrap(index.search("有人说话").first { $0.asset.id == "park" })
        XCTAssertEqual(talking.matchedSegments.map(\.channel), ["audio"])
        XCTAssertEqual(index.search("腳踏車").first?.asset.id, "park")
    }

    func testIndexDigestChangesForPreferredEvidenceButNotSelections() throws {
        var snapshot = fixture()
        let before = LibrarySearchIndex(snapshot: snapshot).digest
        snapshot.selections.append(.init(id: "selection", collectionID: snapshot.collections[0].id, targetID: "target-visual", observationID: "visual", reason: "保存", addedAt: Date()))
        XCTAssertEqual(before, LibrarySearchIndex(snapshot: snapshot).digest)
        snapshot.preferences.removeAll { $0.resultSetID == "result-visual" }
        XCTAssertNotEqual(before, LibrarySearchIndex(snapshot: snapshot).digest)
    }

    @MainActor
    func testRemovingSelectionPreservesEvidenceAndPersistsRevision() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xmh-search-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = fixture()
        let database = try LibraryDatabase(url: directory.appendingPathComponent("catalog.sqlite"))
        try database.save(snapshot)
        let store = LibraryStore(libraryURL: directory, seed: false)
        let observation = try XCTUnwrap(store.snapshot.observations.first { $0.id == "visual" })
        store.saveSelection(observation)
        let selection = try XCTUnwrap(store.snapshot.selections.first)
        XCTAssertTrue(store.isSelected(try XCTUnwrap(store.target(for: observation))))
        store.removeSelection(selection.id)
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.snapshot.selections.isEmpty)
        XCTAssertEqual(store.snapshot.observations, snapshot.observations)
        let reopened = LibraryStore(libraryURL: directory, seed: false)
        XCTAssertEqual(reopened.snapshot.collections[0].revision, 3)
        XCTAssertTrue(reopened.snapshot.selections.isEmpty)
    }
}
