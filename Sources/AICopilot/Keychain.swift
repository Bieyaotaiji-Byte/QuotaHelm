import Foundation
import Security

/// Result of reading an OpenCode Go key. The distinction matters for UI copy:
/// a missing item is not a rejected HTTP credential, and a locked/denied
/// Keychain is not either.
enum OpenCodeKeyLookup: Equatable, Sendable {
    case found(String)
    case notSaved
    case accessDenied(OSStatus)
    case unreadable(OSStatus)
}

enum OpenCodeKeyStatus: Equatable, Sendable {
    case notChecked
    case saved
    case notSaved
    case accessDenied(OSStatus)
    case unreadable(OSStatus)

    var isSaved: Bool { self == .saved }

    var isWarning: Bool {
        switch self {
        case .accessDenied, .unreadable:
            return true
        case .notChecked, .saved, .notSaved:
            return false
        }
    }
}

/// Non-secret coordinates of a generic-password item. Storing the reference
/// instead of the secret is what lets each account own a stable Keychain item
/// while UserDefaults stays free of credentials.
struct KeychainReference: Codable, Hashable, Sendable {
    var service: String
    var account: String
}

/// Generic-password storage for OpenCode Go keys.
///
/// The legacy single account (`com.aicopilot.opencodego` + fixed UUID) is kept
/// byte-for-byte compatible: migrating to a per-account model only records a
/// reference to it and never rewrites, copies, or deletes that item. Every new
/// account owns its own service/account pair, so two keys can never collide.
///
/// Keys are read only at request time, kept in memory for the duration of the
/// request, and never written to UserDefaults, logs, or process arguments.
enum KeychainStore {
    static let legacyService = "com.aicopilot.opencodego"
    static let legacyAccountID = "3D9C1C1B-6B2B-4C5C-9E4F-1B7A5A0C2E11"

    /// Backwards-compatible aliases for the legacy fixed item.
    static let service = legacyService
    static let accountID = legacyAccountID

    static let accountService = "com.aicopilot.opencodego.account"

    static let legacyReference = KeychainReference(
        service: legacyService,
        account: legacyAccountID
    )

    static func reference(for accountID: UUID) -> KeychainReference {
        KeychainReference(
            service: accountService,
            account: accountID.uuidString.lowercased()
        )
    }

    enum KeychainError: Error {
        case failed(OSStatus)
    }

    private static func baseQuery(_ reference: KeychainReference) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: reference.service,
            kSecAttrAccount as String: reference.account
        ]
    }

    static func lookup(_ reference: KeychainReference) -> OpenCodeKeyLookup {
        var query = baseQuery(reference)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data,
                  let value = String(data: data, encoding: .utf8) else {
                return .unreadable(status)
            }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? .notSaved : .found(trimmed)
        case errSecItemNotFound:
            return .notSaved
        default:
            return isAccessDenied(status) ? .accessDenied(status) : .unreadable(status)
        }
    }

    /// Existence probe that never returns the secret. Used before a panel or
    /// settings window becomes visible so the badge is accurate without reading
    /// any credential.
    static func status(_ reference: KeychainReference) -> OpenCodeKeyStatus {
        var query = baseQuery(reference)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            return .saved
        case errSecItemNotFound:
            return .notSaved
        default:
            return isAccessDenied(status) ? .accessDenied(status) : .unreadable(status)
        }
    }

    static func save(_ key: String, to reference: KeychainReference) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try delete(reference)
            return
        }

        let data = Data(trimmed.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(baseQuery(reference) as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery(reference)
            addQuery.merge(attributes) { _, new in new }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.failed(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw KeychainError.failed(updateStatus)
        }
    }

    static func delete(_ reference: KeychainReference) throws {
        let status = SecItemDelete(baseQuery(reference) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.failed(status)
        }
    }

    // MARK: - Legacy single-item accessors

    /// Backwards-compatible accessor for the fixed legacy item.
    static func lookupOpenCodeGoKey() -> OpenCodeKeyLookup {
        lookup(legacyReference)
    }

    /// Backwards-compatible accessor. New code uses `lookup(_:)` per account.
    static func readOpenCodeGoKey() -> String? {
        if case let .found(key) = lookupOpenCodeGoKey() {
            return key
        }
        return nil
    }

    static func openCodeGoKeyStatus() -> OpenCodeKeyStatus {
        status(legacyReference)
    }

    static func hasOpenCodeGoKey() -> Bool {
        status(legacyReference) == .saved
    }

    static func saveOpenCodeGoKey(_ key: String) throws {
        try save(key, to: legacyReference)
    }

    static func deleteOpenCodeGoKey() throws {
        try delete(legacyReference)
    }

    // MARK: - Copy

    static func message(for error: Error) -> String {
        guard case let KeychainError.failed(status) = error else {
            return "操作失败，请稍后重试"
        }
        if isAccessDenied(status) {
            return "钥匙串访问被拒绝或已取消（错误码 \(status)）；请解锁钥匙串后重试"
        }
        return "操作失败（钥匙串错误码 \(status)）"
    }

    static func isAccessDenied(_ status: OSStatus) -> Bool {
        status == errSecAuthFailed
            || status == errSecInteractionNotAllowed
            || status == errSecUserCanceled
            || status == errSecNotAvailable
            || status == errSecNoAccessForItem
    }
}
