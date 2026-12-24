import XCTest
import CryptoKit
import AVFoundation
@testable import XMediaHub

final class VoiceCloningTests: XCTestCase {
    var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    func manifest(samples: [VoiceCloningManifest.Sample]? = nil, groups: [VoiceCloningManifest.Group]? = nil,
                  sources: [VoiceCloningManifest.Source]? = nil, batchID: String = "batch-a") -> VoiceCloningManifest {
        .init(format: "xmediahub.voice-seeds.v1", batchID: batchID, createdAt: "2026-12-04", title: "测试声音", sourceLabel: "测试来源",
              method: "test", coverage: .init(videoCount: 1, analyzedSeconds: 60, description: "仅覆盖测试区间"),
              sources: sources ?? [.init(id: "source-a", relativePath: "source.mp4", fileSize: 3, durationMs: 60000)],
              groups: groups ?? [.init(id: "group-a", sampleIDs: ["a", "b"])], samples: samples ?? [sample("a"), sample("b")])
    }
    func sample(_ id: String, start: Int = 1000, path: String? = nil) -> VoiceCloningManifest.Sample {
        .init(id: id, sourceID: "source-a", startMs: start, endMs: start + 4000, audioRelativePath: path ?? "\(id).wav", transcript: "测试",
              quality: .init(tier: "good", reasons: ["自动估计"], metrics: ["signal": 3.2], overlap: "unknown", method: "test-quality"))
    }
    func batch(_ manifest: VoiceCloningManifest? = nil) -> VoiceCloningBatch {
        .init(manifest: manifest ?? self.manifest(), configuration: .init(manifestPath: directory.appendingPathComponent("manifest.json").path, sourceRoot: directory.path))
    }
    @MainActor func store(_ library: String = "library-a") -> VoiceCloningStore {
        let store = VoiceCloningStore(root: directory, configurationURL: directory.appendingPathComponent("config.json"))
        store.bind(libraryID: library)
        return store
    }

    @MainActor func testRefreshingUsesSelectedVoiceBatchAndNeverImportsAnotherLibrary() async throws {
        let first = store()
        let a = directory.appendingPathComponent("a.json")
        let b = directory.appendingPathComponent("b.json")
        try JSONEncoder().encode(manifest()).write(to: a)
        try JSONEncoder().encode(manifest(batchID: "batch-b")).write(to: b)
        await first.importManifest(a, sourceRoot: directory)
        await first.importManifest(b, sourceRoot: directory)
        XCTAssertNil(first.error)
        first.selectBatch("batch-a")
        let reopened = store()
        await reopened.refresh()
        XCTAssertNil(reopened.error)
        XCTAssertEqual(reopened.batch?.id, "batch-a")
        reopened.bind(libraryID: "library-b")
        XCTAssertNil(reopened.notice)
        await reopened.refresh()
        XCTAssertTrue(reopened.batches.isEmpty)
        XCTAssertNil(reopened.batch)
        XCTAssertNil(reopened.error)
        reopened.bind(libraryID: "library-a")
        XCTAssertEqual(reopened.batch?.id, "batch-a")
    }

    @MainActor func testIgnoredPersonRemainsFilterableAndOldFeedbackClearsOnSwitch() throws {
        let first = store()
        try first.ingest(batch())
        try first.confirm(sampleIDs: ["a"], person: .init(id: "adult", name: "家人"))
        try first.ignore(["a"], ignored: true)
        XCTAssertEqual(first.voicePeople.map(\.id), ["adult"])
        XCTAssertEqual(first.groups(filter: .ignored, personID: "adult").flatMap(\.samples).map(\.id), ["a"])
        try first.ingest(batch(manifest(batchID: "batch-b")))
        first.error = "old"
        first.selectBatch("batch-a")
        XCTAssertNil(first.notice)
        XCTAssertNil(first.error)
    }

