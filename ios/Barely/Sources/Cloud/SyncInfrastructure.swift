import Foundation

/// Lock-backed scroll-activity gate with an automatic 350ms expiry deadline.
final class ScrollActivityGate: @unchecked Sendable {
    static let shared = ScrollActivityGate()

    private let lock = NSLock()
    private var activeUntil: UInt64 = 0 // DispatchTime.now().uptimeNanoseconds

    /// Call synchronously from UIKit scroll/pinch delegates to pause heavy sync preps for 350ms.
    func noteScrollActivity(holdMs: UInt64 = 350) {
        let deadline = DispatchTime.now().uptimeNanoseconds + holdMs * 1_000_000
        lock.withLock { activeUntil = max(activeUntil, deadline) }
    }

    func endScrollingSoon(holdMs: UInt64 = 250) {
        let deadline = DispatchTime.now().uptimeNanoseconds + holdMs * 1_000_000
        lock.withLock { activeUntil = min(activeUntil, deadline) }
    }

    func waitIfScrolling() async {
        while !Task.isCancelled {
            let remainingNs: UInt64 = lock.withLock {
                let now = DispatchTime.now().uptimeNanoseconds
                return activeUntil > now ? (activeUntil - now) : 0
            }
            if remainingNs == 0 { return }
            try? await Task.sleep(nanoseconds: remainingNs)
        }
    }
}

/// Mutual-exclusion lease ensuring foreground runSync and iOS BGTasks never run concurrently on the same photos.
actor SyncCoordinator {
    static let shared = SyncCoordinator()
    private var owner: String?

    func tryAcquire(owner name: String) -> Bool {
        guard owner == nil else { return false }
        owner = name
        return true
    }

    func release(owner name: String) {
        if owner == name {
            owner = nil
        }
    }
}
