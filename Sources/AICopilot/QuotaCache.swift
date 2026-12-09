import Foundation
import QuotaCore

struct CachedQuotaEntry: Codable {
    var fetchedAt: Date
    var windows: [QuotaWindow]
    /// Non-secret configuration identity. Entries written by older versions
    /// have no identity and are discarded on load.
    var identity: String?
    /// Display-safe official reset-credit summary. Missing on entries written
    /// before this field existed, which decode as `nil` (unknown, not zero).
    /// Opaque credit identifiers and backend raw text are never stored.
    var resetCredits: CodexResetCredits? = nil
}

/// Persists only quota labels, numbers, timestamps, display-safe reset-credit
/// expiries, and a non-secret configuration identity. No credentials, provider
/// tokens, opaque reset-credit ids, command output, or raw Codex paths are
/// written here.
@MainActor
final class QuotaCacheStore {
    private(set) var entries: [String: CachedQuotaEntry] = [:]
    private let url: URL

    init(url: URL = AppPaths.quotaCacheURL) {
        self.url = url
        load()
    }

    /// History lives beside the quota cache and is named after it, so a test or
    /// an alternate cache location never falls back to the real
    /// application-support file and two caches in one directory do not share a
    /// history ledger. The app therefore uses `quota-cache-history.json`.
    var historyURL: URL {
        let stem = url.deletingPathExtension().lastPathComponent
        return url.deletingLastPathComponent()
            .appendingPathComponent("\(stem)-history.json")
    }

    /// Raw diagnostic access. Production code must use the identity-verified
    /// overload below; this accessor does not decide whether an entry is valid.
    func entry(for key: String) -> CachedQuotaEntry? {
        entries[key]
    }

    func entry(for key: String, identity: String) -> CachedQuotaEntry? {
        guard let entry = entries[key] else { return nil }
        guard entry.identity == identity, !identity.isEmpty else {
            remove(for: key)
            return nil
        }
        return entry
    }

    func store(_ entry: CachedQuotaEntry, for key: String) {
        guard let identity = entry.identity, !identity.isEmpty else { return }
        entries[key] = entry
        save()
    }

    func remove(for key: String) {
        guard entries.removeValue(forKey: key) != nil else { return }
        save()
    }

    func removeAll() {
        guard !entries.isEmpty else { return }
        entries.removeAll()
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        guard let decoded = try? JSONDecoder().decode([String: CachedQuotaEntry].self, from: data) else {
            // An unreadable or schema-incompatible cache carries no trustworthy
            // configuration identity; do not resurrect it.
            try? FileManager.default.removeItem(at: url)
            return
        }

        let valid = decoded.filter { key, entry in
            guard let identity = entry.identity, !identity.isEmpty else { return false }
            return !key.isEmpty
        }
        entries = valid
        if valid.count != decoded.count {
            save()
        }
    }

    private func save() {
        guard !entries.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        do {
            let directory = url.deletingLastPathComponent()
            let directoryExisted = FileManager.default.fileExists(atPath: directory.path)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            // Tighten only a directory this store owns, or the app's own
            // support folder. Never chmod an arbitrary caller-provided parent
            // (for example /private/tmp in an isolated test).
            let isSupportDirectory = directory.standardizedFileURL.path
                == AppPaths.supportDirectory.standardizedFileURL.path
            if !directoryExisted || isSupportDirectory {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o700],
                    ofItemAtPath: directory.path
                )
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(entries)
            try data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
        } catch {
            // Cache persistence is best effort and never blocks refresh.
        }
    }
}