    @MainActor func testMutedAuditionEndsReplaysAndUnloadsOnFailure() async throws {
        let url = directory.appendingPathComponent("a.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 5456))
        audio.frameLength = audio.frameCapacity
        audio.floatChannelData?[0].update(repeating: 0, count: Int(audio.frameLength))
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: audio)
        let audition = VoiceCloningAudioPlayer()
        audition.player.isMuted = true
        defer { audition.stop() }
        await audition.toggle(sample("a"), batch: batch())
        XCTAssertNil(audition.error)
        let end = Date().addingTimeInterval(5)
        while audition.playing, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(audition.playing)
        XCTAssertEqual(audition.elapsed, 0.341, accuracy: 0.002)
        await audition.toggle(sample("a"), batch: batch())
        XCTAssertTrue(audition.playing)
        let item = try XCTUnwrap(audition.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
        let deadline = Date().addingTimeInterval(1)
        while audition.player.currentItem != nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(audition.playing)
        XCTAssertNotNil(audition.error)
        XCTAssertNil(audition.player.currentItem)
        audition.stop()
        XCTAssertNil(audition.error)
        XCTAssertEqual(audition.elapsed, 0)
    }

    @MainActor func testReviewSurvivesReimportAndRestartWithoutChangingQuality() throws {
        let first = store(); try first.ingest(batch())
        try first.confirm(sampleIDs: ["a", "b"], person: .init(id: "child", name: "测试人物"))
        try first.ingest(batch())
        let second = store()
        XCTAssertEqual(second.groups().count, 1)
        XCTAssertEqual(second.groups().first?.personID, "child")
        XCTAssertEqual(second.groups().first?.samples.count, 2)
        XCTAssertEqual(second.batch?.manifest.samples.first?.quality.overlap, "unknown")
        XCTAssertEqual(second.batch?.manifest.samples.first?.quality.label, "自动评估较好")
        XCTAssertEqual(second.batch?.manifest.samples.first?.quality.overlapLabel, "重叠人声尚未确认")
    }

    @MainActor func testSeparateIgnoreRestoreAndLibraryIsolation() throws {
        let first = store(); try first.ingest(batch())
        try first.confirm(sampleIDs: ["a", "b"], person: .init(id: "adult", name: "测试人物"))
        try first.separate("b")
        XCTAssertEqual(first.groups().count, 2)
        XCTAssertNil(first.review("b").personID)
        try first.ignore(["b"], ignored: true)
        XCTAssertEqual(first.groups().flatMap(\.samples).map(\.id), ["a"])
        XCTAssertEqual(first.groups(ignored: true).flatMap(\.samples).map(\.id), ["b"])
        try first.ignore(["b"], ignored: false)
        XCTAssertEqual(first.groups().count, 2)
        first.bind(libraryID: "library-b"); try first.ingest(batch())
        XCTAssertNil(first.review("a").personID)
        first.bind(libraryID: "library-a")
        XCTAssertEqual(first.review("a").personID, "adult")
        XCTAssertTrue(first.review("b").isolated)
    }

    @MainActor func testRefreshFillsMissingSingleSpeakerEvidenceWithoutChangingReviews() async throws {
        let first = store()
        var legacy = clean("a")
        legacy.quality.singleSpeaker = nil
        legacy.audioSHA256 = String(repeating: "a", count: 64)
        let original = batch(manifest(samples: [legacy, sample("b")]))
        try first.ingest(original)
        try first.confirm(sampleIDs: ["a"], person: .init(id: "adult", name: "家人"))
        let before = first.state?.reviews
        var enriched = legacy
        enriched.quality.singleSpeaker = "supported"
        let update = batch(manifest(samples: [enriched, sample("b")]))
        try JSONEncoder().encode(update.manifest).write(to: URL(fileURLWithPath: update.configuration.manifestPath))
        await first.refresh()
        XCTAssertNil(first.error)
        XCTAssertEqual(first.batch, update)
        let reopened = store()
        XCTAssertEqual(reopened.state?.reviews, before)
        XCTAssertEqual(reopened.groups(filter: .clean).flatMap(\.samples).map(\.id), ["a"])
        XCTAssertThrowsError(try reopened.ingest(original))
        var conflicting = enriched
        conflicting.quality.singleSpeaker = "multiple"
        XCTAssertThrowsError(try reopened.ingest(batch(manifest(samples: [conflicting, sample("b")]))))
        var swapped = enriched
        swapped.audioSHA256 = String(repeating: "b", count: 64)
        XCTAssertFalse(legacy.canRefresh(with: swapped))
        swapped = enriched
        swapped.recognition = recognition("matched", person: "other")
        XCTAssertFalse(legacy.canRefresh(with: swapped))
        legacy.audioSHA256 = nil
        enriched.audioSHA256 = nil
        XCTAssertFalse(legacy.canRefresh(with: enriched))
        XCTAssertEqual(reopened.state?.reviews, before)
        XCTAssertEqual(reopened.batch, update)
    }

    @MainActor func testChangedSampleAndSourceCannotStealReview() throws {
        let first = store(); try first.ingest(batch())
        try first.confirm(sampleIDs: ["a"], person: .init(id: "adult", name: "测试人物"))
        XCTAssertThrowsError(try first.ingest(batch(manifest(samples: [sample("a", start: 10000), sample("b")]))))
        let changed = manifest(sources: [.init(id: "source-a", relativePath: "another.mp4", fileSize: 3, durationMs: 60000)])
        XCTAssertThrowsError(try first.ingest(batch(changed)))
        XCTAssertEqual(first.review("a").personID, "adult")
        XCTAssertEqual(first.batch?.manifest.sources.first?.relativePath, "source.mp4")
    }

    @MainActor func testCanonicalPeopleMergeDisplayWithoutRewritingReviews() throws {
        let first = store(); try first.ingest(batch())
        try first.confirm(sampleIDs: ["a"], person: .init(id: "old", name: "旧名"))
        try first.confirm(sampleIDs: ["b"], person: .init(id: "current", name: "新名"))
        first.canonicalPeople = ["old": .init(id: "current", name: "新名"), "current": .init(id: "current", name: "新名")]
        XCTAssertEqual(first.groups().count, 1)
        XCTAssertEqual(first.groups().first?.title, "新名")
        XCTAssertEqual(first.review("a").personID, "old")
    }

    func testRejectsPathTraversalMissingGroupMembershipAndOutOfRangeSamples() throws {
        for path in ["../outside.wav", "/outside.wav", "x/../../outside.wav", "x\\outside.wav", "x//y.wav"] {
            XCTAssertThrowsError(try manifest(samples: [sample("a", path: path), sample("b")]).validate())
        }
        XCTAssertThrowsError(try manifest(groups: [.init(id: "g", sampleIDs: ["a"])]).validate())
        XCTAssertThrowsError(try manifest(samples: [sample("a", start: 59000), sample("b")]).validate())
    }

    func testSourceSizeAndSymlinkEscapeAreChecked() throws {
        try Data([1, 2, 3]).write(to: directory.appendingPathComponent("source.mp4"))
        XCTAssertEqual(try VoiceCloningPaths.source(sample("a"), batch: batch()).lastPathComponent, "source.mp4")
        try Data([1]).write(to: directory.appendingPathComponent("source.mp4"))
        XCTAssertThrowsError(try VoiceCloningPaths.source(sample("a"), batch: batch()))
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("escape"), withDestinationURL: directory.deletingLastPathComponent())
        XCTAssertThrowsError(try VoiceCloningPaths.resolve("escape/outside.wav", root: directory))
    }

