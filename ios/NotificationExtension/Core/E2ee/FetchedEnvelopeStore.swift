import CryptoKit
import Foundation

/// The binary envelopes a hint's fetch returned, keyed by message id (CONTRACT R3-8), and the fetch tokens of the hints
/// not fetched yet (R10). Ciphertext only, in files of the App Group, so a 32 KB blob is not rewritten into the
/// `UserDefaults` pending array on every update, and no fetch token (a bearer credential while the message is stored)
/// sits in `UserDefaults`. Reading a hint entry of the pending list looks its envelope up here.
///
/// Three files under one lock: the envelopes (large), a kid index (small: which key each envelope is sealed to, so the
/// key manager's "is this key still needed" question never decodes the envelopes, R7) and the tokens. All are excluded
/// from backup.
///
/// Capped like the pending store (200, oldest first); an entry also leaves when its pending entry does
/// (``retain(only:)``).
struct FetchedEnvelopeStore {
    static let capacity = 200

    private struct Entry: Codable {
        var id: String
        var envelope: Data
    }

    private struct Stored: Codable {
        var version = 1
        var entries: [Entry]
    }

    /// Message id to kid text, small.
    private struct KidIndex: Codable {
        var version = 1
        var kids: [String: String] = [:]
    }

    /// Message id to fetch token, for hints whose envelope was not fetched.
    private struct TokenMap: Codable {
        var version = 1
        var tokens: [String: String] = [:]
    }

    private static let fileName = "fetched-envelopes.json"
    private static let kidFileName = "fetched-envelope-kids.json"
    private static let legacyTokenFileName = "fetch-tokens.json"
    private static let tokenFileName = "fetch-tokens.bin"
    private static let lockName = "fetched-envelopes.lock"
    /// Hints waiting for a fetch are bounded like the pending list.
    private static let tokenCapacity = 200
    private let container: ReportContainer

    private let keys: E2eeSecretKeyProviding

    init(container: ReportContainer, keys: E2eeSecretKeyProviding = KeychainE2eeSecretKeyProvider(account: "pending-hints")) {
        self.container = container
        self.keys = keys
    }

    /// Stores `envelope` for `messageId`, replacing an earlier one. The hint's token is no longer needed.
    func put(messageId: String, envelope: Data) {
        guard !messageId.isEmpty, let url = fileURL else { return }
        container.withFileLock(named: Self.lockName) {
            var stored = load()
            stored.entries.removeAll { $0.id == messageId }
            stored.entries.append(Entry(id: messageId, envelope: envelope))
            if stored.entries.count > Self.capacity { stored.entries.removeFirst(stored.entries.count - Self.capacity) }
            save(stored, to: url)

            var index = loadKids()
            if let parsed = try? E2eeEnvelope.parse(bytes: [UInt8](envelope)) {
                index.kids[messageId] = parsed.kidText
            } else {
                index.kids.removeValue(forKey: messageId)
            }
            let kept = Set(stored.entries.map(\.id))
            index.kids = index.kids.filter { kept.contains($0.key) }
            saveKids(index)

            if var tokens = loadTokens(), tokens.tokens.removeValue(forKey: messageId) != nil {
                saveTokens(tokens)
            }
        }
    }

    func envelope(for messageId: String) -> Data? {
        guard fileURL != nil else { return nil }
        return container.withFileLock(named: Self.lockName) { load().entries.first { $0.id == messageId }?.envelope }
    }

    /// The envelopes of `ids`, read once: the file is decoded one time however many ids are asked for.
    func envelopes(for ids: Set<String>) -> [String: Data] {
        guard fileURL != nil, !ids.isEmpty else { return [:] }
        return container.withFileLock(named: Self.lockName) {
            var found: [String: Data] = [:]
            for entry in load().entries where ids.contains(entry.id) { found[entry.id] = entry.envelope }
            return found
        }
    }

    /// The key (kid text) each stored envelope is sealed to, by message id. Reads the small index only (R7).
    func kids() -> [String: String] {
        guard fileURL != nil else { return [:] }
        return container.withFileLock(named: Self.lockName) { loadKids().kids }
    }

    /// Keeps the fetch token of a hint that has not been fetched, until its envelope or its pending entry is gone.
    func putToken(messageId: String, token: String) {
        guard !messageId.isEmpty, !token.isEmpty, fileURL != nil else { return }
        container.withFileLock(named: Self.lockName) {
            guard var map = loadTokens() else { return }
            map.tokens[messageId] = token
            if map.tokens.count > Self.tokenCapacity {
                // A dictionary has no order: drop arbitrary ones past the cap; the pending list prunes the rest.
                for key in map.tokens.keys.sorted().prefix(map.tokens.count - Self.tokenCapacity) where key != messageId {
                    map.tokens.removeValue(forKey: key)
                }
            }
            saveTokens(map)
        }
    }

