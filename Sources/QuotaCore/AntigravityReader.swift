import Foundation

// Trust boundary: quota data comes only from the caller-selected official agy
// CLI. QuotaCore does not read or reuse subscription credentials and does not
// call private APIs or local ports.

private struct AntigravityEnvelope: Decodable {
    let status: String?
    let command: AntigravityCommand?
    let data: AntigravityData?
}

private struct AntigravityCommand: Decodable {
    let data: AntigravityData?
}

private struct AntigravityData: Decodable {
    let groups: [AntigravityGroup]?
}

private struct AntigravityGroup: Decodable {
    let name: String?
    let display_name: String?
    let buckets: [AntigravityBucket]?
}

private struct AntigravityBucket: Decodable {
    let id: String?
    let bucket_id: String?
    let window: String?
    let refresh_window_label: String?
    let display_name: String?
    let remaining_fraction: Double?
    let remaining_amount: Int64?
    let reset_time: String?
    let disabled: Bool?
    let skip: LenientBool?
    let display: LenientBool?
}

private struct LenientBool: Decodable {
    let value: Bool?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        value = try? container.decode(Bool.self)
    }
}

private struct SemanticVersion: Comparable {
    let major: Int
    let minor: Int
    let patch: Int

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

extension QuotaReader {
    static func antigravity(
        executable: URL,
        timeout: TimeInterval
    ) async throws -> [QuotaWindow] {
        let binary = try QuotaSupport.validateExecutable(executable)
        let scratch = try QuotaSupport.makeTemporaryDirectory()
        defer { QuotaSupport.removeTemporaryDirectory(scratch) }
        let environment = QuotaSupport.antigravityEnvironment(scratch: scratch)

        let versionResult: CommandResult
        do {
            versionResult = try await CommandRunner.run(
                executable: binary,
                arguments: ["--version"],
                currentDirectory: scratch,
                environment: environment,
                timeout: min(timeout, 5)
            )
        } catch is TimeoutMarker {
            throw QuotaFailure.unavailable
        }

        guard versionResult.status == 0,
              let version = Self.parseSemanticVersion(versionResult.stdout) else {
            throw QuotaFailure.unsupported
        }
        guard version >= SemanticVersion(major: 1, minor: 5, patch: 22) else {
            throw QuotaFailure.unsupported
        }

        let usageResult: CommandResult
        do {
            usageResult = try await CommandRunner.run(
                executable: binary,
                arguments: ["usage", "--json"],
                currentDirectory: scratch,
                environment: environment,
                timeout: timeout
            )
        } catch is TimeoutMarker {
            throw QuotaFailure.unavailable
        }

        guard usageResult.status == 0 else {
            var combined = usageResult.stderr
            combined.append(contentsOf: usageResult.stdout.prefix(QuotaSupport.maxErrorBytes))
            throw QuotaSupport.classifyFailureText(combined)
        }

        return try Self.decodeAntigravityUsage(usageResult.stdout)
    }

    /// Deterministic parse of an `agy usage --json` snapshot the caller already
    /// captured, for example from a bound account.
    ///
    /// This entry point performs no I/O of its own: it starts no process, reads
    /// no file, opens no socket, and never touches credentials. It accepts the
    /// same schema, applies the same limits and type checks, and returns the
    /// same windows as the live `antigravity(executable:)` path, which
    /// delegates to the very same parse.
    ///
    /// Only windows already described by the payload are returned, carrying
    /// their numeric remaining value plus the labels and reset time the payload
    /// provides. Disabled, skipped, and hidden buckets are omitted; a snapshot
    /// with no active bucket yields an empty array. Unknown, malformed, or
    /// structurally unsupported payloads, and payloads larger than
    /// `QuotaSupport.maxJSONBytes`, throw `QuotaFailure.invalidResponse`.
    public static func antigravitySnapshot(data: Data) throws -> [QuotaWindow] {
        try decodeAntigravityUsage(data)
    }

