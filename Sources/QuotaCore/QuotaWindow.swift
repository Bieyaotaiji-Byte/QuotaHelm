import Foundation

public struct QuotaWindow: Codable, Sendable {
    public var label: String
    public var remainingPercent: Double?
    public var remainingText: String?
    public var resetsAt: Date?
    public var resetText: String?

    public init(
        label: String,
        remainingPercent: Double? = nil,
        remainingText: String? = nil,
        resetsAt: Date? = nil,
        resetText: String? = nil
    ) {
        self.label = label
        self.remainingPercent = remainingPercent
        self.remainingText = remainingText
        self.resetsAt = resetsAt
        self.resetText = resetText
    }
}

public enum QuotaFailure: Error, Sendable {
    case unauthorized
    case unsupported
    case rateLimited(Date?)
    case unavailable
    case invalidResponse
}