    func testAudioHashRejectsChangedBytesAndOldManifestStillDecodes() throws {
        let data = Data([1, 2, 3, 4])
        try data.write(to: directory.appendingPathComponent("a.wav"))
        var signed = sample("a")
        signed.audioSHA256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(try VoiceCloningPaths.audio(signed, batch: batch()).lastPathComponent, "a.wav")
        try Data([4, 3, 2, 1]).write(to: directory.appendingPathComponent("a.wav"))
        XCTAssertThrowsError(try VoiceCloningPaths.audio(signed, batch: batch()))
        let old = try JSONDecoder().decode(VoiceCloningManifest.self, from: JSONEncoder().encode(manifest()))
        XCTAssertNil(old.samples.first?.audioSHA256)
        XCTAssertNoThrow(try old.validate())
    }

    @MainActor func testRefreshCannotRemovePreviouslyReviewedSampleFromSameBatch() throws {
        let first = store(); try first.ingest(batch())
        try first.confirm(sampleIDs: ["a"], person: .init(id: "adult", name: "测试人物"))
        let reduced = manifest(samples: [sample("b")], groups: [.init(id: "g", sampleIDs: ["b"])])
        XCTAssertThrowsError(try first.ingest(batch(reduced)))
        XCTAssertEqual(first.batch?.manifest.samples.count, 2)
    }

