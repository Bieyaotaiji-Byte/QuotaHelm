import CoreFoundation
import Foundation

// Trust boundary: this reader launches only the caller-selected absolute Codex
// executable. Its dedicated CODEX_HOME is canonicalized, isolated from the real
// and app-process homes, mode 0700, owned by the current user, and free of user
// config, hooks, rules, plugins, user/third-party skills, and bundled
// marketplaces. The official CLI's runtime scratch (`.tmp`) and bundled
// `skills/.system` tree are tolerated only in their verified shapes. The child
// also gets a process-local scratch HOME/cwd, a minimal environment without
// API-key or proxy variables, and only official OpenAI endpoints. Plugin sync
// is disabled so the probe cannot stage or install plugins. QuotaCore never
// opens, copies, or writes auth.json and never creates a thread, prompt, turn,
// OAuth flow, or reset-credit redemption. Credential refresh remains owned by
// the official app-server.

private struct CodexRateLimitWindow: Decodable {
    let usedPercent: Double
    let windowDurationMins: Int?
    let resetsAt: Int64?
}

private struct CodexRateLimitSnapshot: Decodable {
    let limitId: String?
    let limitName: String?
    let primary: CodexRateLimitWindow?
    let secondary: CodexRateLimitWindow?
}

private struct CodexRateLimitsResponse: Decodable {
    let rateLimits: CodexRateLimitSnapshot?
    let rateLimitsByLimitId: [String: CodexRateLimitSnapshot]?
}

private struct CodexAccount: Decodable {
    let type: String
}

private struct CodexAccountResponse: Decodable {
    let account: CodexAccount?
    let requiresOpenaiAuth: Bool
}

private final class CodexAppServerSession: @unchecked Sendable {
    private let child: ManagedProcess

    init(
        executable: URL,
        codexHome: URL,
        scratch: URL
    ) throws {
        let arguments = [
            // Plugin sync creates `.tmp` state and can fetch remote plugin
            // catalogs; quota probing needs neither, and the home validator
            // still rejects any `plugins` directory.
            "--disable", "plugins",
            "-c", "model_provider=\"openai\"",
            "-c", "openai_base_url=\"https://api.openai.com/v1\"",
            "-c", "chatgpt_base_url=\"https://chatgpt.com/backend-api/\"",
            "app-server",
            "--listen", "stdio://"
        ]
        child = ManagedProcess(
            executable: executable,
            arguments: arguments,
            currentDirectory: scratch,
            environment: QuotaSupport.codexEnvironment(codexHome: codexHome, scratch: scratch),
            stdoutLimit: QuotaSupport.maxJSONBytes,
            stderrLimit: QuotaSupport.maxErrorBytes
        )
    }

    func terminate() {
        child.terminate()
    }

    func terminateAndWait() async {
        await child.terminateAndWait(timeout: 1)
    }

