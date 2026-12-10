import Foundation

/// A subscription tier reported by the official Codex app-server.
///
/// The app-server exposes `planType` in the two responses this app already
/// reads: the ChatGPT account snapshot (`account/read`) and the canonical
/// `codex` / legacy rate-limit pool (`account/rateLimits/read`). Only the
/// documented wire values below are recognized. A newer, misspelled, empty,
/// null, or wrong-typed value maps to `nil`, so quota readings stay usable and
/// the UI simply omits the plan label.
///
/// The value stores only the tier case. It never retains the raw wire string,
/// an e-mail address, account identifier, token, or any other backend field.
public enum CodexPlan: String, Codable, Equatable, Sendable, CaseIterable {
    case free = "free"
    case go = "go"
    case plus = "plus"
    case pro = "pro"
    case proLite = "prolite"
    case proMax = "promax"
    case team = "team"
    case business = "business"
    case businessProLite = "self_serve_business_prolite"
    case businessUsageBased = "self_serve_business_usage_based"
    case enterprise = "enterprise"
    case enterpriseAutomation = "enterprise_cbp_automation"
    case enterpriseUsageBased = "enterprise_cbp_usage_based"
    case edu = "edu"
    case eduPlus = "edu_plus"
    case eduPro = "edu_pro"
    case academic = "sci"
    case academicPlus = "sci_plus"

    /// Full user-facing name for this tier, e.g. `ChatGPT Plus` or
    /// `ChatGPT Pro`.
    ///
    /// Tiers whose public name is a broad family are shown with that family
    /// name instead of an unconfirmed internal SKU.
    public var displayName: String {
        switch self {
        case .free:
            return "ChatGPT Free"
        case .go:
            return "ChatGPT Go"
        case .plus:
            return "ChatGPT Plus"
        case .proLite:
            return "ChatGPT Pro 100"
        case .pro:
            return "ChatGPT Pro 200"
        case .proMax:
            return "ChatGPT Pro 500"
        case .team:
            return "ChatGPT Team"
        case .business:
            return "ChatGPT Business"
        case .businessProLite:
            return "ChatGPT Business Premium"
        case .businessUsageBased:
            return "ChatGPT Business (Usage Based)"
        case .enterprise:
            return "ChatGPT Enterprise"
        case .enterpriseAutomation:
            return "ChatGPT Enterprise (Automation)"
        case .enterpriseUsageBased:
            return "ChatGPT Enterprise (Usage Based)"
        case .edu:
            return "ChatGPT Edu"
        case .eduPlus:
            return "ChatGPT Edu Plus"
        case .eduPro:
            return "ChatGPT Edu Pro"
        case .academic:
            return "ChatGPT Academic Researchers"
        case .academicPlus:
            return "ChatGPT Academic Researchers Plus"
        }
    }

    /// Parses the official app-server `planType` wire value.
    ///
    /// Matching is trimmed and case-insensitive. `education` is the public
    /// auth-claim alias for `edu`, and `hc` is the auth-claim alias for
    /// `enterprise`; the internal `ent26`, `hc_consumption`, `law`, and
    /// `finserv` SKUs use the real broad Enterprise name. `unknown`, empty
    /// values, and anything outside this whitelist return `nil`.
    public init?(wireValue: String) {
        let trimmed = wireValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return nil }

        switch trimmed.lowercased() {
        case "free":
            self = .free
        case "go":
            self = .go
        case "plus":
            self = .plus
        case "pro":
            self = .pro
        case "prolite":
            self = .proLite
        case "promax":
            self = .proMax
        case "team":
            self = .team
        case "business":
            self = .business
        case "self_serve_business_prolite":
            self = .businessProLite
        case "self_serve_business_usage_based":
            self = .businessUsageBased
        case "enterprise", "hc", "ent26", "hc_consumption", "law", "finserv":
            self = .enterprise
        case "enterprise_cbp_automation":
            self = .enterpriseAutomation
        case "enterprise_cbp_usage_based":
            self = .enterpriseUsageBased
        case "edu", "education":
            self = .edu
        case "edu_plus":
            self = .eduPlus
        case "edu_pro":
            self = .eduPro
        case "sci":
            self = .academic
        case "sci_plus":
            self = .academicPlus
        default:
            return nil
        }
    }
}
