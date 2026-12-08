import Foundation
import QuotaCore

enum AntigravitySnapshotError: Error, Equatable {
    case fileTooLarge
    case fileUnreadable
    case payloadUnrecognized
    case noWindows

    var message: String {
        switch self {
        case .fileTooLarge:
            return "快照文件过大；请确认这是 agy usage --json 的导出文件"
        case .fileUnreadable:
            return "无法读取快照文件"
        case .payloadUnrecognized:
            return "快照内容无法识别；需要 agy usage --json 的原始 JSON"
        case .noWindows:
            return "快照中没有可用的额度窗口"
        }
    }
}

/// Turns an explicitly chosen local `agy usage --json` export, or the numbers
/// currently shown for the live CLI, into an immutable offline record.
///
/// Nothing here talks to the network, touches the official CLI's credentials,
/// or rewrites a previously captured snapshot.
enum AntigravitySnapshotFactory {
    static let maxBytes = 4 * 1024 * 1024

    static func load(fileURL: URL, label: String, now: Date = Date()) throws -> AntigravitySnapshot {
        let path = PathChecks.canonical(fileURL.path)
        guard let identity = AccountCredentials.identity(atPath: path) else {
            throw AntigravitySnapshotError.fileUnreadable
        }
        guard identity.size <= Int64(maxBytes) else {
            throw AntigravitySnapshotError.fileTooLarge
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe]) else {
            throw AntigravitySnapshotError.fileUnreadable
        }
        guard data.count <= maxBytes else {
            throw AntigravitySnapshotError.fileTooLarge
        }

        let windows: [QuotaWindow]
        do {
            windows = try QuotaReader.antigravitySnapshot(data: data)
        } catch {
            throw AntigravitySnapshotError.payloadUnrecognized
        }
        guard !windows.isEmpty else {
            throw AntigravitySnapshotError.noWindows
        }

        return AntigravitySnapshot(
            label: AccountLabels.display(label, fallback: fileURL.lastPathComponent),
            capturedAt: now,
            sourceDescription: "本地 JSON 导出（\(fileURL.lastPathComponent)）",
            filePath: path,
            fileUpdatedAt: identity.modifiedAt,
            fileIdentity: identity.parameter,
            windows: windows
        )
    }

    /// Saving the live card is an explicit user action, never automatic. The
    /// captured time is the moment the live numbers were fetched, so a later
    /// login change cannot silently backdate history.
    static func capture(
        from account: AntigravityCLIAccount,
        windows: [QuotaWindow],
        capturedAt: Date,
        label: String
    ) -> AntigravitySnapshot? {
        guard !windows.isEmpty else { return nil }
        return AntigravitySnapshot(
            label: AccountLabels.display(label, fallback: "\(account.displayLabel) 快照"),
            capturedAt: capturedAt,
            sourceDescription: "当前 CLI 会话",
            filePath: nil,
            fileUpdatedAt: nil,
            fileIdentity: nil,
            windows: windows,
            capturedFromAccountID: account.id
        )
    }
}
