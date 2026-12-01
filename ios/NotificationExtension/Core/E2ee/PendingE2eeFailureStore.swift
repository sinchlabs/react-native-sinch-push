import Foundation

/// A sealed push the extension could not open, left for the app to report (CONTRACT E17, K13).
struct PendingE2eeFailure: Codable, Equatable {
    let messageId: String
    let subscriberId: String
    /// The lowercase code of E17 (`decrypt_failed`, `fetch_failed`, ...). Never a key, plaintext or envelope text.
    let code: String
    let failedAt: Date
    /// The key store could not be read when the extension ran (D12): the failure is reported, but it never arms the
    /// re-send. Absent in a file an earlier build wrote, which reads as `false`.
    let transient: Bool

    init(messageId: String, subscriberId: String, code: String, failedAt: Date, transient: Bool = false) {
        self.messageId = messageId
        self.subscriberId = subscriberId
        self.code = code
        self.failedAt = failedAt
        self.transient = transient
    }

    private enum CodingKeys: String, CodingKey {
        case messageId, subscriberId, code, failedAt, transient
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        messageId = try values.decode(String.self, forKey: .messageId)
        subscriberId = try values.decode(String.self, forKey: .subscriberId)
        code = try values.decode(String.self, forKey: .code)
        failedAt = try values.decode(Date.self, forKey: .failedAt)
        transient = try values.decodeIfPresent(Bool.self, forKey: .transient) ?? false
    }
}

/// The failures the extension saw, in a file of the App Group (pattern of `PendingDeliveryStore`). The extension's
/// background uploader is built for DELIVERED only, so it never uploads these: the app drains the file at `initialize`
/// and on foreground and reports each as event 700 (`E2EE_DECRYPT_FAILED`), after the message's DELIVERED.
struct PendingE2eeFailureStore {
    static let capacity = 50
    static let maxAge: TimeInterval = 72 * 60 * 60

    private static let fileName = "pending-e2ee-failures.json"
    private static let lockName = "pending-e2ee-failures.lock"
    private let container: ReportContainer
    private let now: () -> Date

    init(container: ReportContainer, now: @escaping () -> Date = { Date() }) {
        self.container = container
        self.now = now
    }

    /// Adds a failure, unless one for the same message is stored already. Past `capacity` the oldest goes.
    func append(messageId: String, subscriberId: String, code: String, transient: Bool = false) {
        guard !messageId.isEmpty, let url = fileURL else { return }
        container.withFileLock(named: Self.lockName) {
            var pending = load()
            guard !pending.contains(where: { $0.messageId == messageId }) else { return }
            pending.append(PendingE2eeFailure(messageId: messageId, subscriberId: subscriberId, code: code,
                                              failedAt: now(), transient: transient))
            if pending.count > Self.capacity { pending.removeFirst(pending.count - Self.capacity) }
            save(pending, to: url)
        }
    }

    /// The stored failures, oldest first, removed in the same step.
    func take() -> [PendingE2eeFailure] {
        guard let url = fileURL else { return [] }
        return container.withFileLock(named: Self.lockName) {
            let pending = load()
            if FileManager.default.fileExists(atPath: url.path) { save([], to: url) }
            return pending
        }
    }

    /// The stored failures `isReady` accepts, oldest first, removed in the same step; the others stay for a later call
    /// (R4: a failure waits for the DELIVERED of its message).
    func take(where isReady: (PendingE2eeFailure) -> Bool) -> [PendingE2eeFailure] {
        guard let url = fileURL else { return [] }
        return container.withFileLock(named: Self.lockName) {
            let pending = load()
            let ready = pending.filter(isReady)
            if ready.count != pending.count || FileManager.default.fileExists(atPath: url.path) {
                save(pending.filter { failure in !ready.contains { $0.messageId == failure.messageId } }, to: url)
            }
            return ready
        }
    }

    /// Forgets every entry (logout).
    func removeAll() {
        guard let url = fileURL else { return }
        container.withFileLock(named: Self.lockName) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private var fileURL: URL? {
        container.directory?.appendingPathComponent(Self.fileName)
    }

    private func save(_ pending: [PendingE2eeFailure], to url: URL) {
        guard let data = try? JSONEncoder().encode(pending) else { return }
        container.write(data, to: url)
    }

    private func load() -> [PendingE2eeFailure] {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let pending = try? JSONDecoder().decode([PendingE2eeFailure].self, from: data) else { return [] }
        let oldest = now().timeIntervalSince1970 - Self.maxAge
        return pending.filter { $0.failedAt.timeIntervalSince1970 >= oldest }
    }
}
