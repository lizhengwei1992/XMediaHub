import XCTest
@testable import XMediaHub

final class DirectedCreationTests: XCTestCase {
    func testOutputFolderMatchesWorkerCharacterAndLengthLimits() {
        for name in ["", "家庭 动画_2026-12", String(repeating: "星", count: 60)] {
            XCTAssertTrue(DirectedCreationRequest.validOutputFolder(name))
        }
        for name in ["../other", "group/episode", "task.wav", "x\ny", "🎥", String(repeating: "星", count: 61)] {
            XCTAssertFalse(DirectedCreationRequest.validOutputFolder(name))
        }
    }
    @MainActor func testLostAcknowledgementReconcilesAfterReopenWithoutDuplicateSubmit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let node = CreationConnection(sshTarget: "fixture", knownHosts: "/fixture",
                                      expectedHostname: "fixture", remoteRunner: "/runner",
                                      remoteConfig: "/config", remoteStatePath: "/state",
                                      localOutputRoot: "/outputs", remoteOutputRoot: "/outputs",
                                      directedRunner: "/directed", directedConfig: "/directed-config")
        let archive = DirectedCreationArchive(directory: root)
        let id = UUID().uuidString
        let item = DirectedCreationInput(sourceID: "source", assetID: "asset", versionID: "ver",
                                         relativePath: "one.mov", byteSize: 1, modifiedAtMS: 20,
                                         sampleDigest: String(repeating: "0", count: 64), startMS: 0, endMS: 2500)
        var intent = DirectedCreationRequest(requestID: id, libraryID: "lib", inputs: [item])
        intent.outputFolder = (UserDefaults.standard.string(forKey: "creation.outputFolder") ?? "").trimmingCharacters(in: .whitespaces)
        var accepted = 0
        let send: (CreationConnection, String, Data?) async throws -> Data = { _, action, bytes in
            if action == "submit_directed" {
                XCTAssertEqual(try JSONDecoder().decode(DirectedCreationRequest.self, from: XCTUnwrap(bytes)), intent)
                accepted += 1
                throw URLError(.timedOut)
            }
            XCTAssertEqual(action, "lookup_request")
            if accepted == 0 { return Data(#"{"found":false}"#.utf8) }
            return try JSONSerialization.data(withJSONObject: ["id":id.replacingOccurrences(of:"-",with:"").lowercased(),
                "request_id":id, "state":"succeeded", "message":"fixture"])
        }
        let store = CreationStore(archive: archive, connectionLoader: { node }, request: send)
        do { _ = try await store.submitDirected(intent); XCTFail("lost response") } catch {}
        XCTAssertEqual(store.directedHistory.first?.state,"reconciling")
        let reopened = CreationStore(archive: archive, connectionLoader: { node }, request: send)
        await reopened.refreshDirectedHistory()
        let final = try await reopened.submitDirected(intent)
        XCTAssertEqual(accepted, 1)
        XCTAssertEqual(final.state, "succeeded")
        XCTAssertEqual(reopened.directedHistory.count,1)
    }
    @MainActor func testDirectedPreviewUsesStoredRootAndCannotFallBackToLegacyStatus() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = DirectedCreationArchive(directory: directory)
        let id = UUID().uuidString
        let jobID = id.replacingOccurrences(of: "-", with: "").lowercased()
        let request = DirectedCreationRequest(requestID: id, libraryID: "library", inputs: [])
        try archive.write(DirectedCreationRecord(request: request, state: "succeeded", message: "完成", jobID: jobID,
                                                 finalVideoRelativePath: "jobs/old/final.mp4", localOutputRoot: "/original-output", createdAt: Date()))
        let node = CreationConnection(sshTarget: "fixture", knownHosts: "/fixture", expectedHostname: "fixture",
                                      remoteRunner: "/runner", remoteConfig: "/config", remoteStatePath: "/state",
                                      localOutputRoot: "/changed-output", remoteOutputRoot: "/outputs",
                                      directedRunner: "/directed", directedConfig: "/directed-config")
        var mismatched = false, lookupError = false
        var readRoots: [String] = []
        let store = CreationStore(archive: archive, connectionLoader: { node }, request: { _, action, _ in
            XCTAssertEqual(action, "lookup_request")
            if lookupError { return Data(#"{"error":"temporary lookup problem","code":"invalid"}"#.utf8) }
            return try JSONSerialization.data(withJSONObject: ["id": jobID, "request_id": mismatched ? UUID().uuidString : id,
                "state": "succeeded", "final_video_relative_path": "jobs/old/final.mp4"])
        }, mediaLoader: { connection, _, videos in
            readRoots.append(connection.localOutputRoot)
            return ([:], Dictionary(uniqueKeysWithValues: videos.map { ($0, URL(fileURLWithPath: connection.localOutputRoot).appendingPathComponent($0)) }))
        })
        await store.refresh()
        XCTAssertEqual(store.selectedDirectedID, id)
        XCTAssertEqual(store.job?.id, jobID)
        XCTAssertEqual(store.finalVideoURL?.path, "/original-output/jobs/old/final.mp4")
        XCTAssertEqual(readRoots, ["/original-output"])
        mismatched = true
        await store.refresh()
        XCTAssertNotNil(store.error)
        XCTAssertEqual(store.job?.id, jobID)
        XCTAssertEqual(readRoots.count, 1)
        lookupError = true
        await store.refresh()
        XCTAssertEqual(store.error, "temporary lookup problem")
        XCTAssertEqual(archive.load().first?.state, "succeeded")
        lookupError = false
        let otherID = UUID().uuidString
        let other = DirectedCreationRecord(request: .init(requestID: otherID, libraryID: "library", inputs: []),
                                           state: "queued", message: "等待", createdAt: Date())
        try archive.write(other)
        await store.showDirected(other)
        XCTAssertEqual(store.selectedDirectedID, otherID)
        XCTAssertNotNil(store.error)
        XCTAssertNil(store.job, "Changing tasks must discard the previous preview even when the new response fails")
        XCTAssertNil(store.finalVideoURL)
        XCTAssertNil(store.lastChecked)
    }

    @MainActor func testInvalidDraftDoesNotChangeSelectedTaskOrRequestLegacyStatus() async throws {
        let archive = DirectedCreationArchive(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let store = CreationStore(archive: archive, connectionLoader: { nil }, request: { _, _, _ in
            XCTFail("An invalid draft can't reach the worker")
            return Data()
        })
        do {
            _ = try await store.submitDirected(.init(requestID: UUID().uuidString, libraryID: "library", inputs: []))
            XCTFail("Invalid draft must be rejected")
        } catch {}
        XCTAssertNil(store.selectedDirectedID)
        XCTAssertTrue(store.directedHistory.isEmpty)
    }

    @MainActor func testLegacyNodeWithArchivedDirectedWorkStillUsesLegacyStatus() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = DirectedCreationArchive(directory: directory)
        let request = DirectedCreationRequest(requestID: UUID().uuidString, libraryID: "library", inputs: [])
        try archive.write(DirectedCreationRecord(request: request, state: "succeeded", message: "完成", createdAt: Date()))
        let node = CreationConnection(sshTarget: "fixture", knownHosts: "/fixture", expectedHostname: "fixture",
                                      remoteRunner: "/runner", remoteConfig: "/config", remoteStatePath: "/state",
                                      localOutputRoot: "/outputs", remoteOutputRoot: "/outputs")
        let store = CreationStore(archive: archive, connectionLoader: { node }, request: { _, action, _ in
            XCTAssertEqual(action, "status")
            return Data(#"{"id":"legacy","state":"succeeded"}"#.utf8)
        }, mediaLoader: { _, _, _ in ([:], [:]) })
        await store.refresh()
        XCTAssertNil(store.error)
        XCTAssertNil(store.selectedDirectedID)
        XCTAssertEqual(store.job?.id, "legacy")
        XCTAssertEqual(store.directedHistory.count, 1)
    }

}
