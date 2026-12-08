import Foundation
import Security

/// Non-secret identity of an on-disk credential file. Used to retire the states
/// and cached numbers of an account as soon as the file is replaced or edited,
/// without ever hashing the key itself.
struct FileCredentialIdentity: Equatable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modifiedAt: Date?

    var parameter: String {
        let millis = modifiedAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? -1
        return "dev=\(device);ino=\(inode);size=\(size);mtime=\(millis)"
    }
}

enum AccountCredentials {
    static func identity(atPath path: String) -> FileCredentialIdentity? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PathChecks.isAbsolute(trimmed) else { return nil }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: trimmed) else {
            return nil
        }
        guard let type = attributes[.type] as? FileAttributeType, type == .typeRegular else {
            return nil
        }
        let device = (attributes[.systemNumber] as? NSNumber)?.int32Value ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = attributes[.modificationDate] as? Date
        return FileCredentialIdentity(
            device: device,
            inode: inode,
            size: size,
            modifiedAt: modified
        )
    }

    static func modificationDate(atPath path: String) -> Date? {
        identity(atPath: path)?.modifiedAt
    }

    /// Reads an existing OpenCode auth source through the discovery contract.
    /// Callers must have an explicit user binding for this file and, for a V2
    /// multi-account database, the exact credential row the user picked. The
    /// returned key is used for one request and never stored.
    static func readOpenCodeGoKey(atPath path: String, credentialID: String?) throws -> String {
        try LocalAccountDiscovery.openCodeGoKey(
            from: URL(fileURLWithPath: path),
            credentialID: credentialID
        )
    }

    /// True when the bound file is a SQLite credential database rather than a
    /// legacy `auth.json`. Only the 16-byte magic is inspected; no credential
    /// row, schema, or key is read. This exists so an old persisted binding
    /// without a row identity fails closed instead of reading whichever row is
    /// currently active in the database.
    static func isCredentialDatabase(atPath path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PathChecks.isAbsolute(trimmed) else { return false }
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: trimmed)) else {
            return false
        }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 16), prefix.count == 16 else {
            return false
        }
        return prefix == Data("SQLite format 3\u{0}".utf8)
    }

    static func isAmbiguousDatabaseBinding(path: String, credentialID: String?) -> Bool {
        guard credentialID == nil else { return false }
        return isCredentialDatabase(atPath: path)
    }
}

/// Everything that touches a secret is injected, so tests never open the real
/// Keychain or read a real user file.
struct AccountCredentialProbe {
    /// Attributes-only Keychain probe; never returns the secret.
    var keychainStatus: (KeychainReference) -> OpenCodeKeyStatus
    /// `stat` only: file existence and identity, no content.
    var fileIdentity: (String) -> FileCredentialIdentity?
    /// Content read, invoked only after an explicit binding and at request time.
    /// The second argument is the selected V2 credential row, when there is one.
    var readFileKey: (String, String?) throws -> String

    static let live = AccountCredentialProbe(
        keychainStatus: { KeychainStore.status($0) },
        fileIdentity: { AccountCredentials.identity(atPath: $0) },
        readFileKey: { path, credentialID in
            try AccountCredentials.readOpenCodeGoKey(atPath: path, credentialID: credentialID)
        }
    )
}