    func readLimits() async throws -> CodexQuotaSnapshot {
        var iterator = child.stdout.makeAsyncIterator()
        try child.start()

        try sendRequest(
            id: 1,
            method: "initialize",
            params: [
                "clientInfo": [
                    "name": "QuotaCore",
                    "title": "QuotaCore",
                    "version": "1.0.0"
                ],
                "capabilities": NSNull()
            ]
        )
        _ = try await response(id: 1, iterator: &iterator)

        try sendNotification(method: "initialized")

        // Do not force an OAuth token refresh. The official app-server
        // authenticates its own requests and refreshes credentials only when
        // it needs to; QuotaCore never opens auth.json.
        try sendRequest(
            id: 2,
            method: "account/read",
            params: ["refreshToken": false]
        )
        let accountResult = try await response(id: 2, iterator: &iterator)
        try Self.validateAccountPayload(accountResult)
        let accountData = try encodeJSONObject(accountResult)
        let accountResponse: CodexAccountResponse
        do {
            accountResponse = try JSONDecoder().decode(CodexAccountResponse.self, from: accountData)
        } catch {
            throw QuotaFailure.invalidResponse
        }

        if let account = accountResponse.account {
            switch account.type {
            case "chatgpt":
                break
            case "apiKey", "amazonBedrock", "gcp":
                // These account modes do not expose ChatGPT subscription quota.
                // "chatgptAuthTokens" is a login/auth mode, not an Account.type.
                throw QuotaFailure.unsupported
            default:
                throw QuotaFailure.invalidResponse
            }
        } else if accountResponse.requiresOpenaiAuth {
            throw QuotaFailure.unauthorized
        } else {
            throw QuotaFailure.unsupported
        }

        // Ask for reset-credit details. This is still one read-only request:
        // QuotaCore never calls the consume/reset method. `excludeResetCreditDetails`
        // is spelled out so the read cannot silently fall back to count-only
        // data on a client that defaults it differently.
        try sendRequest(
            id: 3,
            method: "account/rateLimits/read",
            params: ["excludeResetCreditDetails": false]
        )
        let limitsResult = try await response(id: 3, iterator: &iterator)
        let limitsData = try encodeJSONObject(limitsResult)
        let limits: CodexRateLimitsResponse
        do {
            limits = try JSONDecoder().decode(CodexRateLimitsResponse.self, from: limitsData)
        } catch {
            throw QuotaFailure.invalidResponse
        }

        return CodexQuotaSnapshot(
            windows: try Self.mapLimits(limits),
            resetCredits: Self.mapResetCredits(limitsResult),
            plan: Self.resolvePlan(accountResult: accountResult, limitsResult: limitsResult)
        )
    }

    func waitForExit() async {
        child.closeInput()
        do {
            _ = try await child.waitForExit(timeout: 2.0)
        } catch {
            await child.terminateAndWait(timeout: 1)
        }
    }

    private func sendRequest(id: Int, method: String, params: Any) throws {
        let object: [String: Any] = [
            "id": id,
            "method": method,
            "params": params
        ]
        let data = try serializeJSON(object)
        try child.writeLine(data)
    }

    private func sendNotification(method: String) throws {
        let data = try serializeJSON(["method": method])
        try child.writeLine(data)
    }

    private func response(
        id: Int,
        iterator: inout AsyncThrowingStream<Data, Error>.AsyncIterator
    ) async throws -> Any {
        var inspected = 0
        while let line = try await iterator.next() {
            inspected += 1
            guard inspected <= 64 else {
                throw QuotaFailure.invalidResponse
            }

            let object: [String: Any]
            do {
                object = try parseJSONObject(line)
            } catch {
                throw QuotaFailure.invalidResponse
            }

            if let errorObject = object["error"] as? [String: Any] {
                let errorId = numericID(object["id"])
                if errorId == nil || errorId == id {
                    throw Self.mapRPCError(errorObject)
                }
                continue
            }

            let responseId = numericID(object["id"])
            guard responseId == id else { continue }
            guard let result = object["result"] else {
                throw QuotaFailure.invalidResponse
            }
            return result
        }
        throw QuotaFailure.unavailable
    }

    private func serializeJSON(_ object: Any) throws -> Data {
        do {
            guard JSONSerialization.isValidJSONObject(object) else {
                throw QuotaFailure.invalidResponse
            }
            return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        } catch let failure as QuotaFailure {
            throw failure
        } catch {
            throw QuotaFailure.invalidResponse
        }
    }

