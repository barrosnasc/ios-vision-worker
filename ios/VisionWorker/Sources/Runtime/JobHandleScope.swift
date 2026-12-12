import Foundation
import CoreGraphics
import CoreVideo

/// Owns the native objects addressed by a single guest invocation. Handles are
/// meaningful only within this scope; zero and negative values are never issued.
final class JobHandleScope: @unchecked Sendable {
    enum Resource {
        case image(CGImage)
        case pixelBuffer(CVPixelBuffer)
        case data(Data)
    }

    enum ScopeError: Error { case closed, exhausted }

    private let lock = NSLock()
    private var resources: [Int32: Resource] = [:]
    private var next: Int64 = 1
    private var closed = false

    func insert(_ resource: Resource) throws -> Int32 {
        try lock.withLock {
            guard !closed else { throw ScopeError.closed }
            guard next <= Int64(Int32.max) else { throw ScopeError.exhausted }
            let handle = Int32(next)
            next += 1
            resources[handle] = resource
            return handle
        }
    }

    func resource(for handle: Int32) -> Resource? {
        lock.withLock { closed ? nil : resources[handle] }
    }

    func remove(_ handle: Int32) {
        lock.withLock { _ = resources.removeValue(forKey: handle) }
    }

    /// Idempotent; invalidates every handle even if the scope is still retained.
    func close() {
        lock.withLock {
            closed = true
            resources.removeAll(keepingCapacity: false)
        }
    }

    deinit { close() }

    /// Use this boundary around a guest invocation so throwing and cancellation
    /// release the table just like a successful return.
    static func withScope<T>(_ body: (JobHandleScope) throws -> T) rethrows -> T {
        let scope = JobHandleScope()
        defer { scope.close() }
        return try body(scope)
    }
}
