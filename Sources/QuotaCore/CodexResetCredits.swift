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
/// optional reset-credit summary and subscription tier from the same official
/// requests.
public struct CodexQuotaSnapshot: Sendable {
    public let windows: [QuotaWindow]
    public let resetCredits: CodexResetCredits?

    /// The subscription tier reported by the official app-server.
    ///
    /// `nil` means the tier was missing, null, an unrecognized newer value, or
    /// malformed. Quota windows remain valid in every one of those cases; the
    /// UI must not invent a tier from percentages or another quota bucket.
    public let plan: CodexPlan?

    public init(
        windows: [QuotaWindow],
        resetCredits: CodexResetCredits?,
        plan: CodexPlan? = nil
    ) {
        self.windows = windows
        self.resetCredits = resetCredits
        self.plan = plan
    }
}
