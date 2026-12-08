import Foundation

struct NormalizedUsage: Sendable {
    let source: UsageSource
    let stableID: String
    let provider: String
    let model: String
    let timestamp: Date
    let inputTokens: Int64
    let outputTokens: Int64
    let cachedInputTokens: Int64?
    let reasoningTokens: Int64?
    let durationMilliseconds: Double?
    let speedTokens: Int64?
    let speedBasis: String?
    let locationKey: String

    var hasBillableTokens: Bool {
        inputTokens > 0
            || outputTokens > 0
            || (cachedInputTokens ?? 0) > 0
            || (reasoningTokens ?? 0) > 0
    }
}

enum SpeedBasis {
    static let codexCalculation = "generated_tokens/sum(duration_seconds); basis=request_duration_end_to_end"
    static let openCodeStream = "generated_tokens/sum(duration_seconds); basis=stream_end_to_end"
    static let openCodeMessage = "generated_tokens/sum(duration_seconds); basis=message_end_to_end"
    static let ccSwitch = "generated_tokens/sum(duration_seconds); basis=request_end_to_end"
    static let antigravityGeneration = "generated_tokens/sum(duration_seconds); basis=generation_duration"
    static let antigravityAgentResponse = "generated_tokens/sum(duration_seconds); basis=agent_response_duration_end_to_end"
}

struct FileIdentity: Equatable {
    let device: UInt64
    let inode: UInt64

    var storageKey: String { "\(device):\(inode)" }

    static func read(_ url: URL) throws -> FileIdentity {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return FileIdentity(device: device, inode: inode)
    }
}

struct Checkpoint: Codable {
    var identity: String
    var offset: Int64
    var anchorHash: String
    var cursor: String
    var state: String
    var diagnostic: String?

    static let empty = Checkpoint(
        identity: "",
        offset: 0,
        anchorHash: "",
        cursor: "",
        state: "",
        diagnostic: nil
    )
}

struct ImportBatch {
    var records: [NormalizedUsage]
    var checkpoint: Checkpoint
    var malformedLines: Int
    /// True when the child file was replaced or truncated and the batch is a
    /// complete re-read of the new incarnation. The records and checkpoint then
    /// replace the old child state in one transaction.
    var replacesChild: Bool = false
}

enum StableKey {
    static func hash(_ value: String) -> String {
        hash(bytes: value.utf8)
    }

    static func hash<C: Collection>(bytes: C) -> String where C.Element == UInt8 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    static func location(_ url: URL, suffix: String = "") -> String {
        let path = url.standardizedFileURL.path
        return hash("\(path)|\(suffix)")
    }

    static func bounded(_ value: String, fallback: String, limit: Int = 512) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        return String(trimmed.prefix(limit))
    }
}

enum JSONValue {
    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func object(_ value: Any?) -> [String: Any]? {
        value as? [String: Any]
    }

    static func string(_ value: Any?) -> String? {
        (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = string(value), !string.isEmpty else { return nil }
        return string
    }

    static func int64(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            if !CFNumberIsFloatType(number),
               let exact = Int64(number.stringValue) {
                return exact
            }
            let rounded = number.doubleValue.rounded(.towardZero)
            guard rounded.isFinite,
                  rounded >= -9_223_372_036_854_775_808.0,
                  rounded < 9_223_372_036_854_775_808.0 else {
                return nil
            }
            return Int64(rounded)
        case let string as String:
            return Int64(string)
        default:
            return nil
        }
    }

    static func uint64Clamped(_ value: Any?) -> UInt64? {
        guard let parsed = int64(value), parsed >= 0 else { return nil }
        return UInt64(parsed)
    }

    static func double(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            let value = number.doubleValue
            return value.isFinite ? value : nil
        case let string as String:
            guard let value = Double(string), value.isFinite else { return nil }
            return value
        default:
            return nil
        }
    }

    static func dateFromUnixMilliseconds(_ value: Any?) -> Date? {
        guard let milliseconds = int64(value), milliseconds > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
    }

    static func dateFromRFC3339(_ value: Any?) -> Date? {
        guard let string = nonEmptyString(value) else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}