    /// The token of one hint. The app's retry reads them all with ``tokens()``; this is the single lookup.
    func token(for messageId: String) -> String? {
        guard fileURL != nil else { return nil }
        return container.withFileLock(named: Self.lockName) { loadTokens()?.tokens[messageId] }
    }

    /// Every fetch token waiting for a fetch, by message id: the hints stored without an envelope. One read of the small
    /// token file.
    func tokens() -> [String: String] {
        guard fileURL != nil else { return [:] }
        return container.withFileLock(named: Self.lockName) { loadTokens()?.tokens ?? [:] }
    }

    /// Forgets the token of `messageId`: its fetch ended for good (`NOT_FOUND`, over the size cap).
    func removeToken(messageId: String) {
        guard fileURL != nil else { return }
        container.withFileLock(named: Self.lockName) {
            guard var map = loadTokens() else { return }
            if map.tokens.removeValue(forKey: messageId) != nil { saveTokens(map) }
        }
    }

    /// Drops every entry whose message id is not in `ids`: the pending store dropped that message.
    func retain(only ids: Set<String>) {
        guard let url = fileURL else { return }
        container.withFileLock(named: Self.lockName) {
            if FileManager.default.fileExists(atPath: url.path) {
                var stored = load()
                let before = stored.entries.count
                stored.entries.removeAll { !ids.contains($0.id) }
                if stored.entries.count != before { save(stored, to: url) }
            }
            var index = loadKids()
            let kidsBefore = index.kids.count
            index.kids = index.kids.filter { ids.contains($0.key) }
            if index.kids.count != kidsBefore { saveKids(index) }
            guard var map = loadTokens() else { return }
            let tokensBefore = map.tokens.count
            map.tokens = map.tokens.filter { ids.contains($0.key) }
            if map.tokens.count != tokensBefore { saveTokens(map) }
        }
    }

    /// The message ids that have an envelope.
    var messageIds: [String] {
        guard fileURL != nil else { return [] }
        return container.withFileLock(named: Self.lockName) { load().entries.map(\.id) }
    }

    func removeAll() {
        guard let url = fileURL else { return }
        container.withFileLock(named: Self.lockName) {
            try? FileManager.default.removeItem(at: url)
            if let kids = sibling(Self.kidFileName) { try? FileManager.default.removeItem(at: kids) }
            if let tokens = sibling(Self.tokenFileName) { try? FileManager.default.removeItem(at: tokens) }
            if let legacy = sibling(Self.legacyTokenFileName) { try? FileManager.default.removeItem(at: legacy) }
            keys.delete()
        }
    }

    private var fileURL: URL? {
        sibling(Self.fileName)
    }

    private func sibling(_ name: String) -> URL? {
        container.directory?.appendingPathComponent(name)
    }

    private func save(_ stored: Stored, to url: URL) {
        guard let data = try? JSONEncoder().encode(stored) else { return }
        container.write(data, to: url)
    }

    private func load() -> Stored {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return Stored(entries: []) }
        return stored
    }

    private func loadKids() -> KidIndex {
        guard let url = sibling(Self.kidFileName), let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(KidIndex.self, from: data) else { return KidIndex() }
        return index
    }

    private func saveKids(_ index: KidIndex) {
        guard let url = sibling(Self.kidFileName), let data = try? JSONEncoder().encode(index) else { return }
        container.write(data, to: url)
    }

    func migrateLegacyTokens() {
        container.withFileLock(named: Self.lockName) { _ = loadTokens() }
    }

    private func loadTokens() -> TokenMap? {
        guard let url = sibling(Self.tokenFileName), let legacy = sibling(Self.legacyTokenFileName) else { return nil }
        var map = TokenMap()
        if FileManager.default.fileExists(atPath: url.path) {
            guard let key = keys.key(), let data = try? Data(contentsOf: url) else {
                try? FileManager.default.removeItem(at: legacy)
                return nil
            }
            if let box = try? ChaChaPoly.SealedBox(combined: data),
               let plain = try? ChaChaPoly.open(box, using: key),
               let saved = try? JSONDecoder().decode(TokenMap.self, from: plain) {
                map = saved
            }
        }
        if let data = try? Data(contentsOf: legacy) {
            if let old = try? JSONDecoder().decode(TokenMap.self, from: data) {
                map.tokens.merge(old.tokens) { current, _ in current }
                // Erase the plaintext even when protected storage is temporarily unavailable.
                if !saveTokens(map) {
                    try? FileManager.default.removeItem(at: legacy)
                    return nil
                }
            }
            try? FileManager.default.removeItem(at: legacy)
        }
        return map
    }

    @discardableResult
    private func saveTokens(_ map: TokenMap) -> Bool {
        guard let url = sibling(Self.tokenFileName), let key = keys.key(),
              let plain = try? JSONEncoder().encode(map),
              let box = try? ChaChaPoly.seal(plain, using: key) else { return false }
        return container.write(box.combined, to: url)
    }
}
