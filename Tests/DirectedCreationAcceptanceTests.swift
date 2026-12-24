import Foundation
import XCTest
@testable import XMediaHub

/// Explicit opt-in production submission/reconciliation of one pinned request.
/// Repeated test invocations reuse the persisted request id.
final class DirectedCreationAcceptanceTests: XCTestCase {
    @MainActor
    func testRealDirectedCreationRoundTrip() async throws {
        guard let path = ProcessInfo.processInfo.environment["XMH_DIRECTED_ACCEPTANCE_REQUEST"],
              let output = ProcessInfo.processInfo.environment["XMH_DIRECTED_ACCEPTANCE_REPORT"] else {
            throw XCTSkip("Requires a real user-authorized directed creation request and report path")
        }
        let intent = try JSONDecoder().decode(DirectedCreationRequest.self, from: Data(contentsOf: URL(fileURLWithPath:path)))
        let store = CreationStore()
        let record: DirectedCreationRecord
        if ProcessInfo.processInfo.environment["XMH_DIRECTED_ACCEPTANCE_SUBMIT"] == "1" {
            record = try await store.submitDirected(intent)
        } else {
            await store.refreshDirectedHistory()
            record = try XCTUnwrap(store.directedHistory.first { $0.id == intent.requestID })
        }
        try JSONEncoder().encode(record).write(to:URL(fileURLWithPath:output),options:.atomic)
        XCTAssertFalse(["ready","rejected","failed"].contains(record.state),record.message)
        XCTAssertEqual(record.request.inputs,intent.inputs)
        XCTAssertNotNil(record.jobID)
        print("DIRECTED_ACCEPTANCE_STATE=" + record.state)
        if ProcessInfo.processInfo.environment["XMH_DIRECTED_ACCEPTANCE_COMPLETE"] == "1" {
            XCTAssertEqual(record.state,"succeeded",record.message)
            let file = try XCTUnwrap(record.finalURL())
            let attrs = try file.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey])
            XCTAssertTrue(attrs.isRegularFile == true)
            XCTAssertGreaterThan(attrs.fileSize ?? 0,1000)
        }
    }
}