    @MainActor func testEmptyRealBatchHasNoInventedCandidates() throws {
        let first = store()
        try first.ingest(batch(manifest(samples: [], groups: [])))
        XCTAssertTrue(first.groups().isEmpty)
        XCTAssertTrue(first.groups(ignored: true).isEmpty)
    }

    func recognition(_ status: String, person: String? = nil, score: Double = 0.71, margin: Double = 0.15,
                     count: Int = 3, reference: String = "reference-snapshot-1") -> VoiceCloningManifest.Recognition {
        .init(status: status, personID: person, personName: person == nil ? nil : "旧姓名", score: score, margin: margin,
              referenceCount: count, referenceSetID: reference, method: "test-cosine", reasons: ["仅为测试建议"])
    }
    func recognized(_ id: String, _ status: String, person: String? = nil) -> VoiceCloningManifest.Sample {
        var value = sample(id)
        value.recognition = recognition(status, person: person)
        return value
    }

    func testRecognitionValidationAndLegacyCompatibility() throws {
        XCTAssertNoThrow(try recognition("matched", person: "person-a").validate())
        XCTAssertNoThrow(try recognition("unknown", score: -1, margin: -2, count: 0).validate())
        for invalid in [
            recognition("matched"), recognition("unknown", person: "person-a"),
            recognition("suggested", person: " "), recognition("unverified", person: "p"),
            recognition("matched", person: "p", score: 1.01), recognition("matched", person: "p", score: .nan),
            recognition("suggested", person: "p", margin: 2.01), recognition("unknown", margin: -.infinity),
            recognition("unknown", count: -1), recognition("matched", person: "p", count: 0),
            recognition("matched", person: "p", reference: " ")
        ] { XCTAssertThrowsError(try invalid.validate()) }
        let legacy = try JSONDecoder().decode(VoiceCloningManifest.self, from: JSONEncoder().encode(manifest()))
        XCTAssertNil(legacy.samples.first?.recognition)
        XCTAssertNoThrow(try legacy.validate())
        var invalidSample = sample("a")
        invalidSample.recognition = recognition("unknown", person: "not-allowed")
        XCTAssertThrowsError(try manifest(samples: [invalidSample, sample("b")]).validate())
    }

    @MainActor func testMachineMatchesAndSuggestionsNeverBecomeHumanReferences() throws {
        let first = store()
        let incoming = batch(manifest(samples: [recognized("a", "matched", person: "p"), recognized("b", "suggested", person: "p"), recognized("c", "unknown")],
                                      groups: [.init(id: "one-machine-group", sampleIDs: ["a", "b", "c"])]))
        try first.ingest(incoming)
        XCTAssertEqual(first.groups().map(\.identityStatus), [.suggested, .unknown, .matched])
        XCTAssertEqual(Set(first.groups(filter: .pending).flatMap(\.samples).map(\.id)), ["b", "c"])
        XCTAssertEqual(first.groups(filter: .identified).flatMap(\.samples).map(\.id), ["a"])
        XCTAssertNil(first.groups(filter: .identified).first?.personID)
        XCTAssertEqual(first.groups(filter: .identified).first?.suggestedPersonID, "p")
        XCTAssertTrue(first.confirmedReferenceSampleIDs.isEmpty)
        XCTAssertTrue(first.state?.reviews.isEmpty == true)
        XCTAssertEqual(first.identityCounts[.matched], 1)
        try first.confirm(sampleIDs: ["a"], person: .init(id: "corrected", name: "人工更正"))
        try first.ingest(incoming)
        XCTAssertEqual(first.identityLabel(for: incoming.manifest.samples[0]), "人工确认 · 人工更正")
        XCTAssertEqual(first.confirmedReferenceSampleIDs, ["a"])
        XCTAssertEqual(first.identityCounts[.confirmed], 1)
        XCTAssertNil(first.identityCounts[.matched])
    }

