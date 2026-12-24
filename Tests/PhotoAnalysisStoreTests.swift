import XCTest
import ImageIO
import SwiftUI
@testable import XMediaHub

private func photoReply(_ plan: PhotoBatch, _ state: PhotoBatchResponse.State,
                        issues: [String] = [], results: [PhotoBatchResponse.Result] = []) -> PhotoBatchResponse {
    .init(libraryID: plan.libraryID, jobID: plan.jobID, model: "fixture-model", recipeVersion: "fixture-v1",
          state: state, issues: issues, results: results)
}

private func descriptionForPhoto(_ item: PhotoBatchItem) -> PhotoBatchResponse.Result {
    .init(assetID: item.assetID, versionID: item.versionID, description: "  湖边骑车  ", error: nil)
}

@MainActor
final class PhotoAnalysisStoreTests: XCTestCase {
    private struct Fixture {
        let db: CatalogDatabase
        let scope: PhotoAnalysisScope
        var job: URL { db.url.appendingPathExtension("photo-job.json") }
        var policy: URL { db.url.appendingPathExtension("policy.json") }
    }

    private func fixture(count: Int = 2) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let media = dir.appendingPathComponent("photos")
        let folder = media.appendingPathComponent("春游")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<count {
            let context = try XCTUnwrap(CGContext(data: nil, width: 16 + index, height: 12, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let url = folder.appendingPathComponent("\(index).png")
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }
        let db = try CatalogDatabase(url: dir.appendingPathComponent("catalog.sqlite"), cacheRoot: dir.appendingPathComponent("cache"))
        let source = try db.addSource(root: media)
        XCTAssertEqual(try db.scan(sourceID: source.id, relativeFolder: "").inserted, count)
        return Fixture(db: db, scope: .init(sourceID: source.id, folder: "春游"))
    }

    private func registerFace(in fixture: Fixture) throws -> String {
        let version = try XCTUnwrap(fixture.db.pendingPhotos(in: fixture.scope, limit: 1).first?.versionID)
        try fixture.db.ingestPeople(.init(format: "xmediahub.people.v1", libraryID: fixture.db.libraryID,
            runID: "test", recipe: "test", previewRoot: fixture.db.url.deletingLastPathComponent().appendingPathComponent("faces").path,
            processedVersionIDs: [version], faces: [.init(id: "face", versionID: version, bbox: [0.1, 0.2, 0.2, 0.3],
                quality: 0.9, preview: "face.jpg", embedding: nil, clusterID: "group")],
            clusters: [.init(id: "group", minimumSimilarity: 0.7)]))
        return try fixture.db.confirmPeopleGroup(groupID: "group", name: "测试姓名")
    }

    func testFirstDirectoryRenderStartsCoverageWithoutWaitingForAnotherRevision() async throws {
        let f = try fixture()
        let jobs = PhotoAnalysisStore { _, _ in
            XCTFail("Opening a folder must not invoke a worker")
            throw CancellationError()
        }
        jobs.bind(to: f.db)
        _ = NSApplication.shared
        // The offscreen AppKit AX tree can be empty. Observe the actual SwiftUI
        // button appearing instead of inspecting a state flag or a screenshot.
        struct ObserveButton: ButtonStyle {
            let appeared: () -> Void
            func makeBody(configuration: Configuration) -> some View {
                configuration.label.onAppear(perform: appeared)
            }
        }
        let appeared = expectation(description: "Show the action on first load")
        let view = NSHostingView(rootView: PhotoAnalysisEntry(db: f.db, revision: 1, busy: false, scope: f.scope)
            .environmentObject(jobs).buttonStyle(ObserveButton { appeared.fulfill() }).frame(width: 650, height: 60))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 650, height: 60),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil; window.close() }
        view.layoutSubtreeIfNeeded()
        await fulfillment(of: [appeared], timeout: 3)
    }

    func testPreflightOnlySendsSourceAndBlockedOrUncheckedBatchCannotStart() async throws {
        let f = try fixture()
        _ = try registerFace(in: f)
        var actions = [PhotoAction]()
        let store = PhotoAnalysisStore { action, plan in
            actions.append(action)
            XCTAssertEqual(plan.items.first?.context?.people?.first?.name, "测试姓名")
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: plan.request(action)) as? [String: Any])
            XCTAssertEqual(Set(wire.keys), ["libraryID", "jobID", "items"])
            XCTAssertEqual(wire["items"] as? [[String: String]], [["sourceID": plan.sourceID]])
            return photoReply(plan, .blocked, issues: ["来源未挂载"])
        }
        store.bind(to: f.db)
        store.open(f.scope)
        await store.start()
        await store.check(limit: 21)
        XCTAssertTrue(actions.isEmpty)
        await store.check(limit: 2)
        XCTAssertFalse(store.ready)
        XCTAssertEqual(store.issues, ["来源未挂载"])
        await store.start()
        XCTAssertEqual(actions, [.check])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.job.path))
    }

    func testCompletedDescriptionBecomesSearchableAndReplayIsIdempotent() async throws {
        let f = try fixture(count: 1)
        var refreshes = 0
        var actions = [PhotoAction]()
        let store = PhotoAnalysisStore { action, plan in
            actions.append(action)
            if action == .check { return photoReply(plan, .ready) }
            XCTAssertEqual(try JSONDecoder().decode(PhotoBatch.self, from: Data(contentsOf: f.job)), plan)
            XCTAssertEqual(plan.model, "fixture-model")
            XCTAssertEqual(plan.items.map(\.relativePath), ["春游/0.png"])
            return photoReply(plan, .complete, results: plan.items.map(descriptionForPhoto))
        }
        store.bind(to: f.db) { refreshes += 1 }
        store.open(f.scope)
        await store.check(limit: 1)
        XCTAssertTrue(store.ready)
        XCTAssertFalse(store.active)
        let plan = try XCTUnwrap(store.batch)
        await store.start()
        XCTAssertEqual(store.saved, 1)
        XCTAssertEqual(refreshes, 1)
        XCTAssertFalse(store.active)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.job.path))
        let item = try XCTUnwrap(plan.items.first)
        _ = try f.db.publishPhoto(descriptionForPhoto(item), batch: plan)
        let matches = try f.db.evidenceHits(text: "湖边骑车")
        XCTAssertEqual(matches.map(\.text), ["湖边骑车"])
        XCTAssertEqual(try f.db.search("骑车").map(\.versionID), [item.versionID])
        let asset = try XCTUnwrap(matches.first?.asset)
        let row = try XCTUnwrap(f.db.evidence(asset: asset).first)
        XCTAssertEqual(row.producer, plan.model)
        XCTAssertEqual(row.recipeVersion, plan.recipeVersion)
        XCTAssertEqual(try f.db.photoCoverage(in: f.scope).pending, 0)
        await store.check(limit: 1)
        await store.start()
        XCTAssertEqual(actions, [.check, .start])
    }

    func testPartialFailureKeepsTheGoodResultAndOnlyRetriesFailedPhoto() async throws {
        let f = try fixture()
        let store = PhotoAnalysisStore { action, plan in
            if action == .check { return photoReply(plan, .ready) }
            let failed = try XCTUnwrap(plan.items.dropFirst().first)
            return photoReply(plan, .complete, results: [descriptionForPhoto(try XCTUnwrap(plan.items.first)),
                .init(assetID: failed.assetID, versionID: failed.versionID, description: nil, error: "解码失败")])
        }
        store.bind(to: f.db)
        store.open(f.scope)
        await store.check(limit: 2)
        await store.start()
        XCTAssertEqual(store.processed, 2)
        XCTAssertEqual(store.saved, 1)
        XCTAssertEqual(store.failures, ["1.png · 解码失败"])
        await store.check(limit: 2)
        XCTAssertEqual(store.batch?.items.map(\.relativePath), ["春游/1.png"])
    }

    func testLostStartReplyRestoresOnlyByStatusAndStopPreservesSavedProgress() async throws {
        let f = try fixture()
        var actions = [PhotoAction]()
        let send: PhotoAnalysisStore.Send = { action, plan in
            actions.append(action)
            switch action {
            case .check: return photoReply(plan, .ready)
            case .start: throw URLError(.networkConnectionLost)
            case .status, .stop:
                let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: plan.request(action)) as? [String: Any])
                XCTAssertEqual(Set(wire.keys), ["libraryID", "jobID"])
                let first = try XCTUnwrap(plan.items.first)
                return photoReply(plan, action == .status ? .running : .stopped, results: [descriptionForPhoto(first)])
            }
        }
        let first = PhotoAnalysisStore(send: send)
        first.bind(to: f.db)
        first.open(f.scope)
        await first.check(limit: 2)
        await first.start()
        XCTAssertTrue(first.active)
        XCTAssertFalse(first.issues.isEmpty)
        let job = try XCTUnwrap(first.batch?.jobID)
        await first.start()
        await first.update(.start)
        await first.update(.check)
        XCTAssertEqual(actions, [.check, .start])
        first.bind(to: nil)

        let reopened = try CatalogDatabase(url: f.db.url)
        let restored = PhotoAnalysisStore(send: send)
        restored.bind(to: reopened)
        let deadline = ContinuousClock.now + .seconds(3)
        while (restored.processed == 0 || restored.busy) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(restored.batch?.jobID, job)
        XCTAssertEqual(restored.saved, 1)
        XCTAssertTrue(restored.active)
        await restored.update(.stop)
        XCTAssertEqual(actions, [.check, .start, .status, .stop])
        XCTAssertFalse(restored.active)
        XCTAssertEqual(restored.saved, 1)
        XCTAssertEqual(try reopened.evidenceHits(text: "湖边").count, 1)
        XCTAssertEqual(try reopened.photoCoverage(in: f.scope).pending, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.job.path))
    }

    func testChangesToFaceReviewAndScannedVersionRejectInFlightResults() async throws {
        let f = try fixture()
        let person = try registerFace(in: f)
        let store = PhotoAnalysisStore { action, plan in
            if action == .check { return photoReply(plan, .ready) }
            if action == .start { return photoReply(plan, .running) }
            return photoReply(plan, .complete, results: plan.items.map(descriptionForPhoto))
        }
        store.bind(to: f.db)
        store.open(f.scope)
        await store.check(limit: 2)
        await store.start()
        XCTAssertTrue(store.active)
        try f.db.renamePerson(id: person, name: "新姓名")
        let photo = try XCTUnwrap(f.db.pendingPhotos(in: f.scope, limit: 2).last)
        var data = try Data(contentsOf: photo.url)
        data.append(0)
        try data.write(to: photo.url)
        XCTAssertEqual(try f.db.scan(sourceID: photo.sourceID, relativeFolder: "春游").updated, 1)
        await store.update()
        XCTAssertEqual(store.failures.count, 2)
        XCTAssertEqual(store.saved, 0)
        XCTAssertEqual(try f.db.photoCoverage(in: f.scope).pending, 2)
        XCTAssertTrue(try f.db.search("湖边").isEmpty)
    }

    func testSwitchingLibrariesIgnoresLateResponsesAndPreservesOriginalCheckpoint() async throws {
        let first = try fixture(count: 1), second = try fixture(count: 1)
        let started = expectation(description: "submission sent")
        let gate = AsyncStream<Void>.makeStream()
        let store = PhotoAnalysisStore { action, plan in
            if action == .check { return photoReply(plan, .ready) }
            started.fulfill()
            for await _ in gate.stream { break }
            return photoReply(plan, .complete, results: plan.items.map(descriptionForPhoto))
        }
        store.bind(to: first.db)
        store.open(first.scope)
        await store.check(limit: 1)
        let submit = Task { await store.start() }
        await fulfillment(of: [started], timeout: 3)
        store.bind(to: second.db)
        gate.continuation.finish()
        await submit.value
        XCTAssertNil(store.batch)
        XCTAssertFalse(store.active)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.job.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.job.path))
        XCTAssertEqual(try first.db.photoCoverage(in: first.scope).described, 0)
        XCTAssertEqual(try second.db.photoCoverage(in: second.scope).described, 0)
    }

    func testDisabledFieldStopsSubmissionEvenAfterSuccessfulCheck() async throws {
        let f = try fixture()
        var actions = [PhotoAction]()
        let store = PhotoAnalysisStore { action, plan in
            actions.append(action)
            return photoReply(plan, .ready)
        }
        store.bind(to: f.db)
        store.open(f.scope)
        await store.check(limit: 2)
        XCTAssertTrue(store.ready)
        try Data(#"{"disabled":["visual.description"]}"#.utf8).write(to: f.policy)
        await store.start()
        XCTAssertFalse(store.active)
        XCTAssertFalse(store.issues.isEmpty)
        await store.check(limit: 2)
        XCTAssertFalse(store.ready)
        XCTAssertEqual(actions, [.check])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.job.path))
    }

    func testUnexpectedResultRejectsWholePayloadButAllowsStatusRecovery() async throws {
        let f = try fixture()
        let store = PhotoAnalysisStore { action, plan in
            if action == .check { return photoReply(plan, .ready) }
            var results = plan.items.map(descriptionForPhoto)
            if action == .start {
                let last = try XCTUnwrap(results.popLast())
                results.append(.init(assetID: last.assetID, versionID: "other-version", description: "过期描述", error: nil))
            }
            return photoReply(plan, .complete, results: results)
        }
        store.bind(to: f.db)
        store.open(f.scope)
        await store.check(limit: 2)
        await store.start()
        XCTAssertTrue(store.active)
        XCTAssertFalse(store.issues.isEmpty)
        XCTAssertEqual(try f.db.photoCoverage(in: f.scope).described, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.job.path))
        await store.update()
        XCTAssertFalse(store.active)
        XCTAssertEqual(store.saved, 2)
        XCTAssertEqual(try f.db.photoCoverage(in: f.scope).described, 2)
        XCTAssertTrue(try f.db.search("过期描述").isEmpty)
    }

    func testCorruptCheckpointBlocksOnlyItsOwnLibraryAndIsPreserved() async throws {
        let first = try fixture(count: 1), second = try fixture(count: 1)
        let bytes = Data("incomplete".utf8)
        try bytes.write(to: first.job)
        let store = PhotoAnalysisStore { _, plan in
            XCTAssertEqual(plan.libraryID, second.db.libraryID)
            return photoReply(plan, .ready)
        }
        store.bind(to: first.db)
        store.open(first.scope)
        await store.check(limit: 1)
        XCTAssertFalse(store.ready)
        XCTAssertFalse(store.issues.isEmpty)
        XCTAssertEqual(try Data(contentsOf: first.job), bytes)
        store.bind(to: second.db)
        XCTAssertTrue(store.issues.isEmpty)
        store.open(second.scope)
        await store.check(limit: 1)
        XCTAssertTrue(store.ready)
    }
}
