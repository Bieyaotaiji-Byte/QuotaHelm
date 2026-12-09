import Foundation

public struct QuotaWindow: Codable, Sendable {
    public var label: String
    public var remainingPercent: Double?
    public var remainingText: String?
    public var resetsAt: Date?
    public var resetText: String?
    /// Stable, provider-scoped identifier for this window. It is not an
    /// account, user, or credential identifier. `nil` is expected for readers
    /// and cached entries written before the provider exposed one.
    public var windowIdentifier: String?
    /// The provider's known rolling-window length in minutes. `nil` means the
    /// provider did not expose it; callers must not guess a duration.
    public var windowDurationMinutes: Int?

    public init(
        label: String,
        remainingPercent: Double? = nil,
        remainingText: String? = nil,
        resetsAt: Date? = nil,
        resetText: String? = nil,
        windowDurationMinutes: Int? = nil,
        windowIdentifier: String? = nil
    ) {
        self.label = label
        self.remainingPercent = remainingPercent
        self.remainingText = remainingText
        self.resetsAt = resetsAt
        self.resetText = resetText
        self.windowDurationMinutes = windowDurationMinutes
        self.windowIdentifier = windowIdentifier
    }

    /// Key used to group observations of one window inside one account.
    ///
    /// A stable provider window id wins because labels can be reworded. Legacy
    /// readers and cache entries without an id fall back to the label, which is
    /// exactly the identity older versions already displayed.
    public var historyKey: String {
        if let identifier = windowIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !identifier.isEmpty {
            return "id:\(identifier)"
        }
        return "label:\(label.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
}

public enum QuotaFailure: Error, Sendable {
    case unauthorized
    case unsupported
    case rateLimited(Date?)
    case unavailable
    case invalidResponse
}