    private static func decodeAntigravityUsage(_ data: Data) throws -> [QuotaWindow] {
        guard data.count <= QuotaSupport.maxJSONBytes else {
            throw QuotaFailure.invalidResponse
        }

        let envelope: AntigravityEnvelope
        do {
            envelope = try JSONDecoder().decode(AntigravityEnvelope.self, from: data)
        } catch {
            throw QuotaFailure.invalidResponse
        }
        if let status = envelope.status, status != "SUCCESS" {
            throw QuotaFailure.invalidResponse
        }

        let groups = envelope.command?.data?.groups ?? envelope.data?.groups
        guard let groups, !groups.isEmpty else {
            throw QuotaFailure.invalidResponse
        }

        return try mapAntigravity(groups)
    }

    private static func parseSemanticVersion(_ data: Data) -> SemanticVersion? {
        let text = String(decoding: data, as: UTF8.self)
        let pattern = #"(?<!\d)(\d+)\.(\d+)\.(\d+)(?!\d)"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = expression.firstMatch(in: text, range: range),
              let majorRange = Range(match.range(at: 1), in: text),
              let minorRange = Range(match.range(at: 2), in: text),
              let patchRange = Range(match.range(at: 3), in: text),
              let major = Int(text[majorRange]),
              let minor = Int(text[minorRange]),
              let patch = Int(text[patchRange]) else {
            return nil
        }
        return SemanticVersion(major: major, minor: minor, patch: patch)
    }

    private static func mapAntigravity(_ groups: [AntigravityGroup]) throws -> [QuotaWindow] {
        guard groups.count <= 64 else {
            throw QuotaFailure.invalidResponse
        }

        var windows: [QuotaWindow] = []
        var sawBucket = false
        for group in groups {
            guard let buckets = group.buckets, !buckets.isEmpty else { continue }
            guard buckets.count <= 64 else {
                throw QuotaFailure.invalidResponse
            }

            let groupName = nonempty(group.display_name) ?? nonempty(group.name)
            for bucket in buckets {
                sawBucket = true
                if bucket.disabled == true || bucket.skip?.value == true || bucket.display?.value == false {
                    // Disabled windows may legitimately omit all numeric and reset values.
                    continue
                }

                let bucketName = nonempty(bucket.display_name)
                    ?? nonempty(bucket.refresh_window_label)
                    ?? nonempty(bucket.window)
                    ?? nonempty(bucket.bucket_id)
                    ?? nonempty(bucket.id)
                guard let bucketName else {
                    throw QuotaFailure.invalidResponse
                }
                let label = groupName.map { "\($0) · \(bucketName)" } ?? bucketName
                guard windows.count < 256 else {
                    throw QuotaFailure.invalidResponse
                }

                // The provider's own bucket id is the stable window identity.
                // Group names and display labels are presentation text and must
                // not split one bucket's history when they are reworded.
                let windowIdentifier = nonempty(bucket.bucket_id) ?? nonempty(bucket.id)

                var remainingPercent: Double?
                var remainingText: String?
                if let fraction = bucket.remaining_fraction {
                    guard fraction.isFinite, fraction >= 0, fraction <= 1 else {
                        throw QuotaFailure.invalidResponse
                    }
                    remainingPercent = fraction * 100
                } else if let amount = bucket.remaining_amount {
                    guard amount >= 0 else {
                        throw QuotaFailure.invalidResponse
                    }
                    remainingText = String(amount)
                } else {
                    throw QuotaFailure.invalidResponse
                }

                var resetDate: Date?
                var resetText: String?
                if let rawReset = bucket.reset_time {
                    let trimmed = rawReset.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        throw QuotaFailure.invalidResponse
                    }
                    guard let parsed = QuotaSupport.parseISODate(trimmed) else {
                        throw QuotaFailure.invalidResponse
                    }
                    if parsed.timeIntervalSince1970 != 0 {
                        resetDate = parsed
                        resetText = trimmed
                    }
                }

                windows.append(
                    QuotaWindow(
                        label: label,
                        remainingPercent: remainingPercent,
                        remainingText: remainingText,
                        resetsAt: resetDate,
                        resetText: resetText,
                        windowIdentifier: windowIdentifier
                    )
                )
            }
        }
        guard sawBucket else {
            throw QuotaFailure.invalidResponse
        }
        return windows
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 256 else { return nil }
        return trimmed
    }


}