    private func parseJSONObject(_ data: Data) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: data, options: [])
        guard let dictionary = object as? [String: Any] else {
            throw QuotaFailure.invalidResponse
        }
        return dictionary
    }

    private func encodeJSONObject(_ object: Any) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object) else {
            throw QuotaFailure.invalidResponse
        }
        do {
            return try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        } catch {
            throw QuotaFailure.invalidResponse
        }
    }

    private static func validateAccountPayload(_ value: Any) throws {
        guard let payload = value as? [String: Any] else {
            throw QuotaFailure.invalidResponse
        }
        guard let rawAccount = payload["account"], !(rawAccount is NSNull) else {
            return
        }
        // The public Account contract identifies the account mode by `type`.
        // `email` and `planType` are optional metadata that this app neither
        // renders nor persists, so they must not fail a usable ChatGPT login.
        guard let account = rawAccount as? [String: Any],
              let type = account["type"] as? String,
              !type.isEmpty else {
            throw QuotaFailure.invalidResponse
        }
    }

    private func numericID(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let value = value as? Int {
            return value
        }
        return nil
    }

    private static func mapRPCError(_ object: [String: Any]) -> QuotaFailure {
        if let code = (object["code"] as? NSNumber)?.intValue, code == -32601 {
            return .unsupported
        }
        let rawMessage = object["message"] as? String ?? ""
        let message = String(rawMessage.prefix(2_048)).lowercased()
        if message.contains("unauthorized") || message.contains("authentication") ||
            message.contains("not logged in") || message.contains("sign in") ||
            message.contains("token expired") || message.contains("expired token") ||
            message.contains("invalid token") || message.contains("access token") ||
            message.contains("refresh token") || message.contains("401") {
            return .unauthorized
        }
        if message.contains("rate limit") || message.contains("too many requests") ||
            message.contains("429") {
            return .rateLimited(nil)
        }
        if message.contains("method not found") || message.contains("unsupported") {
            return .unsupported
        }
        return .unavailable
    }

    private static func mapLimits(_ response: CodexRateLimitsResponse) throws -> [QuotaWindow] {
        var entries: [(identifier: String?, snapshot: CodexRateLimitSnapshot)] = []
        if let byID = response.rateLimitsByLimitId, !byID.isEmpty {
            // The multi-bucket view includes the legacy mirror. Prefer it wholesale
            // so a stale compatibility field cannot create a duplicate pool.
            for key in byID.keys.sorted() {
                guard let snapshot = byID[key] else { continue }
                entries.append((Self.nonempty(snapshot.limitId) ?? key, snapshot))
            }
        } else if let legacy = response.rateLimits {
            entries.append((legacy.limitId, legacy))
        }

        guard !entries.isEmpty else {
            throw QuotaFailure.invalidResponse
        }

        var windows: [QuotaWindow] = []
        for entry in entries {
            let identifier = Self.nonempty(entry.identifier)
                ?? Self.nonempty(entry.snapshot.limitId)
            let poolName = Self.nonempty(entry.snapshot.limitName)
                ?? identifier
                ?? "Codex"
            let pool: String
            if let identifier,
               identifier.caseInsensitiveCompare(poolName) != .orderedSame {
                pool = "\(poolName) (\(identifier))"
            } else {
                pool = poolName
            }
            var added = false
            if let primary = entry.snapshot.primary {
                windows.append(
                    try Self.makeWindow(
                        pool: pool,
                        identifier: identifier,
                        slot: "Primary",
                        window: primary
                    )
                )
                added = true
            }
            if let secondary = entry.snapshot.secondary {
                windows.append(
                    try Self.makeWindow(
                        pool: pool,
                        identifier: identifier,
                        slot: "Secondary",
                        window: secondary
                    )
                )
                added = true
            }
            guard added else {
                throw QuotaFailure.invalidResponse
            }
        }
        return windows
    }

    /// Resolves the subscription tier from the two responses already fetched by
    /// this read. The canonical `codex` or legacy `rateLimits` pool wins when it
    /// carries a recognized value; otherwise the account snapshot fills the gap.
    /// No other quota bucket is consulted and no extra request is made.
    ///
    /// Every branch is deliberately forgiving: a missing, null, wrong-typed, or
    /// unrecognized `planType` only leaves `plan` as `nil`. It never fails the
    /// quota read.
    private static func resolvePlan(accountResult: Any, limitsResult: Any) -> CodexPlan? {
        canonicalRateLimitPlan(limitsResult) ?? accountPlan(accountResult)
    }

    private static func canonicalRateLimitPlan(_ result: Any) -> CodexPlan? {
        guard let payload = result as? [String: Any] else { return nil }

        if let buckets = payload["rateLimitsByLimitId"] as? [String: Any],
           let snapshot = canonicalCodexSnapshot(in: buckets),
           let plan = planType(in: snapshot) {
            return plan
        }

        // The legacy field is the historical single-bucket mirror of the
        // canonical codex pool, so it is a valid fallback when the multi-bucket
        // view is absent or omits an explicit tier.
        guard let legacy = payload["rateLimits"] as? [String: Any] else { return nil }
        return planType(in: legacy)
    }

    private static func accountPlan(_ result: Any) -> CodexPlan? {
        guard let payload = result as? [String: Any],
              let account = payload["account"] as? [String: Any] else {
            return nil
        }
        // Only `planType` is read. E-mail, workspace names, account IDs, and
        // other account metadata stay inside this local dictionary and are
        // never copied into the snapshot or persisted.
        return planType(in: account)
    }

    private static func planType(in object: [String: Any]) -> CodexPlan? {
        guard let raw = object["planType"] as? String else { return nil }
        return CodexPlan(wireValue: raw)
    }

    /// Finds the canonical codex pool. Other buckets such as `codex_spark` may
    /// carry their own plan metadata and must never be used to infer the
    /// account's subscription.
    private static func canonicalCodexSnapshot(
        in buckets: [String: Any]
    ) -> [String: Any]? {
        let keys = buckets.keys.sorted()
        if let key = keys.first(where: {
            $0.caseInsensitiveCompare("codex") == .orderedSame
        }), let snapshot = buckets[key] as? [String: Any] {
            return snapshot
        }
        for key in keys {
            guard let snapshot = buckets[key] as? [String: Any],
                  let identifier = snapshot["limitId"] as? String,
                  identifier.caseInsensitiveCompare("codex") == .orderedSame else {
                continue
            }
            return snapshot
        }
        return nil
    }

    private static func mapResetCredits(_ result: Any) -> CodexResetCredits? {
        guard let payload = result as? [String: Any],
              let rawSummary = payload["rateLimitResetCredits"],
              !(rawSummary is NSNull) else {
            // The field is absent or null: the count itself is unknown. This is
            // not the same as "0 available" and must not be rendered as one.
            return nil
        }
        guard let summary = rawSummary as? [String: Any],
              let rawCount = summary["availableCount"],
              let availableCount = nonNegativeInteger(rawCount) else {
            return nil
        }

        let credits: [CodexResetCredit]?
        if let rawCredits = summary["credits"] {
            if rawCredits is NSNull {
                // Count only: the detail lookup was skipped or failed.
                credits = nil
            } else if let rows = rawCredits as? [Any] {
                credits = rows.compactMap(Self.mapResetCredit)
            } else {
                // Unrecognized shape: do not claim the details are empty.
                credits = nil
            }
        } else {
            credits = nil
        }

        guard availableCount > 0 else {
            // The official count is authoritative. Keep the fetched/not-fetched
            // distinction, but never surface rows that contradict "0 available".
            return CodexResetCredits(
                availableCount: 0,
                credits: credits.map { _ in [CodexResetCredit]() }
            )
        }
        return CodexResetCredits(availableCount: availableCount, credits: credits)
    }

    private static func mapResetCredit(_ value: Any) -> CodexResetCredit? {
        guard let row = value as? [String: Any] else { return nil }
        // Only currently available opportunities are displayed. Redeeming,
        // redeemed, and unknown statuses are not actionable.
        guard let status = row["status"] as? String, status == "available" else {
            return nil
        }
        // Only Codex rate-limit resets apply to the windows this app renders.
        guard let resetType = row["resetType"] as? String,
              resetType == "codexRateLimits" else {
            return nil
        }
        // `expiresAt: null` means "does not expire". A missing key means the
        // value is unknown, which must not be shown as "never expires"; that
        // row is dropped instead. The window `resetsAt` is never substituted.
        guard let rawExpiry = row["expiresAt"] else { return nil }
        if rawExpiry is NSNull {
            return CodexResetCredit(expiresAt: nil)
        }
        guard let seconds = positiveInteger(rawExpiry) else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(seconds))
        guard date.timeIntervalSince1970.isFinite else { return nil }
        return CodexResetCredit(expiresAt: date)
    }

    private static func nonNegativeInteger(_ value: Any) -> Int? {
        guard let number = integerNumber(value),
              number >= 0,
              number <= Int64(Int.max) else {
            return nil
        }
        return Int(number)
    }

    private static func positiveInteger(_ value: Any) -> Int64? {
        guard let number = integerNumber(value), number > 0 else { return nil }
        return number
    }

    private static func integerNumber(_ value: Any) -> Int64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        return Int64(number.stringValue) ?? Int64(exactly: number.doubleValue)
    }

    private static func makeWindow(
        pool: String,
        identifier: String?,
        slot: String,
        window: CodexRateLimitWindow
    ) throws -> QuotaWindow {
        guard let remaining = QuotaSupport.validatePercentUsed(window.usedPercent),
              let duration = window.windowDurationMins,
              duration > 0 else {
            throw QuotaFailure.invalidResponse
        }

        let windowName = Self.windowName(minutes: duration)
        let label = "\(pool) · \(slot) \(windowName)"
        var resetDate: Date?
        var resetText: String?
        if let seconds = window.resetsAt, seconds > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(seconds))
            guard date.timeIntervalSince1970.isFinite else {
                throw QuotaFailure.invalidResponse
            }
            resetDate = date
            resetText = QuotaSupport.isoString(date)
        }

        return QuotaWindow(
            label: label,
            remainingPercent: remaining,
            remainingText: nil,
            resetsAt: resetDate,
            resetText: resetText,
            windowDurationMinutes: duration,
            windowIdentifier: identifier.map { "\($0)/\(slot)" }
        )
    }

    private static func windowName(minutes: Int) -> String {
        if minutes == 300 {
            return "5-hour"
        }
        if minutes == 1_440 {
            return "Daily"
        }
        if minutes == 10_080 {
            return "Weekly"
        }
        let hours = Double(minutes) / 60
        if hours >= 1, hours.rounded() == hours {
            return "\(Int(hours))-hour"
        }
        return "\(minutes) min"
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 256 else { return nil }
        return trimmed
    }
}

