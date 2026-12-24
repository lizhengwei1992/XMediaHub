import XCTest
import CryptoKit
@testable import XMediaHub

/// Opt-in ingestion of a real expansion into a disposable copy of the user's
/// voice state. Never writes to the actual catalog, reviews or NAS batch.
final class VoiceRecognitionIntegrationTests: XCTestCase {
    @MainActor func testExpansionPreservesManualReviewsAndKeepsSuggestionsPending() async throws {
        guard let path = ProcessInfo.processInfo.environment["XMH_VOICE_RECOGNITION_MANIFEST"] else {
            throw XCTSkip("Set XMH_VOICE_RECOGNITION_MANIFEST for real-batch ingestion acceptance")
        }
        let support = VoiceCloningStore.supportRoot
        let directories = try FileManager.default.contentsOfDirectory(at: support.appendingPathComponent("voice-cloning"), includingPropertiesForKeys: nil)
        let stateFiles = directories.map { $0.appendingPathComponent("reviews.json") }.filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertEqual(stateFiles.count, 1, "Select the active library explicitly if multiple voice libraries exist")
        let stateURL = try XCTUnwrap(stateFiles.first)
        let saved = try JSONDecoder().decode(VoiceCloningState.self, from: Data(contentsOf: stateURL))
        let config = try JSONDecoder().decode(VoiceCloningConfiguration.self, from: Data(contentsOf: VoiceCloningStore.configurationURL))
        let incomingConfig = VoiceCloningConfiguration(manifestPath: path, sourceRoot: config.sourceRoot)
        let incoming = try await Task.detached { try VoiceCloningStore.read(incomingConfig) }.value
        XCTAssertFalse(incoming.manifest.samples.isEmpty)
        XCTAssertTrue(incoming.manifest.samples.allSatisfy { $0.recognition != nil })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = SHA256.hash(data: Data(saved.libraryID.utf8)).map { String(format: "%02x", $0) }.joined()
        let copiedState = root.appendingPathComponent("voice-cloning/\(key)/reviews.json")
        try FileManager.default.createDirectory(at: copiedState.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(saved).write(to: copiedState)
        let store = VoiceCloningStore(root: root, configurationURL: root.appendingPathComponent("config.json"))
        store.bind(libraryID: saved.libraryID)
        try store.ingest(incoming)
        XCTAssertEqual(store.state?.reviews, saved.reviews)
        XCTAssertEqual(store.batch, incoming)
        for old in saved.batches {
            if old.id != incoming.id {
                XCTAssertTrue(store.batches.contains(old))
                continue
            }
            // A real library can already contain an older snapshot of this batch.
            let refreshed = Dictionary(uniqueKeysWithValues: incoming.manifest.samples.map { ($0.id, $0) })
            for var prior in old.manifest.samples {
                let current = try XCTUnwrap(refreshed[prior.id])
                if prior.quality.singleSpeaker == nil && prior.audioSHA256 != nil {
                    prior.quality.singleSpeaker = current.quality.singleSpeaker
                }
                XCTAssertEqual(prior, current)
            }
        }
        let expectedPending = incoming.manifest.samples.filter {
            let review = saved.reviews[$0.id] ?? VoiceCloningReview()
            return !review.ignored && review.personID == nil && (review.isolated || $0.recognition?.status != "matched")
        }.count
        XCTAssertEqual(store.groups(filter: .pending).reduce(0) { $0 + $1.samples.count }, expectedPending)
        let reopened = VoiceCloningStore(root: root, configurationURL: root.appendingPathComponent("config.json"))
        reopened.bind(libraryID: saved.libraryID)
        XCTAssertEqual(reopened.state?.reviews, saved.reviews)
        XCTAssertEqual(reopened.batch, incoming)
        print("VOICE_EXPANSION samples=\(incoming.manifest.samples.count) pending=\(expectedPending) preserved_reviews=\(saved.reviews.count) real_state_written=false")
    }
}
