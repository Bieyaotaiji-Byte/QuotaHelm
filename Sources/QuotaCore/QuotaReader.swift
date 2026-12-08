import Foundation

public enum QuotaReader {
    /// `home` must be a dedicated ChatGPT login directory, not the real
    /// `~/.codex` or the host application's active `CODEX_HOME`.
    public static func codex(executable: URL, home: URL) async throws -> [QuotaWindow] {
        try await codex(executable: executable, home: home, timeout: 20)
    }

    /// Structured Codex read: the same quota windows plus the optional official
    /// reset-credit summary. Read-only; never consumes a reset credit.
    public static func codexSnapshot(executable: URL, home: URL) async throws -> CodexQuotaSnapshot {
        try await codexSnapshot(executable: executable, home: home, timeout: 20)
    }

    /// Uses only the official `agy usage --json` command and its CLI login.
    public static func antigravity(executable: URL) async throws -> [QuotaWindow] {
        try await antigravity(executable: executable, timeout: 20)
    }

    /// Calls only the documented OpenCode Go usage endpoint.
    public static func openCodeGo(key: String) async throws -> [QuotaWindow] {
        try await openCodeGo(key: key, timeout: 15)
    }
}
