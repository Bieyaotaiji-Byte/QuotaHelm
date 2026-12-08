import Foundation

/// Every on-disk artifact the app owns lives under one folder:
/// `~/Library/Application Support/AI Copilot/`.
///
/// The directory name intentionally keeps the legacy app name so existing
/// caches and compatibility paths survive the QuotaHelm rename. Do not change
/// the literal below without an explicit data migration.
enum AppPaths {
    static let supportDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("AI Copilot", isDirectory: true)
    }()

    static var quotaCacheURL: URL {
        supportDirectory.appendingPathComponent("quota-cache.json")
    }

    static var usageCacheDirectory: URL {
        supportDirectory.appendingPathComponent("UsageCache", isDirectory: true)
    }

    static func ensureSupportDirectory() throws {
        try FileManager.default.createDirectory(
            at: supportDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: supportDirectory.path
        )
    }
}

enum PathChecks {
    static func isAbsolute(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("/") && !trimmed.contains("~")
    }

    static func isDirectory(_ path: String) -> Bool {
        guard isAbsolute(path) else { return false }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return exists && isDirectory.boolValue
    }

    static func isExecutable(_ path: String) -> Bool {
        guard isAbsolute(path) else { return false }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return exists && !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: path)
    }

    static func exists(_ path: String) -> Bool {
        guard isAbsolute(path) else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    static func canonical(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return trimmed }
        return URL(fileURLWithPath: trimmed)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    /// Read-only validation for a dedicated Codex login directory. The app
    /// never creates or chmods it; the user creates it explicitly.
    static func privateDirectoryIssue(_ path: String) -> String? {
        let resolved = canonical(path)
        guard isDirectory(resolved) else { return nil }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolved) else {
            return "无法读取目录权限；查询要求当前用户所有的 0700 目录"
        }
        guard let owner = attributes[.ownerAccountID] as? NSNumber,
              owner.uint32Value == getuid() else {
            return "目录不属于当前用户；查询会拒绝"
        }
        guard let permissions = attributes[.posixPermissions] as? NSNumber else {
            return "无法读取目录权限；查询要求 0700"
        }
        let mode = permissions.intValue & 0o777
        if mode != 0o700 {
            let octal = String(mode, radix: 8)
            let padded = String(repeating: "0", count: max(0, 3 - octal.count)) + octal
            return "目录权限为 \(padded)，查询要求 0700；请确认目录归属后手动 chmod 700"
        }
        return nil
    }
}
