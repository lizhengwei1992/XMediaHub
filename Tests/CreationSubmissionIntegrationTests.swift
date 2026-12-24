import Foundation
import XCTest
@testable import XMediaHub

/// Explicitly opt-in: this test starts one real background creation job.
/// It uses the production Store/SSH path, never creates a window, and does not
/// wait for generation, cancel the job, or change private connection settings.
final class CreationSubmissionIntegrationTests: XCTestCase {
    @MainActor
    func testRealOneClickSubmissionThroughCreationStore() async throws {
        guard ProcessInfo.processInfo.environment["XMEDIAHUB_CREATION_SUBMIT"] == "1" else {
            throw XCTSkip("Set XMEDIAHUB_CREATION_SUBMIT=1 explicitly to start one real background creation job")
        }

        let store = CreationStore()
        await store.refresh()
        guard store.error == nil else {
            throw acceptanceError("The real worker status could not be refreshed; no submission was attempted")
        }
        let previous = try XCTUnwrap(store.job, "A fresh real worker status is required before submitting")
        guard !previous.isActive, store.canSubmit else {
            throw acceptanceError("The worker is active or not ready; no submission was attempted")
        }
        let payload = try JSONSerialization.jsonObject(with: CreationStore.submissionData()) as? [String: String]
        guard payload == ["template_id": "source-cartoon-english-v1", "selection_mode": "random"] else {
            throw acceptanceError("The production one-click payload does not match the expected workflow")
        }

        // No injected transport or test media loader: this calls real CreationSSH.
        await store.submit()
        guard store.error == nil else {
            throw acceptanceError("Submission was not confirmed; inspect the worker before retrying because a remote job may already have started")
        }
        let submitted = try XCTUnwrap(store.job)
        let jobID = try XCTUnwrap(submitted.id)
        guard jobID.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil,
              jobID != previous.id,
              submitted.templateId == "source-cartoon-english-v1",
              ["queued", "running", "succeeded"].contains(submitted.state) else {
            throw acceptanceError("The worker did not return a new accepted real-source creation job")
        }
        let connection = try XCTUnwrap(store.connection)

        // selection_mode is intentionally not a UI model field. Confirm the
        // worker's persisted response using the same strict NAS resolver as App
        // previews. Read JSON only; never write or copy any media or database.
        let recorded = try await Task.detached(priority: .utility) {
            try Self.readSubmittedRecord(jobID: jobID, connection: connection)
        }.value
        guard recorded.id == jobID,
              recorded.template_id == "source-cartoon-english-v1",
              recorded.selection_mode == "random" else {
            throw acceptanceError("The submitted NAS manifest does not match the accepted random-source workflow")
        }
        print("CREATION_SUBMITTED_JOB=\(jobID)")
    }

    private struct SubmittedRecord: Decodable, Sendable {
        let id: String
        let template_id: String
        let selection_mode: String
    }

    private static func readSubmittedRecord(jobID: String, connection: CreationConnection) throws -> SubmittedRecord {
        let url = try connection.mediaURL("jobs/" + jobID + "/job.json")
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let bytes = values.fileSize, bytes > 0, bytes <= 4 * 1024 * 1024 else {
            throw NSError(domain: "CreationSubmissionIntegrationTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "The submitted job manifest is missing or exceeds the bounded JSON size"])
        }
        return try JSONDecoder().decode(SubmittedRecord.self, from: Data(contentsOf: url))
    }

    private func acceptanceError(_ message: String) -> NSError {
        NSError(domain: "CreationSubmissionIntegrationTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
