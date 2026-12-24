import Foundation
import XCTest
@testable import XMediaHub

final class LibraryMediaIOTests: XCTestCase {
    func testTimedOutReadsKeepTheirSlotsUntilTheUnderlyingWorkReturns() async {
        let reads = LibraryMediaIO(maxConcurrentReads: 2)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); gate.signal() }
        let entered = expectation(description: "Both blocking reads started")
        entered.expectedFulfillmentCount = 2
        let probe = Probe()
        let first = (0..<2).map { value in
            Task {
                await reads.read(timeout: 0.5) {
                    probe.enter(); entered.fulfill()
                    _ = gate.wait(timeout: .now() + 10)
                    probe.leave()
                    return value
                }
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        // Async work remains schedulable while file I/O is blocked.
        let heartbeat = await Task.detached { 42 }.value
        XCTAssertEqual(heartbeat, 42)
        for task in first {
            let value = await task.value
            XCTAssertNil(value, "The caller must return at its deadline without waiting for the file open")
        }

        let queued = (0..<8).map { _ in
            Task {
                await reads.read(timeout: 0.1) {
                    probe.enter(); probe.leave()
                    return 99
                }
            }
        }
        for task in queued {
            let value = await task.value
            XCTAssertNil(value, "Expired queued requests must never start a read")
        }
        XCTAssertEqual(probe.started, 2, "Timed-out operations must still count towards the concurrency limit")
        XCTAssertEqual(probe.peak, 2)

        // Late completions must be ignored, free their real slots, and allow
        // a later request to succeed without resuming old callers twice.
        let recovered = Task { await reads.read(timeout: 2) { 7 } }
        gate.signal(); gate.signal()
        let recoveredValue = await recovered.value
        XCTAssertEqual(recoveredValue, 7)
    }

    func testCancellationReturnsPromptlyButDoesNotReleaseABlockedReadSlot() async {
        let reads = LibraryMediaIO(maxConcurrentReads: 1)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let entered = expectation(description: "Blocking read started")
        let read = Task {
            await reads.read(timeout: 5) {
                entered.fulfill()
                _ = gate.wait(timeout: .now() + 10)
                return 1
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        read.cancel()
        let cancelledValue = await read.value
        XCTAssertNil(cancelledValue)
        let other = await reads.read(timeout: 0.1) { 2 }
        XCTAssertNil(other, "Cancellation cannot release the slot while synchronous I/O is still running")

        let queued = Task { await reads.read(timeout: 5) { 3 } }
        queued.cancel()
        let queuedValue = await queued.value
        XCTAssertNil(queuedValue, "Cancellation must also work before registration or while waiting for a slot")
        gate.signal()
        let recovered = await reads.read(timeout: 2) { 4 }
        XCTAssertEqual(recovered, 4)
    }

    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var active = 0
        private var startedValue = 0
        private var peakValue = 0
        var started: Int { lock.lock(); defer { lock.unlock() }; return startedValue }
        var peak: Int { lock.lock(); defer { lock.unlock() }; return peakValue }
        func enter() {
            lock.lock(); defer { lock.unlock() }
            active += 1; startedValue += 1; peakValue = max(peakValue, active)
        }
        func leave() { lock.lock(); active -= 1; lock.unlock() }
    }
}
