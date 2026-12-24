import Foundation

/// Network-volume opens can wait for a mount or a macOS permission prompt.
/// Keep those synchronous reads off Swift's cooperative executor, and retain
/// their concurrency slots until the actual read returns, even after timeout.
final class LibraryMediaIO: @unchecked Sendable {
    static let shared = LibraryMediaIO()
    private let scheduling = DispatchQueue(label: "io.xmediahub.library-media-scheduling")
    private let workers = DispatchQueue(label: "io.xmediahub.library-media-reads", qos: .utility, attributes: .concurrent)
    private let limit: Int
    private var active = 0
    private var pending: [Pending] = []

    init(maxConcurrentReads: Int = 2) {
        precondition(maxConcurrentReads > 0)
        limit = maxConcurrentReads
    }

    func read<Value>(timeout: TimeInterval = 8, _ operation: @escaping () -> Value?) async -> Value? {
        let id = UUID()
        let reply = Reply<Value>()
        let deadline = DispatchTime.now() + max(0, timeout)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                scheduling.async { [self] in
                    reply.attach(continuation)
                    guard !reply.finished else { return }
                    pending.append(Pending(id: id, deadline: deadline, expire: { reply.finish(nil) }, start: { [self] in
                        active += 1
                        workers.async { [self] in
                            let result = operation()
                            scheduling.async { [self] in
                                reply.finish(result)
                                // A timed-out/cancelled read still occupied this slot.
                                active -= 1
                                startPending()
                            }
                        }
                    }))
                    scheduling.asyncAfter(deadline: deadline) { [self, weak reply] in
                        guard let reply, !reply.finished else { return }
                        reply.finish(nil)
                        pending.removeAll { $0.id == id }
                    }
                    startPending()
                }
            }
        } onCancel: {
            self.scheduling.async {
                reply.finish(nil)
                self.pending.removeAll { $0.id == id }
            }
        }
    }

    private func startPending() {
        while active < limit, !pending.isEmpty {
            let next = pending.removeFirst()
            if DispatchTime.now() >= next.deadline { next.expire() }
            else { next.start() }
        }
    }

    private struct Pending {
        let id: UUID
        let deadline: DispatchTime
        let expire: () -> Void
        let start: () -> Void
    }

    /// All access is confined to `scheduling`; cancellation may arrive before
    /// the continuation is installed, and each continuation resumes once.
    private final class Reply<Value>: @unchecked Sendable {
        private var continuation: CheckedContinuation<Value?, Never>?
        private(set) var finished = false
        func attach(_ continuation: CheckedContinuation<Value?, Never>) {
            if finished { continuation.resume(returning: nil) }
            else { self.continuation = continuation }
        }
        func finish(_ value: Value?) {
            guard !finished else { return }
            finished = true
            let target = continuation
            continuation = nil
            target?.resume(returning: value)
        }
    }
}
