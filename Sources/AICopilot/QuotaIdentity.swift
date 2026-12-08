import CryptoKit
import Foundation

/// Non-secret identifiers used to decide whether a persisted quota entry still
/// belongs to the current configuration. Raw Codex paths never enter the cache
/// file; only a one-way digest of the normalized home and executable does.
enum QuotaIdentity {
    private static let schema = "v1"

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func codex(home: String, executable: String) -> String {
        let normalizedHome = PathChecks.canonical(home)
        let normalizedExecutable = PathChecks.canonical(executable)
        let digest = digest("\(normalizedHome)\u{0}\(normalizedExecutable)")
        return "\(schema)|codex|\(digest)"
    }

    static func executable(_ path: String) -> String {
        "\(schema)|exe|\(digest(PathChecks.canonical(path)))"
    }

    static func openCode(generation: String) -> String {
        "\(schema)|opencode-key|\(generation)"
    }

    /// File-backed OpenCode credentials are identified by the file's own
    /// identity (device, inode, size, mtime) — never by hashing the key. Any
    /// replacement or edit rotates the identity, which retires the previous
    /// account state and cached numbers.
    ///
    /// A V2 database record must not depend on the database's whole-file
    /// identity: every write to any account (or a WAL checkpoint) changes the
    /// shared file's size/mtime and would invalidate every other account. Its
    /// non-secret identity is the canonical path plus the selected row instead.
    static func fileGeneration(
        path: String,
        fileIdentity: String,
        credentialID: String? = nil
    ) -> String {
        let row = (credentialID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !row.isEmpty else {
            return "file:" + digest("\(PathChecks.canonical(path))\u{0}\(fileIdentity)")
        }
        return openCodeRecord(path: path, credentialID: row)
    }

    /// The record identity alone, for callers that only need to know whether a
    /// bound database row is still the same configuration.
    static func openCodeRecord(path: String, credentialID: String) -> String {
        "\(schema)|opencode-record|" + digest("\(PathChecks.canonical(path))\u{0}\(credentialID)")
    }

    static func antigravitySnapshot(id: UUID, capturedAt: Date) -> String {
        let millis = Int64((capturedAt.timeIntervalSince1970 * 1000).rounded())
        return "\(schema)|agy-snapshot|\(id.uuidString.lowercased())|\(millis)"
    }

    static let openCodeMissing = "\(schema)|opencode-missing"
    static let openCodeDenied = "\(schema)|opencode-denied"
    static let openCodeUnchecked = "\(schema)|opencode-unchecked"
    static let openCodeUnreadable = "\(schema)|opencode-unreadable"
}

/// A random, non-secret configuration generation per OpenCode account. The key
/// itself is never hashed or persisted here. Rotating the generation when a key
/// save/delete succeeds invalidates cached quota numbers without ever deriving
/// them from the secret.
@MainActor
final class OpenCodeKeyGenerationStore {
    nonisolated static let defaultsKey = "ai-copilot.opencode-key-generation.v1"
    nonisolated static let accountDefaultsKeyPrefix = "ai-copilot.opencode-key-generation.v2."

    private let defaults: UserDefaults
    private let key: String
    private let accountPrefix: String

    init(
        defaults: UserDefaults = .standard,
        key: String = OpenCodeKeyGenerationStore.defaultsKey,
        accountPrefix: String = OpenCodeKeyGenerationStore.accountDefaultsKeyPrefix
    ) {
        self.defaults = defaults
        self.key = key
        self.accountPrefix = accountPrefix
    }

    /// Legacy single-account generation.
    var current: String {
        if let stored = defaults.string(forKey: key), isPlausible(stored) {
            return stored
        }
        return rotate()
    }

    @discardableResult
    func rotate() -> String {
        let next = UUID().uuidString.lowercased()
        defaults.set(next, forKey: key)
        return next
    }

    /// Per-account generation. First access creates one; a missing or corrupted
    /// value is replaced instead of being trusted.
    func generation(for accountID: UUID) -> String {
        let storageKey = accountPrefix + accountID.uuidString.lowercased()
        if let stored = defaults.string(forKey: storageKey), isPlausible(stored) {
            return stored
        }
        let next = UUID().uuidString.lowercased()
        defaults.set(next, forKey: storageKey)
        return next
    }

    @discardableResult
    func rotate(accountID: UUID) -> String {
        let next = UUID().uuidString.lowercased()
        defaults.set(next, forKey: accountPrefix + accountID.uuidString.lowercased())
        return next
    }

    func forget(accountID: UUID) {
        defaults.removeObject(forKey: accountPrefix + accountID.uuidString.lowercased())
    }

    private func isPlausible(_ value: String) -> Bool {
        guard UUID(uuidString: value) != nil else { return false }
        // The generation is deliberately opaque and non-secret; keep it bounded.
        return value.count == 36
    }
}