    @MainActor func testMovingMatchedSampleOutSuppressesSuggestionAcrossRestart() throws {
        let incoming = batch(manifest(samples: [recognized("a", "matched", person: "p"), sample("b")]))
        let first = store(); try first.ingest(incoming); try first.separate("a")
        try first.ignore(["a"], ignored: true)
        XCTAssertEqual(first.groups(filter: .ignored).first?.identityStatus, .unknown)
        try first.ignore(["a"], ignored: false)
        let reopened = store(); try reopened.ingest(incoming)
        let moved = reopened.groups(filter: .pending).first { $0.samples.contains { $0.id == "a" } }
        XCTAssertEqual(moved?.identityStatus, .unknown)
        XCTAssertNil(moved?.suggestedPersonID)
        XCTAssertTrue(reopened.groups(filter: .identified).isEmpty)
        XCTAssertTrue(reopened.confirmedReferenceSampleIDs.isEmpty)
    }

    @MainActor func testCanonicalRecognitionNamesMergeWithoutConflatingManualStatus() throws {
        let first = store()
        let incoming = batch(manifest(samples: [recognized("a", "matched", person: "old"), recognized("b", "matched", person: "new"),
                                               recognized("c", "suggested", person: "old"), recognized("d", "matched", person: "old")],
                                      groups: [.init(id: "machine", sampleIDs: ["a", "b", "c", "d"])]))
        try first.ingest(incoming)
        try first.confirm(sampleIDs: ["d"], person: .init(id: "old", name: "旧名"))
        first.canonicalPeople = ["old": .init(id: "new", name: "新名字"), "new": .init(id: "new", name: "新名字")]
        let groups = first.groups()
        XCTAssertEqual(groups.count, 3)
        XCTAssertEqual(groups.first?.title, "可能是新名字")
        XCTAssertEqual(groups.first?.suggestedPersonID, "new")
        XCTAssertEqual(groups.first(where: { $0.identityStatus == .matched })?.samples.count, 2)
        XCTAssertEqual(groups.first(where: { $0.identityStatus == .confirmed })?.samples.map(\.id), ["d"])
        XCTAssertEqual(first.confirmedReferenceSampleIDs, ["d"])
        XCTAssertEqual(first.referencedPersonIDs, ["old", "new"])
    }

    @MainActor func testNewRecognitionBatchPreservesOldHumanReviewsAndSnapshot() throws {
        let first = store(); try first.ingest(batch())
        try first.confirm(sampleIDs: ["a"], person: .init(id: "p", name: "已标人物"))
        let fresh = batch(manifest(samples: [recognized("c", "matched", person: "p"), recognized("d", "unknown")],
                                   groups: [.init(id: "new", sampleIDs: ["c", "d"])], batchID: "batch-new"))
        try first.ingest(fresh)
        XCTAssertEqual(first.batches.count, 2)
        XCTAssertEqual(first.confirmedReferenceSampleIDs, ["a"])
        XCTAssertEqual(first.batch?.manifest.samples.first?.recognition?.referenceSetID, "reference-snapshot-1")
        first.selectBatch("batch-a")
        XCTAssertEqual(first.review("a").personName, "已标人物")
        XCTAssertEqual(first.identityCounts[.confirmed], 1)
        let reopened = store(); reopened.selectBatch("batch-new")
        XCTAssertEqual(reopened.identityCounts[.matched], 1)
        XCTAssertEqual(reopened.confirmedReferenceSampleIDs, ["a"])
        var revised = recognized("c", "matched", person: "p")
        revised.recognition = recognition("matched", person: "p", reference: "reference-snapshot-2")
        let changed = batch(manifest(samples: [revised, recognized("d", "unknown")], groups: [.init(id: "new", sampleIDs: ["c", "d"])], batchID: "batch-new"))
        XCTAssertThrowsError(try reopened.ingest(changed))
        XCTAssertEqual(reopened.batch?.manifest.samples.first?.recognition?.referenceSetID, "reference-snapshot-1")
    }

