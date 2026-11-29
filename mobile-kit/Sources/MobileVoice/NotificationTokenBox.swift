import Foundation

/// Holds notification tokens outside the actor that registered them.
///
/// A @MainActor type cannot read its own isolated stored properties from
/// deinit without an isolation escape hatch, and nonisolated is not allowed
/// on mutable storage. Registering into a box instead keeps the stored
/// reference immutable and Sendable, so deinit can unregister without
/// touching actor state at all.
final class NotificationTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [NSObjectProtocol] = []

    func append(_ token: NSObjectProtocol) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(token)
    }

    func removeAll() {
        lock.lock()
        let tokens = storage
        storage.removeAll()
        lock.unlock()
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}