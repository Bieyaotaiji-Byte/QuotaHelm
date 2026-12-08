import Foundation

/// Normalizes `CODEX_HOME` values so two differently-typed paths that reach the
/// same directory are treated as the same login context.
///
/// Deliberately no automatic selection of `~/.codex` and no credential copying:
/// the app only compares strings after standardization and symlink resolution.
enum CodexProfileIdentity {
    static func canonicalHome(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PathChecks.isAbsolute(trimmed) else { return nil }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    /// Maps a duplicate profile id to the first profile that owns the directory.
    static func duplicates(in profiles: [CodexProfile]) -> [UUID: CodexProfile] {
        var owners: [String: CodexProfile] = [:]
        var duplicates: [UUID: CodexProfile] = [:]

        for profile in profiles {
            guard let canonical = canonicalHome(profile.homePath) else { continue }
            if let owner = owners[canonical], owner.id != profile.id {
                duplicates[profile.id] = owner
            } else {
                owners[canonical] = profile
            }
        }
        return duplicates
    }

    static func displayName(for profile: CodexProfile) -> String {
        let trimmed = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未命名配置档" : trimmed
    }

    /// The default `~/.codex` and the currently exported `CODEX_HOME` are live
    /// user contexts. QuotaCore refuses them too; the app mirrors the check so
    /// the card explains why before any process is launched.
    static func isReservedHome(_ raw: String) -> Bool {
        guard let canonical = canonicalHome(raw) else { return false }
        var reserved = [NSHomeDirectory() + "/.codex"]
        if let active = ProcessInfo.processInfo.environment["CODEX_HOME"],
           !active.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reserved.append(active)
        }
        return reserved.compactMap(canonicalHome).contains(canonical)
    }
}