    func clean(_ id: String, status: String = "matched", person: String = "adult") -> VoiceCloningManifest.Sample {
        var value = recognized(id, status, person: person)
        value = .init(id: value.id, sourceID: value.sourceID, startMs: value.startMs, endMs: value.endMs,
            audioRelativePath: value.audioRelativePath, transcript: value.transcript,
            quality: .init(tier: "good", reasons: ["模型评估"], metrics: [:], overlap: "not_detected", method: "test", singleSpeaker: "supported"),
            recognition: value.recognition)
        return value
    }

    @MainActor func testCleanPersonFilterRequiresQualitySpeakerAndIdentityEvidence() throws {
        let first = store()
        let values = [clean("a"), clean("b", status: "suggested"), clean("c", person: "other"),
                      recognized("d", "matched", person: "adult"), sample("e")]
        try first.ingest(batch(manifest(samples: values, groups: [.init(id: "all", sampleIDs: values.map(\.id))])))
        XCTAssertEqual(Set(first.groups(filter: .clean).flatMap(\.samples).map(\.id)), ["a", "c"])
        XCTAssertEqual(first.groups(filter: .clean, personID: "adult").flatMap(\.samples).map(\.id), ["a"])
        XCTAssertEqual(first.groups(filter: .pending, personID: "adult").flatMap(\.samples).map(\.id), ["b"])
        try first.confirm(sampleIDs: ["b"], person: .init(id: "adult", name: "已确认"))
        XCTAssertEqual(Set(first.groups(filter: .clean, personID: "adult").flatMap(\.samples).map(\.id)), ["a", "b"])
        try first.separate("a")
        XCTAssertEqual(first.groups(filter: .clean, personID: "adult").flatMap(\.samples).map(\.id), ["b"])
        XCTAssertEqual(first.confirmedReferenceSampleIDs, ["b"])
        XCTAssertFalse(sample("legacy").quality.isCleanSingleSpeakerCandidate)
        let invalid = VoiceCloningManifest.Sample(id: "a", sourceID: "source-a", startMs: 0, endMs: 4000,
            audioRelativePath: "a.wav", transcript: nil,
            quality: .init(tier: "good", reasons: [], metrics: [:], overlap: "not_detected", method: "test", singleSpeaker: "certain"))
        XCTAssertThrowsError(try manifest(samples: [invalid], groups: [.init(id: "g", sampleIDs: ["a"])]).validate())
    }

    func demo(_ path: String = "demos/adult.wav", hash: String = String(repeating: "a", count: 64), references: [String] = ["a"]) -> VoiceCloneDemoManifest.Demo {
        .init(id: "demo-adult", personID: "adult", personName: "测试人物", text: "你好，这是音色试听。", audioRelativePath: path,
              audioSHA256: hash, durationSeconds: 6.5, referenceSampleIDs: references)
    }
    func demoManifest(_ library: String = "library-a", demos: [VoiceCloneDemoManifest.Demo]? = nil) -> VoiceCloneDemoManifest {
        .init(format: "xmediahub.voice-clone-demos.v1", libraryID: library, createdAt: "2026-12-05", model: "test-model",
              referenceSetID: "reference-snapshot-1", demos: demos ?? [demo()])
    }