extension QuotaReader {
    /// Existing window-only API. Behaviour is unchanged; reset credits are
    /// simply not exposed here.
    static func codex(
        executable: URL,
        home: URL,
        timeout: TimeInterval
    ) async throws -> [QuotaWindow] {
        try await codexSnapshot(
            executable: executable,
            home: home,
            timeout: timeout
        ).windows
    }

    /// Structured read from the same official `account/rateLimits/read`
    /// request: quota windows plus the optional reset-credit summary.
    static func codexSnapshot(
        executable: URL,
        home: URL,
        timeout: TimeInterval
    ) async throws -> CodexQuotaSnapshot {
        let binary = try QuotaSupport.validateExecutable(executable)
        let codexHome = try QuotaSupport.validateDedicatedCodexHome(home)
        let scratch = try QuotaSupport.makeTemporaryDirectory()
        defer { QuotaSupport.removeTemporaryDirectory(scratch) }

        let session: CodexAppServerSession
        do {
            session = try CodexAppServerSession(
                executable: binary,
                codexHome: codexHome,
                scratch: scratch
            )
        } catch let failure as QuotaFailure {
            throw failure
        } catch {
            throw QuotaFailure.unavailable
        }

        return try await withTaskCancellationHandler {
            do {
                let snapshot = try await QuotaSupport.withTimeout(
                    seconds: timeout,
                    onTimeout: { session.terminate() },
                    operation: { try await session.readLimits() }
                )
                await session.waitForExit()
                return snapshot
            } catch is TimeoutMarker {
                await session.terminateAndWait()
                throw QuotaFailure.unavailable
            } catch {
                await session.terminateAndWait()
                throw error
            }
        } onCancel: {
            session.terminate()
        }
    }
}
