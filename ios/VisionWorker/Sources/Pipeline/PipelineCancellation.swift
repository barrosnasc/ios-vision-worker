import Foundation

/// Swift Tasks do not propagate their cancellation into DispatchQueue closures.
/// A request-scoped flag bridges that boundary; never release FIFO while a
/// synchronous native operation still owns pixels or an encoder.
final class PipelineCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    func check() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }
}
