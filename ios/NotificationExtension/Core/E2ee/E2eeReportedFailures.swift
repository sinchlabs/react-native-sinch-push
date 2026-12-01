import Foundation


/// The message ids a decrypt failure was reported for (CONTRACT E17: once per message id). Persisted, bounded, oldest
/// first. The first report wins; a failed open writes nothing to the `enc` set, so a push may fail twice, and this set is
/// what keeps the second from being reported.
///
/// A second, separate list holds the ids whose failure is definitive (``markTerminal(_:)``): the sweep of the mode without
/// an extension leaves only those alone. A reported failure that may pass (no key readable yet, a fetch that may succeed
/// later) stays eligible for the next sweep.
final class E2eeReportedFailures  {
    static let capacity = 256
    private static let key = "com.sinch.push.e2ee.reportedFailures"
    private static let terminalKey = "com.sinch.push.e2ee.terminalFailures"

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Records `messageId`. `true` when it is new: the caller reports it. `false`: it was reported before.
    func markReported(_ messageId: String) -> Bool {
        guard !messageId.isEmpty else { return false }
        return lock.e2eeLocked {
            var ids = defaults.stringArray(forKey: Self.key) ?? []
            guard !ids.contains(messageId) else { return false }
            ids.append(messageId)
            if ids.count > Self.capacity { ids.removeFirst(ids.count - Self.capacity) }
            defaults.set(ids, forKey: Self.key)
            return true
        }
    }

    /// The ids of `messageIds` a failure was reported for already.
    func reported(among messageIds: [String]) -> Set<String> {
        lock.e2eeLocked {
            let ids = Set(defaults.stringArray(forKey: Self.key) ?? [])
            return Set(messageIds.filter { ids.contains($0) })
        }
    }

    /// Records that the failure of `messageId` is definitive: nothing a later open or fetch does can change it.
    func markTerminal(_ messageId: String) {
        guard !messageId.isEmpty else { return }
        lock.e2eeLocked {
            var ids = defaults.stringArray(forKey: Self.terminalKey) ?? []
            guard !ids.contains(messageId) else { return }
            ids.append(messageId)
            if ids.count > Self.capacity { ids.removeFirst(ids.count - Self.capacity) }
            defaults.set(ids, forKey: Self.terminalKey)
        }
    }

    /// The ids of `messageIds` that failed for good.
    func terminal(among messageIds: [String]) -> Set<String> {
        lock.e2eeLocked {
            let ids = Set(defaults.stringArray(forKey: Self.terminalKey) ?? [])
            return Set(messageIds.filter { ids.contains($0) })
        }
    }

    func removeAll() {
        lock.e2eeLocked {
            defaults.removeObject(forKey: Self.key)
            defaults.removeObject(forKey: Self.terminalKey)
        }
    }
}
