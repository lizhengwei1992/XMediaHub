import Foundation
import XCTest
@testable import XMediaHub

final class CreationWorkflowTests: XCTestCase {
    func testSceneDialogueWireContractKeepsIndependentShotsAndVoiceNotes() throws {
        let job = try CreationJob.decode(Data(#"""
        {"id":"scene-fixture","template_id":"scene-dialogue-demo-v1","state":"succeeded",
         "generation_mode":"storyboard_i2v","narration_note":"Four authored shots based on sampled source.",
         "audio_note":"Two designed voices; lip sync pending review.",
         "shots":[
           {"shot_id":"one","title":"Ready","english":"Ready?","speaker_id":"adult",
            "voice_label":"Adult voice","duration_seconds":3.5,
            "image_relative_path":"jobs/scene-fixture/one.png","video_relative_path":"jobs/scene-fixture/one.mp4",
            "audio_relative_path":"jobs/scene-fixture/one.wav"},
           {"shot_id":"two","title":"Ready","english":"Ready?","speaker_id":"child",
            "voice_label":"Child voice","duration_seconds":2.5},
           {"shot_id":"three","title":"Blow","english":"Blow bubbles.","duration_seconds":4},
           {"shot_id":"four","title":"Again","english":"Again, please!","speaker_id":"child","duration_seconds":3}
         ]}
        """#.utf8))
        XCTAssertTrue(job.isSceneDialogueDemo)
        XCTAssertFalse(job.isLegacyDemo)
        XCTAssertEqual(job.generationMode, "storyboard_i2v")
        XCTAssertEqual(job.narrationNote, "Four authored shots based on sampled source.")
        XCTAssertEqual(job.audioNote, "Two designed voices; lip sync pending review.")
        let shots = try XCTUnwrap(job.shots)
        XCTAssertEqual(shots.count, 4)
        XCTAssertEqual(shots[0].id, "one")
        XCTAssertNotEqual(shots[0].id, shots[1].id, "Identical short lines still belong to independent shots")
        XCTAssertEqual(shots[0].speakerLabel, "成人")
        XCTAssertEqual(shots[1].speakerLabel, "孩子")
        XCTAssertNil(shots[2].speakerLabel, "A silent action shot must not acquire an invented speaker")
        XCTAssertEqual(shots[0].voiceLabel, "Adult voice")
        XCTAssertEqual(shots[0].durationLabel, "3.5 秒")
        XCTAssertEqual(shots[0].audioRelativePath, "jobs/scene-fixture/one.wav")
        XCTAssertEqual(shots[3].english, "Again, please!")
    }

    func testRealSourceWireContractPreservesProvenanceAndLearning() throws {
        let data = Data(#"""
        {
          "id":"fixture-job", "template_id":"source-cartoon-english-v1",
          "state":"running", "stage":"stylizing", "progress":0.4,
          "source":{
            "asset_id":"fixture-asset", "asset_name":"Family clip.mp4",
            "relative_path":"family/original.mp4", "start_ms":1200, "end_ms":5700,
            "preview_relative_path":"jobs/fixture-job/source-preview.mp4",
            "poster_relative_path":"jobs/fixture-job/source-poster.png",
            "reason":"A simple wave.", "coverage_note":"Sampled visual evidence."
          },
          "learning":{"age":3,"topic":"Hello","goal":"Say hello when waving."},
          "shots":[{"title":"Wave","english":"Hello!","chinese":"你好！","image_relative_path":"jobs/fixture-job/frame.png"}],
          "final_video_relative_path":"jobs/fixture-job/final.mp4"
        }
        """#.utf8)
        let job = try CreationJob.decode(data)
        let source = try XCTUnwrap(job.source)
        XCTAssertEqual(source.assetId, "fixture-asset")
        XCTAssertEqual(source.displayName, "Family clip.mp4")
        XCTAssertEqual(source.startMs, 1200)
        XCTAssertEqual(source.endMs, 5700)
        XCTAssertEqual(source.rangeLabel, "00:01.200 – 00:05.700")
        XCTAssertEqual(source.durationLabel, "4.5 秒")
        XCTAssertEqual(source.previewRelativePath, "jobs/fixture-job/source-preview.mp4")
        XCTAssertEqual(source.posterRelativePath, "jobs/fixture-job/source-poster.png")
        XCTAssertNotEqual(source.previewRelativePath, source.relativePath)
        XCTAssertEqual(source.coverageNote, "Sampled visual evidence.")
        XCTAssertEqual(job.learning?.age, 3)
        XCTAssertEqual(job.learning?.goal, "Say hello when waving.")
        XCTAssertEqual(job.shots?.first?.english, "Hello!")
        XCTAssertEqual(job.finalVideoRelativePath, "jobs/fixture-job/final.mp4")
        XCTAssertFalse(job.isLegacyDemo)
    }

    func testLegacyAndIdleRecordsRemainReadableWithoutInventingSource() throws {
        let idle = try CreationJob.decode(Data(#"{"state":"idle","stage":"idle"}"#.utf8))
        XCTAssertNil(idle.source)
        XCTAssertNil(idle.learning)
        let legacy = try CreationJob.decode(Data(#"{"id":"old","template_id":"children-english-v1","state":"succeeded","stage":"complete","shots":[]}"#.utf8))
        XCTAssertTrue(legacy.isLegacyDemo)
        XCTAssertNil(legacy.source)
        let invalidRange = try CreationJob.decode(Data(#"{"state":"running","source":{"start_ms":5000,"end_ms":1000}}"#.utf8))
        XCTAssertEqual(invalidRange.source?.rangeLabel, "时间范围待确认")
        XCTAssertNil(invalidRange.source?.durationLabel)
    }

    @MainActor
    func testOneClickSubmissionContainsOnlyFixedWorkflowAndRandomSelection() throws {
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: CreationStore.submissionData()) as? [String: String])
        XCTAssertEqual(value, ["template_id": "source-cartoon-english-v1", "selection_mode": "random"])
    }

    @MainActor
    func testSubmissionReloadsDeploymentBeforeCallingWorker() async throws {
        var current = fixtureConnection(runner: "/worker/release-1/creation.py")
        var calls: [(String, String, Data?)] = []
        let store = CreationStore(archive: .init(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), connectionLoader: { current }, request: { connection, action, input in
            calls.append((connection.remoteRunner, action, input))
            return Data((action == "status" ? #"{"state":"idle"}"# : #"{"id":"new-job","state":"queued"}"#).utf8)
        }, mediaLoader: { _, _, _ in ([:], [:]) })
        await store.refresh()
        XCTAssertTrue(store.canSubmit)
        current = fixtureConnection(runner: "/worker/release-2/creation.py")
        await store.submit()
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls.last?.0, current.remoteRunner)
        XCTAssertEqual(calls.last?.1, "submit")
        let payload = try XCTUnwrap(calls.last?.2)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: payload) as? [String: String],
                       ["template_id": "source-cartoon-english-v1", "selection_mode": "random"])
        XCTAssertEqual(store.job?.state, "queued")
        XCTAssertNil(store.error)
    }

    @MainActor
    func testSameJobReplacesPublishedPreviewAndRemapsOutputRoot() async throws {
        var current = fixtureConnection()
        var sourcePath = "jobs/fixture/candidate-control.mp4"
        var finalPath: String? = nil
        var loaded: [(String, [String])] = []
        let store = CreationStore(archive: .init(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), connectionLoader: { current }, request: { _, _, _ in
            var record: [String: Any] = ["id": "fixture", "state": "running", "stage": "preparing",
                                         "source": ["preview_relative_path": sourcePath]]
            if let finalPath { record["final_video_relative_path"] = finalPath }
            return try JSONSerialization.data(withJSONObject: record)
        }, mediaLoader: { connection, _, videos in
            loaded.append((connection.localOutputRoot, videos))
            let urls = Dictionary(uniqueKeysWithValues: videos.map {
                ($0, URL(fileURLWithPath: connection.localOutputRoot).appendingPathComponent($0))
            })
            return ([:], urls)
        })
        await store.refresh()
        XCTAssertEqual(store.sourceVideoURL?.lastPathComponent, "candidate-control.mp4")
        sourcePath = "jobs/fixture/source-preview.mp4"
        finalPath = "jobs/fixture/final.mp4"
        await store.refresh()
        XCTAssertEqual(store.sourceVideoURL?.lastPathComponent, "source-preview.mp4")
        XCTAssertEqual(store.finalVideoURL?.lastPathComponent, "final.mp4")
        XCTAssertFalse(try XCTUnwrap(store.job).isComplete, "An artifact does not make a still-running task complete")
        current = fixtureConnection(root: "/fixture/new-nas-output")
        await store.refresh()
        XCTAssertEqual(store.sourceVideoURL?.path, current.localOutputRoot + "/" + sourcePath)
        XCTAssertEqual(store.finalVideoURL?.path, current.localOutputRoot + "/" + (finalPath ?? ""))
        XCTAssertEqual(Set(try XCTUnwrap(loaded.last).1), Set([sourcePath, finalPath!]))
        finalPath = nil
        await store.refresh()
        XCTAssertNil(store.finalVideoURL, "A removed artifact must not leave an unrelated cached preview")
    }

    @MainActor
    func testDisconnectedRunningJobNeverBecomesComplete() async throws {
        var connected = true
        var configured = true
        let connection = fixtureConnection()
        let store = CreationStore(archive: .init(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), connectionLoader: { configured ? connection : nil }, request: { _, _, _ in
            guard connected else { throw CreationError.message("Fixture connection unavailable") }
            return Data(#"{"id":"fixture","state":"running","stage":"restoring","progress":0.95}"#.utf8)
        }, mediaLoader: { _, _, _ in ([:], [:]) })
        await store.refresh()
        let checked = store.lastChecked
        connected = false
        await store.refresh()
        XCTAssertNotNil(store.error)
        XCTAssertEqual(store.lastChecked, checked)
        XCTAssertTrue(try XCTUnwrap(store.job).isActive)
        XCTAssertFalse(try XCTUnwrap(store.job).isComplete)
        XCTAssertFalse(store.canSubmit)
        configured = false
        await store.refresh()
        XCTAssertNil(store.connection)
        XCTAssertFalse(store.canSubmit)
        XCTAssertFalse(try XCTUnwrap(store.job).isComplete)
    }

    @MainActor
    func testRemovedConnectionBeforeClickNeverUsesCachedRunner() async throws {
        var configured = true
        var calls = 0
        let connection = fixtureConnection()
        let store = CreationStore(archive: .init(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), connectionLoader: { configured ? connection : nil }, request: { _, _, _ in
            calls += 1
            return Data(#"{"state":"idle"}"#.utf8)
        }, mediaLoader: { _, _, _ in ([:], [:]) })
        await store.refresh()
        configured = false
        await store.submit()
        XCTAssertEqual(calls, 1)
        XCTAssertNil(store.connection)
        XCTAssertNotNil(store.error)
        XCTAssertFalse(store.canSubmit)
    }

    @MainActor
    func testFailedJobWithRetainedArtifactDoesNotReportCompletion() async throws {
        let connection = fixtureConnection()
        let store = CreationStore(archive: .init(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), connectionLoader: { connection }, request: { _, _, _ in
            Data(#"{"id":"fixture","state":"failed","stage":"failed","message":"Fixture restoration failed","final_video_relative_path":"jobs/fixture/final.mp4"}"#.utf8)
        }, mediaLoader: { connection, _, videos in
            ([:], Dictionary(uniqueKeysWithValues: videos.map {
                ($0, URL(fileURLWithPath: connection.localOutputRoot).appendingPathComponent($0))
            }))
        })
        await store.refresh()
        let job = try XCTUnwrap(store.job)
        XCTAssertFalse(job.isComplete)
        XCTAssertFalse(job.isActive)
        XCTAssertEqual(job.message, "Fixture restoration failed")
        XCTAssertNotNil(store.finalVideoURL, "A retained intermediate artifact remains inspectable")
        XCTAssertTrue(store.canSubmit)
    }

    private func fixtureConnection(root: String = "/fixture/nas-output", runner: String = "/worker/creation.py") -> CreationConnection {
        CreationConnection(sshTarget: "fixture@localhost", knownHosts: "/fixture/known_hosts", expectedHostname: "fixture",
                           remoteRunner: runner, remoteConfig: "/fixture/config.json", remoteStatePath: "/fixture/latest.json",
                           localOutputRoot: root, remoteOutputRoot: "/fixture/output")
    }
}
