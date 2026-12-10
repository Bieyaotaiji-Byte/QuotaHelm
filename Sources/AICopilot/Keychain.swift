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

/// Injected Keychain operations.
///
/// `AppModel` never calls `KeychainStore` directly for secret access, so tests
/// can prove the prompt policy without touching a real Keychain. The live
/// implementation is the only one that talks to Security.framework.
struct KeychainAccess: Sendable {
    /// Data read that is never allowed to show UI. A missing item or a refused
    /// ACL returns immediately; this is the only read routine refresh uses.
    var lookupSilently: @Sendable (KeychainReference) -> OpenCodeKeyLookup
    /// Data read started by an explicit user action. This call may show the
    /// macOS authorization dialog and must not run on the main thread.
    var lookupAllowingInteraction: @Sendable (KeychainReference) -> OpenCodeKeyLookup
    var save: @Sendable (String, KeychainReference) throws -> Void
    var delete: @Sendable (KeychainReference) throws -> Void

    static let live = KeychainAccess(
        lookupSilently: { KeychainStore.lookupSilently($0) },
        lookupAllowingInteraction: { KeychainStore.lookupAllowingInteraction($0) },
        save: { try KeychainStore.save($0, to: $1) },
        delete: { try KeychainStore.delete($0) }
    )
}

/// Generic-password storage for OpenCode Go keys.
///
/// The legacy single account (`com.aicopilot.opencodego` + fixed UUID) is kept
/// byte-for-byte compatible: migrating to a per-account model only records a
/// reference to it and never rewrites, copies, or deletes that item. Every new
/// account owns its own service/account pair, so two keys can never collide.
///
/// This layer never stores a key. A successful read returns it to the caller;
/// `AppModel` owns the process-memory cache and its invalidation rules. Keys are
/// never written to UserDefaults, logs, or process arguments.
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
        /// An explicit unlock found no item. The account record is stale, not
        /// the Keychain authorization.
        case notSaved
    }

    private static func baseQuery(_ reference: KeychainReference) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: reference.service,
            kSecAttrAccount as String: reference.account
        ]
    }

    /// Serializes the process-wide legacy-Keychain interaction switch.
    ///
    /// The file-based Keychain has no working per-call suppression:
    /// `kSecUseAuthenticationUIFail` and `LAContext.interactionNotAllowed` are
    /// ignored for these items and the ACL dialog still appears. The only
    /// working switch is `SecKeychainSetUserInteractionAllowed`, which is
    /// process-wide. Every secret read therefore goes through this gate, which
    /// toggles the switch for the shortest possible window, restores the exact
    /// previous value, and never lets a silent read run while an interactive
    /// read may be showing a dialog.
    private final class InteractionGate: @unchecked Sendable {
        private let stateLock = NSLock()
        private let operationLock = NSLock()
        private var interactiveCount = 0

        func withInteraction<T>(
            _ allowed: Bool,
            denial: @autoclosure () -> T,
            _ body: () -> T
        ) -> T {
            if allowed {
                stateLock.lock()
                interactiveCount += 1
                stateLock.unlock()
                operationLock.lock()
                defer {
                    operationLock.unlock()
                    stateLock.lock()
                    interactiveCount -= 1
                    stateLock.unlock()
                }
                let previous = Self.setUserInteractionAllowed(true)
                defer {
                    if let previous {
                        _ = Self.setUserInteractionAllowed(previous)
                    }
                }
                return body()
            }

            stateLock.lock()
            let interactive = interactiveCount > 0
            stateLock.unlock()
            if interactive { return denial() }

            // Never wait behind a dialog. A silent call holds the lock for a
            // few milliseconds; an interactive call can hold it for minutes.
            guard acquireBriefly() else { return denial() }
            defer { operationLock.unlock() }

            stateLock.lock()
            let startedMeanwhile = interactiveCount > 0
            stateLock.unlock()
            if startedMeanwhile { return denial() }

            guard let previous = Self.setUserInteractionAllowed(false) else {
                // If the legacy switch is unavailable, fail closed rather than
                // risk an unexpected authorization dialog.
                return denial()
            }
            defer { _ = Self.setUserInteractionAllowed(previous) }
            return body()
        }

        private func acquireBriefly() -> Bool {
            if operationLock.try() { return true }
            for _ in 0..<20 {
                stateLock.lock()
                let interactive = interactiveCount > 0
                stateLock.unlock()
                if interactive { return false }
                Thread.sleep(forTimeInterval: 0.001)
                if operationLock.try() { return true }
            }
            return false
        }

        /// Returns the previous process-wide value, or nil when the legacy
        /// switch is unavailable.
        private static func setUserInteractionAllowed(_ allowed: Bool) -> Bool? {
            var previous = DarwinBoolean(true)
            guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess else {
                return nil
            }
            guard SecKeychainSetUserInteractionAllowed(allowed) == errSecSuccess else {
                return nil
            }
            return previous.boolValue
        }
    }

    private static let interactionGate = InteractionGate()

    /// Data read that can never display UI. Used by every routine refresh,
    /// background poll, and status path.
    static func lookupSilently(_ reference: KeychainReference) -> OpenCodeKeyLookup {
        interactionGate.withInteraction(
            false,
            denial: .accessDenied(errSecInteractionNotAllowed)
        ) {
            readData(reference)
        }
    }

    /// Data read started by an explicit user action. May display the system
    /// authorization dialog, so callers must run it off the main thread.
    static func lookupAllowingInteraction(_ reference: KeychainReference) -> OpenCodeKeyLookup {
        interactionGate.withInteraction(
            true,
            denial: .accessDenied(errSecInteractionNotAllowed)
        ) {
            readData(reference)
        }
    }

    /// Backwards-compatible default: silent. A caller that wants a prompt must
    /// ask for it explicitly.
    static func lookup(_ reference: KeychainReference) -> OpenCodeKeyLookup {
        lookupSilently(reference)
    }

    private static func readData(_ reference: KeychainReference) -> OpenCodeKeyLookup {
        var query = baseQuery(reference)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data,
                  let value = String(data: data, encoding: .utf8) else {
                return .unreadable(errSecDecode)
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
    /// any credential. Suppress system UI here too in case the login keychain
    /// itself is locked or an explicit authorization is already in progress.
    static func status(_ reference: KeychainReference) -> OpenCodeKeyStatus {
        interactionGate.withInteraction(
            false,
            denial: .accessDenied(errSecInteractionNotAllowed)
        ) {
            readAttributes(reference)
        }
    }

    private static func readAttributes(_ reference: KeychainReference) -> OpenCodeKeyStatus {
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
        guard let keychainError = error as? KeychainError else {
            return "操作失败，请稍后重试"
        }
        switch keychainError {
        case .notSaved:
            return "这个账号在钥匙串中没有可读取的 Key；请重新保存"
        case let .failed(status):
            if isAccessDenied(status) {
                return "钥匙串需要一次明确授权（错误码 \(status)）。请点按「解锁读取」后重试；后台刷新不会弹窗"
            }
            return "操作失败（钥匙串错误码 \(status)）"
        }
    }

    static func isAccessDenied(_ status: OSStatus) -> Bool {
        status == errSecAuthFailed
            || status == errSecInteractionNotAllowed
            || status == errSecInteractionRequired
            || status == errSecUserCanceled
            || status == errSecNotAvailable
            || status == errSecNoAccessForItem
    }
}
