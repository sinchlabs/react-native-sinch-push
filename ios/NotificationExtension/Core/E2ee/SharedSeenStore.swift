import Foundation

/// Which channel marked a message id in the shared seen set.
enum SeenChannel: String, Codable {
    /// The notification service extension marked it after a successful open (F8). The app's own handlers for that same
    /// push treat such a mark like their in-process APNs mark: the push stays `.present`, instead of being taken for a
    /// copy another channel delivered (F21).
    case apns
}

/// The message-id seen set in one App Group file, read and written by the notification service extension and the app
/// (CONTRACT F8, F21). The relay's `markSeen` sees the extension's marks and drops its copy as today.
///
/// Check and write happen under one file lock. Ids are oldest first; past `capacity` the oldest go. The first mark of an
/// id wins: a later mark neither changes its channel nor moves it.
struct SharedSeenStore {
    static let capacity = 2000

    struct Entry: Codable, Equatable {
        var id: String
        var channel: SeenChannel?
    }

    private struct Stored: Codable {
        var version = 1
        var entries: [Entry]
    }

    private static let fileName = "seen-message-ids.json"
    private static let lockName = "seen-message-ids.lock"
    private let container: ReportContainer

    init(container: ReportContainer) {
        self.container = container
    }

    /// Whether the set lives in the App Group, where the extension sees it. Without an App Group the app keeps its
    /// own set in `UserDefaults`.
    var isAvailable: Bool { container.isShared }

    /// Whether the file exists: the app seeds it from its `UserDefaults` ids once, when it does not.
    var exists: Bool {
        guard isAvailable, let url = fileURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Records `id`. `true` when it is new, `false` when the set had it. A set that exists and cannot be read now (before
    /// the first unlock, a damaged file) is not written over: the id counts as new and nothing is stored. A file that reads but does not decode is replaced (R14).
    @discardableResult
    func markSeen(_ id: String, channel: SeenChannel? = nil) -> Bool {
        guard !id.isEmpty, let url = fileURL else { return false }
        return container.withFileLock(named: Self.lockName) {
            guard var stored = load() else { return true }
            guard !stored.entries.contains(where: { $0.id == id }) else { return false }
            stored.entries.append(Entry(id: id, channel: channel))
            trim(&stored)
            save(stored, to: url)
            return true
        }
    }

    func contains(_ id: String) -> Bool {
        entry(for: id) != nil
    }

    /// The channel that marked `id` first, `nil` when it is unmarked or was marked without one.
    func channel(of id: String) -> SeenChannel? {
        entry(for: id)?.channel
    }

    /// Oldest first.
    var ids: [String] {
        guard fileURL != nil else { return [] }
        return container.withFileLock(named: Self.lockName) { load()?.entries.map(\.id) ?? [] }
    }

    /// Writes `ids` (oldest first) when the file does not exist yet: the migration of the `UserDefaults` set.
    func seedIfAbsent(_ ids: [String]) {
        guard let url = fileURL else { return }
        container.withFileLock(named: Self.lockName) {
            guard !FileManager.default.fileExists(atPath: url.path) else { return }
            var stored = Stored(entries: ids.filter { !$0.isEmpty }.map { Entry(id: $0, channel: nil) })
            trim(&stored)
            save(stored, to: url)
        }
    }

    /// Drops the entries the extension marked (logout, F21). The ids the app marked stay.
    func removeExtensionMarks() {
        guard let url = fileURL else { return }
        container.withFileLock(named: Self.lockName) {
            guard FileManager.default.fileExists(atPath: url.path), var stored = load() else { return }
            stored.entries.removeAll { $0.channel == .apns }
            save(stored, to: url)
        }
    }

    private func entry(for id: String) -> Entry? {
        guard fileURL != nil else { return nil }
        return container.withFileLock(named: Self.lockName) { load()?.entries.first { $0.id == id } }
    }

    private var fileURL: URL? {
        container.directory?.appendingPathComponent(Self.fileName)
    }

    private func trim(_ stored: inout Stored) {
        if stored.entries.count > Self.capacity { stored.entries.removeFirst(stored.entries.count - Self.capacity) }
    }

    private func save(_ stored: Stored, to url: URL) {
        guard let data = try? JSONEncoder().encode(stored) else { return }
        container.write(data, to: url)
    }

    /// An empty set when there is no file; `nil` only when the file exists and cannot be read (locked, before the first
    /// unlock). A file that reads but does not decode is damaged for good: it counts as empty, so the next write replaces
    /// it and dedupe works again (R14).
    private func load() -> Stored? {
        guard let url = fileURL, FileManager.default.fileExists(atPath: url.path) else { return Stored(entries: []) }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONDecoder().decode(Stored.self, from: data)) ?? Stored(entries: [])
    }
}
