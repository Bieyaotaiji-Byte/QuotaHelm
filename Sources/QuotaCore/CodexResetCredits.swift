import Foundation

/// Display-safe summary of the official `rateLimitResetCredits` field returned
/// by the Codex app-server `account/rateLimits/read` method.
///
/// The model deliberately omits the opaque reset-credit `id`, backend titles and
/// descriptions, and the raw payload. Those values are never rendered, cached,
/// or logged by this app.
public struct CodexResetCredits: Codable, Equatable, Sendable {
    /// The official `availableCount`: earned reset credits the service reports
    /// as available for this account.
    public let availableCount: Int

    /// Detail rows for currently available reset credits.
    ///
    /// `nil` means only `availableCount` is known: the request skipped the
    /// detail lookup, the detail lookup failed, or the backend omitted details.
    /// An empty array means details were fetched and no displayable available
    /// credit was returned. The backend may cap the list, so its count can be
    /// smaller than `availableCount`.
    public let credits: [CodexResetCredit]?

    public init(availableCount: Int, credits: [CodexResetCredit]?) {
        self.availableCount = availableCount
        self.credits = credits
    }
}

/// One available Codex reset opportunity.
public struct CodexResetCredit: Codable, Equatable, Sendable {
    /// The official `expiresAt` timestamp.
    ///
    /// `nil` means the backend explicitly reported `expiresAt: null`, i.e. the
    /// credit does not expire. A credit whose `expiresAt` key is missing or
    /// unusable is dropped while reading, so `nil` never stands for "unknown".
    /// This is never derived from a quota window's `resetsAt`.
    public let expiresAt: Date?

    public init(expiresAt: Date?) {
        self.expiresAt = expiresAt
    }
}

/// One structured Codex quota read: the existing quota windows plus the
/// optional reset-credit summary from the same official request.
public struct CodexQuotaSnapshot: Sendable {
    public let windows: [QuotaWindow]
    public let resetCredits: CodexResetCredits?

    public init(windows: [QuotaWindow], resetCredits: CodexResetCredits?) {
        self.windows = windows
        self.resetCredits = resetCredits
    }
}