    @MainActor func testDemoCanUsePriorHumanReferencesWithoutChangingReviewsAndDetectsCorrection() throws {
        let first = store(); try first.ingest(batch())
        try first.confirm(sampleIDs: ["a"], person: .init(id: "adult", name: "测试人物"))
        let originalReviews = first.state?.reviews
        var incoming = batch(manifest(samples: [clean("c")], groups: [.init(id: "c", sampleIDs: ["c"])], batchID: "full-scan"))
        incoming.cloneDemos = demoManifest()
        try first.ingest(incoming)
        XCTAssertEqual(first.state?.reviews, originalReviews)
        XCTAssertNil(first.demoReferenceIssue(demo()))
        first.canonicalPeople = ["adult": .init(id: "merged", name: "合并后人物")]
        XCTAssertNil(first.demoReferenceIssue(demo()), "A canonical person merge must keep the same reference identity")
        XCTAssertEqual(first.confirmedReferenceSampleIDs, ["a"])
        let reopened = store()
        XCTAssertEqual(reopened.batch?.cloneDemos, demoManifest())
        reopened.selectBatch("batch-a")
        try reopened.confirm(sampleIDs: ["a"], person: .init(id: "corrected", name: "更正人物"))
        reopened.selectBatch("full-scan")
        XCTAssertNotNil(reopened.demoReferenceIssue(demo()))
        XCTAssertEqual(reopened.batch?.cloneDemos, demoManifest(), "Keep generated evidence immutable after a label edit")
    }

    @MainActor func testDemoRejectsWrongLibraryUnknownReferenceAndChangedAudioIdentity() throws {
        let first = store(); try first.ingest(batch())
        var incoming = batch(manifest(samples: [], groups: [], batchID: "demos"))
        incoming.cloneDemos = demoManifest("different-library")
        XCTAssertThrowsError(try first.ingest(incoming))
        incoming.cloneDemos = demoManifest(demos: [demo(references: ["not-in-the-library"])])
        XCTAssertThrowsError(try first.ingest(incoming))
        incoming.cloneDemos = demoManifest()
        try first.ingest(incoming)
        XCTAssertNotNil(first.demoReferenceIssue(demo()), "An unconfirmed source must not enable clone playback")
        incoming.cloneDemos = nil
        XCTAssertThrowsError(try first.ingest(incoming), "Refreshing the same batch cannot silently remove a published demo")
        incoming.cloneDemos = demoManifest(demos: [demo(hash: String(repeating: "b", count: 64))])
        XCTAssertThrowsError(try first.ingest(incoming))
        XCTAssertTrue(first.confirmedReferenceSampleIDs.isEmpty)
    }

    func testDemoReadAndPlaybackPathRequireValidatedManifestAndHash() throws {
        var content = manifest()
        content.cloneDemoManifestRelativePath = "clone-demos.json"
        let input = batch(content)
        let bytes = Data([1, 2, 3, 4])
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let item = demo("test.wav", hash: hash)
        try JSONEncoder().encode(content).write(to: URL(fileURLWithPath: input.configuration.manifestPath))
        try JSONEncoder().encode(demoManifest(demos: [item])).write(to: directory.appendingPathComponent("clone-demos.json"))
        let loaded = try VoiceCloningStore.read(input.configuration)
        XCTAssertEqual(loaded.cloneDemos?.demos, [item])
        try bytes.write(to: directory.appendingPathComponent("test.wav"))
        XCTAssertEqual(try VoiceCloningPaths.demoAudio(item, batch: loaded).lastPathComponent, "test.wav")
        try Data([9]).write(to: directory.appendingPathComponent("test.wav"))
        XCTAssertThrowsError(try VoiceCloningPaths.demoAudio(item, batch: loaded))
        for path in ["../escape.json", "/escape.json", "a//b.json"] {
            content.cloneDemoManifestRelativePath = path
            XCTAssertThrowsError(try content.validate())
            XCTAssertThrowsError(try demoManifest(demos: [demo(path)]).validate())
        }
        XCTAssertThrowsError(try demoManifest(demos: [demo(hash: "invalid")]).validate())
        XCTAssertThrowsError(try demoManifest(demos: [demo(), demo()]).validate())
    }
}
