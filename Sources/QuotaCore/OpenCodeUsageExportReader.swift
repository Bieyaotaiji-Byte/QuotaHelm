import Foundation

// OpenCode's documented workspace usage export:
//   GET https://opencode.ai/console/api/v2/usage/export?range=7d|30d|90d
//
// Trust boundary:
// - One fixed HTTPS origin and path. The caller supplies only an opaque bearer
//   key; this file never reads Keychain, auth.json, opencode.db, environment
//   variables, or any other credential source. There is no endpoint probing and
//   no fallback host.
// - Redirects are refused. The response must keep the exact requested URL.
// - Requests and responses are time- and size-bounded. Error bodies are never
//   logged or surfaced.
// - The CSV schema is parsed strictly. Only aggregate numbers leave this file.
//
// Scope and duplication:
// - The export is workspace-wide, not per-key and not per-Go-subscription. It
//   contains every provider and model, including members' requests made through
//   their own Claude Code, Codex, or OpenCode subscriptions at zero cost.
// - Therefore the result is intentionally a distinct type and is never merged
//   into UsageStore's local per-source totals. Doing so would double count
//   requests that the local Codex/OpenCode importers already see.
// - A key with Usage › Read is required. Owners/admins can grant it; ordinary
//   member keys (including Go-only member keys) receive HTTP 403, which maps to
//   QuotaFailure.unsupported. The same Go API key works only when it actually
//   carries that permission.
// - There is no documented "who am I" endpoint, so this API cannot safely add
//   the optional upstream `user_id` filter and cannot claim account-level
//   totals. It reports workspace aggregates only.
// - Upstream keeps at most 90 days and exposes no pagination or historical
//   import. Today's row is partial until midnight UTC.

/// The three ranges accepted by the official usage export endpoint.
public enum OpenCodeUsageExportRange: String, CaseIterable, Sendable {
    case sevenDays = "7d"
    case thirtyDays = "30d"
    case ninetyDays = "90d"

    public var dayCount: Int {
        switch self {
        case .sevenDays: return 7
        case .thirtyDays: return 30
        case .ninetyDays: return 90
        }
    }
}

/// A workspace-wide aggregate from OpenCode's official usage export.
///
/// This is deliberately not a `UsageSummary`: it has no provider/model rows,
/// no local-source identity, and must not be added to local Codex, OpenCode, or
/// DSH totals. The export includes other providers and members' own
/// subscription traffic, so those totals can legitimately overlap.
///
/// `windowStart` (inclusive) and `windowEnd` (exclusive) are UTC midnights.
/// `dayCount` is the number of UTC days that actually contained rows, not the
/// requested range length.
public struct OpenCodeUsageExportSummary: Sendable, Equatable {
    public let range: OpenCodeUsageExportRange
    public let windowStart: Date
    public let windowEnd: Date
    /// Workspace-wide request count. Never add this to a local source total.
    public let requests: Int64
    /// Workspace-wide input tokens. Never add this to a local source total.
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWrite5mTokens: Int64
    public let cacheWrite1hTokens: Int64
    /// Exact cost in micro-cents; one US dollar is 100,000,000.
    public let costMicroCents: Int64
    public let rowCount: Int
    public let dayCount: Int
    /// Distinct `(user_type, user_id)` pairs: workspace members and service
    /// accounts. The type is part of the identity, matching the CSV rows.
    public let accountCount: Int

    /// Cache read plus both cache-write lifetimes. The parser guarantees this
    /// sum fits in `Int64`.
    public var cachedInputTokens: Int64 {
        cacheReadTokens + cacheWrite5mTokens + cacheWrite1hTokens
    }
}

extension QuotaReader {
    /// Reads the official OpenCode workspace usage export.
    ///
    /// - Parameters:
    ///   - key: An OpenCode Console API key created in the target workspace.
    ///     The caller owns the key; this method never persists or logs it.
    ///   - range: `7d`, `30d`, or `90d`, counted in UTC days including today.
    ///
    /// The result is a workspace aggregate and is intentionally isolated from
    /// local usage totals. A key without **Usage › Read** (for example a
    /// Go-only member key) fails with `QuotaFailure.unsupported`.
    public static func openCodeUsageExport(
        key: String,
        range: OpenCodeUsageExportRange = .thirtyDays
    ) async throws -> OpenCodeUsageExportSummary {
        try await openCodeUsageExport(
            key: key,
            range: range,
            sessionConfiguration: nil,
            timeout: 20,
            now: nil
        )
    }

    static func openCodeUsageExport(
        key: String,
        range: OpenCodeUsageExportRange,
        sessionConfiguration: URLSessionConfiguration?,
        timeout: TimeInterval,
        now: Date?
    ) async throws -> OpenCodeUsageExportSummary {
        let trimmedKey = try validatedOpenCodeExportKey(key)
        guard let endpoint = OpenCodeUsageExportEndpoint.url(range: range),
              OpenCodeUsageExportEndpoint.isOfficial(endpoint) else {
            throw QuotaFailure.unsupported
        }

        let configuration = sessionConfiguration ?? .ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil

        let loader = OpenCodeUsageExportLoader(maxBytes: OpenCodeUsageCSV.maximumBytes)
        let payload: OpenCodeExportPayload
        do {
            payload = try await QuotaSupport.withTimeout(
                seconds: timeout,
                onTimeout: { loader.cancel() },
                operation: {
                    try await loader.load(
                        endpoint: endpoint,
                        authorization: "Bearer \(trimmedKey)",
                        configuration: configuration,
                        timeout: timeout
                    )
                }
            )
        } catch is TimeoutMarker {
            loader.cancel()
            throw QuotaFailure.unavailable
        }

        try mapOpenCodeExportStatus(payload)
        guard let contentType = headerValue("Content-Type", in: payload.headers),
              isUTF8CSV(contentType) else {
            throw QuotaFailure.invalidResponse
        }

        return try OpenCodeUsageCSV.parse(
            payload.body,
            range: range,
            now: now ?? Date()
        )
    }

    private static func validatedOpenCodeExportKey(_ key: String) throws -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        // API keys are visible ASCII. Rejecting controls and spaces prevents
        // header injection and accidental whitespace-only credentials.
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= 512,
              trimmed.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else {
            throw QuotaFailure.unauthorized
        }
        return trimmed
    }

    private static func mapOpenCodeExportStatus(_ payload: OpenCodeExportPayload) throws {
        switch payload.statusCode {
        case 200..<300:
            return
        case 400:
            // The request shape is fixed; a 400 means the endpoint contract
            // changed or the response is not trustworthy.
            throw QuotaFailure.invalidResponse
        case 401:
            throw QuotaFailure.unauthorized
        case 403:
            // Missing Usage › Read, or the key belongs to a member who is not
            // an owner/admin. Both are credential-scope limitations.
            throw QuotaFailure.unsupported
        case 404:
            throw QuotaFailure.unsupported
        case 429:
            throw QuotaFailure.rateLimited(parseOpenCodeExportRetryAfter(payload.headers))
        case 408, 425:
            throw QuotaFailure.unavailable
        case 300..<400:
            throw QuotaFailure.unavailable
        case 500..<600:
            throw QuotaFailure.unavailable
        default:
            throw QuotaFailure.invalidResponse
        }
    }

    private static func isUTF8CSV(_ value: String) -> Bool {
        let pieces = value.split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let mediaType = pieces.first?.lowercased(), mediaType == "text/csv" else {
            return false
        }
        for parameter in pieces.dropFirst() {
            let lower = parameter.lowercased()
            guard lower.hasPrefix("charset=") else { continue }
            let charset = lower.dropFirst("charset=".count)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard charset == "utf-8" || charset == "utf8" else { return false }
        }
        return true
    }

    private static func parseOpenCodeExportRetryAfter(_ headers: [String: String]) -> Date? {
        guard let raw = headerValue("Retry-After", in: headers) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let seconds = TimeInterval(trimmed), seconds.isFinite, seconds >= 0 {
            return Date(timeIntervalSinceNow: seconds)
        }

        let formats = [
            "EEE',' dd MMM yyyy HH':'mm':'ss z",
            "EEEE',' dd-MMM-yy HH':'mm':'ss z",
            "EEE MMM d HH':'mm':'ss yyyy"
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return date
            }
        }
        return nil
    }
}

private func headerValue(_ name: String, in headers: [String: String]) -> String? {
    headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
}

private enum OpenCodeUsageExportEndpoint {
    static let host = "opencode.ai"
    static let path = "/console/api/v2/usage/export"

    static func url(range: OpenCodeUsageExportRange) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        components.queryItems = [URLQueryItem(name: "range", value: range.rawValue)]
        return components.url
    }

    static func isOfficial(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        guard components.scheme?.lowercased() == "https",
              components.host?.lowercased() == host,
              components.user == nil,
              components.password == nil,
              (components.port == nil || components.port == 443),
              components.path == path,
              components.fragment == nil,
              let items = components.queryItems,
              items.count == 1,
              items[0].name == "range",
              let value = items[0].value,
              OpenCodeUsageExportRange(rawValue: value) != nil else {
            return false
        }
        return true
    }
}

private struct OpenCodeExportPayload: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data
}

private final class OpenCodeUsageExportLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private var continuation: CheckedContinuation<OpenCodeExportPayload, Error>?
    private var buffer = Data()
    private var httpResponse: HTTPURLResponse?
    private var expectedURL: URL?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var completed = false
    private var cancelled = false

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    func load(
        endpoint: URL,
        authorization: String,
        configuration: URLSessionConfiguration,
        timeout: TimeInterval
    ) async throws -> OpenCodeExportPayload {
        guard OpenCodeUsageExportEndpoint.isOfficial(endpoint) else {
            throw QuotaFailure.unsupported
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !cancelled, !completed else {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                self.expectedURL = endpoint
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                self.session = session
                var request = URLRequest(
                    url: endpoint,
                    cachePolicy: .reloadIgnoringLocalCacheData,
                    timeoutInterval: timeout
                )
                request.httpMethod = "GET"
                request.setValue(authorization, forHTTPHeaderField: "Authorization")
                request.setValue("text/csv", forHTTPHeaderField: "Accept")
                request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                request.setValue("QuotaCore/1.0", forHTTPHeaderField: "User-Agent")
                let task = session.dataTask(with: request)
                self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        let session = self.session
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
        finish(.failure(CancellationError()))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        if completed {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            lock.unlock()
            completionHandler(.cancel)
            finish(.failure(QuotaFailure.invalidResponse))
            return
        }
        guard let expectedURL, http.url == expectedURL else {
            lock.unlock()
            completionHandler(.cancel)
            finish(.failure(QuotaFailure.unavailable))
            return
        }
        if http.expectedContentLength > Int64(maxBytes) {
            lock.unlock()
            completionHandler(.cancel)
            finish(.failure(QuotaFailure.invalidResponse))
            return
        }
        httpResponse = http
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if completed {
            lock.unlock()
            return
        }
        if buffer.count + data.count > maxBytes {
            lock.unlock()
            finish(.failure(QuotaFailure.invalidResponse))
            dataTask.cancel()
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            lock.lock()
            let wasCancelled = cancelled
            lock.unlock()
            if wasCancelled {
                finish(.failure(CancellationError()))
            } else if (error as? URLError)?.code == .timedOut {
                finish(.failure(QuotaFailure.unavailable))
            } else {
                finish(.failure(QuotaFailure.unavailable))
            }
            return
        }

        lock.lock()
        guard !completed, let response = httpResponse else {
            lock.unlock()
            finish(.failure(QuotaFailure.invalidResponse))
            return
        }
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { partial, item in
            if let key = item.key as? String, let value = item.value as? String {
                partial[key] = value
            }
        }
        let payload = OpenCodeExportPayload(
            statusCode: response.statusCode,
            headers: headers,
            body: buffer
        )
        lock.unlock()
        finish(.success(payload))
    }

    private func finish(_ result: Result<OpenCodeExportPayload, Error>) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        let continuation = self.continuation
        self.continuation = nil
        let session = self.session
        self.session = nil
        self.task = nil
        lock.unlock()

        switch result {
        case .success(let payload):
            continuation?.resume(returning: payload)
        case .failure(let error):
            continuation?.resume(throwing: error)
        }
        session?.finishTasksAndInvalidate()
    }
}

/// Strict parser for the documented export CSV.
///
/// The parser rejects anything that does not match the published contract:
/// UTF-8, CRLF line endings, the exact header, exactly 14 fields per row,
/// monotonic UTC days inside the requested window, bounded opaque member and
/// service-account identifiers, non-negative integers, and a `cost_usd` value that is
/// exactly consistent with `cost_micro_cents`. Duplicate
/// day/member/provider/model rows are rejected rather than summed.
enum OpenCodeUsageCSV {
    static let maximumBytes = 8 * 1024 * 1024
    static let maximumRows = 200_000

    private static let header = [
        "day",
        "user_type",
        "user_id",
        "user_name",
        "provider",
        "model",
        "requests",
        "input_tokens",
        "output_tokens",
        "cache_read_tokens",
        "cache_write_5m_tokens",
        "cache_write_1h_tokens",
        "cost_micro_cents",
        "cost_usd"
    ]

    private static let utc: TimeZone = TimeZone(secondsFromGMT: 0) ?? TimeZone(identifier: "UTC")!

    static func parse(
        _ data: Data,
        range: OpenCodeUsageExportRange,
        now: Date
    ) throws -> OpenCodeUsageExportSummary {
        // `String(data:encoding:.utf8)` silently consumes a leading BOM, so
        // reject it at the byte level; the documented payload has no BOM.
        guard !data.starts(with: [0xEF, 0xBB, 0xBF]),
              !data.isEmpty, data.count <= maximumBytes,
              let text = String(data: data, encoding: .utf8),
              text.hasSuffix("\r\n") else {
            throw QuotaFailure.invalidResponse
        }

        // Swift treats CRLF as a single extended grapheme cluster, so remove
        // one Character, not two scalar values.
        let body = String(text.dropLast())
        let lines = body.components(separatedBy: "\r\n")
        guard let headerLine = lines.first,
              let parsedHeader = splitFields(headerLine),
              parsedHeader == header,
              lines.count - 1 <= maximumRows else {
            throw QuotaFailure.invalidResponse
        }

        let window = exportWindow(forRange: range, now: now)
        var totals = Totals()
        var orderedDays: Set<Int> = []
        var accounts: Set<AccountKey> = []
        var rowKeys: Set<RowKey> = []
        var previousDay = Int.max

        for line in lines.dropFirst() {
            guard !line.isEmpty,
                  !line.contains("\r"),
                  !line.contains("\n"),
                  let fields = splitFields(line),
                  fields.count == header.count else {
                throw QuotaFailure.invalidResponse
            }

            guard let day = dayOrdinal(fields[0]),
                  day >= window.startOrdinal,
                  day < window.endOrdinal,
                  day <= previousDay else {
                throw QuotaFailure.invalidResponse
            }
            previousDay = day

            let userType = fields[1]
            guard userType == "member" || userType == "service_account",
                  isSafeText(fields[2], allowEmpty: false, maximumScalars: 128),
                  isSafeText(fields[3], allowEmpty: true, maximumScalars: 320),
                  isProviderOrModel(fields[4]),
                  isProviderOrModel(fields[5]) else {
                throw QuotaFailure.invalidResponse
            }

            guard let requests = nonNegativeInteger(fields[6]),
                  let input = nonNegativeInteger(fields[7]),
                  let output = nonNegativeInteger(fields[8]),
                  let cacheRead = nonNegativeInteger(fields[9]),
                  let cacheWrite5m = nonNegativeInteger(fields[10]),
                  let cacheWrite1h = nonNegativeInteger(fields[11]),
                  let costMicroCents = nonNegativeInteger(fields[12]),
                  let costUSDMicroCents = costUSDMicroCents(fields[13]),
                  costUSDMicroCents == costMicroCents else {
                throw QuotaFailure.invalidResponse
            }

            let account = AccountKey(type: userType, id: fields[2])
            let rowKey = RowKey(day: day, account: account, provider: fields[4], model: fields[5])
            guard rowKeys.insert(rowKey).inserted else {
                throw QuotaFailure.invalidResponse
            }

            try totals.add(
                requests: requests,
                input: input,
                output: output,
                cacheRead: cacheRead,
                cacheWrite5m: cacheWrite5m,
                cacheWrite1h: cacheWrite1h,
                costMicroCents: costMicroCents
            )
            orderedDays.insert(day)
            accounts.insert(account)
        }

        return OpenCodeUsageExportSummary(
            range: range,
            windowStart: window.start,
            windowEnd: window.end,
            requests: totals.requests,
            inputTokens: totals.input,
            outputTokens: totals.output,
            cacheReadTokens: totals.cacheRead,
            cacheWrite5mTokens: totals.cacheWrite5m,
            cacheWrite1hTokens: totals.cacheWrite1h,
            costMicroCents: totals.costMicroCents,
            rowCount: lines.count - 1,
            dayCount: orderedDays.count,
            accountCount: accounts.count
        )
    }

    private struct Window {
        let start: Date
        let end: Date
        let startOrdinal: Int
        let endOrdinal: Int
    }

    private struct AccountKey: Hashable {
        let type: String
        let id: String
    }

    private struct RowKey: Hashable {
        let day: Int
        let account: AccountKey
        let provider: String
        let model: String
    }

    private struct Totals {
        var requests: Int64 = 0
        var input: Int64 = 0
        var output: Int64 = 0
        var cacheRead: Int64 = 0
        var cacheWrite5m: Int64 = 0
        var cacheWrite1h: Int64 = 0
        var costMicroCents: Int64 = 0

        mutating func add(
            requests: Int64,
            input: Int64,
            output: Int64,
            cacheRead: Int64,
            cacheWrite5m: Int64,
            cacheWrite1h: Int64,
            costMicroCents: Int64
        ) throws {
            self.requests = try adding(self.requests, requests)
            self.input = try adding(self.input, input)
            self.output = try adding(self.output, output)
            self.cacheRead = try adding(self.cacheRead, cacheRead)
            self.cacheWrite5m = try adding(self.cacheWrite5m, cacheWrite5m)
            self.cacheWrite1h = try adding(self.cacheWrite1h, cacheWrite1h)
            self.costMicroCents = try adding(self.costMicroCents, costMicroCents)
            // `cachedInputTokens` is exposed as a computed sum, so prove now
            // that all three cache counters fit together.
            _ = try adding(try adding(self.cacheRead, self.cacheWrite5m), self.cacheWrite1h)
        }
    }

    private static func adding(_ lhs: Int64, _ rhs: Int64) throws -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else { throw QuotaFailure.invalidResponse }
        return sum
    }

    private static func exportWindow(
        forRange range: OpenCodeUsageExportRange,
        now: Date
    ) -> Window {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let end = calendar.startOfDay(for: now).addingTimeInterval(86_400)
        let start = end.addingTimeInterval(-Double(range.dayCount) * 86_400)
        return Window(
            start: start,
            end: end,
            startOrdinal: ordinal(of: start),
            endOrdinal: ordinal(of: end)
        )
    }

    private static func ordinal(of date: Date) -> Int {
        Int((date.timeIntervalSince1970 / 86_400).rounded())
    }

    private static func dayOrdinal(_ value: String) -> Int? {
        let bytes = Array(value.utf8)
        guard bytes.count == 10, bytes[4] == 0x2D, bytes[7] == 0x2D else {
            return nil
        }

        func number(_ range: Range<Int>) -> Int? {
            var result = 0
            for index in range {
                let byte = bytes[index]
                guard byte >= 0x30, byte <= 0x39 else { return nil }
                result = result * 10 + Int(byte - 0x30)
            }
            return result
        }

        guard let year = number(0..<4),
              let month = number(5..<7),
              let day = number(8..<10),
              year >= 1970,
              (1...12).contains(month),
              (1...31).contains(day) else {
            return nil
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = utc
        components.year = year
        components.month = month
        components.day = day
        guard let date = calendar.date(from: components) else { return nil }
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        guard check.year == year, check.month == month, check.day == day else {
            return nil
        }
        return ordinal(of: date)
    }

    private static func isSafeText(
        _ value: String,
        allowEmpty: Bool,
        maximumScalars: Int
    ) -> Bool {
        if value.isEmpty { return allowEmpty }
        var count = 0
        for scalar in value.unicodeScalars {
            count += 1
            guard count <= maximumScalars else { return false }
            if scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) {
                return false
            }
            if scalar.value == 0x2028 || scalar.value == 0x2029 || scalar.value == 0xFEFF {
                return false
            }
        }
        return true
    }

    private static func isProviderOrModel(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 128 else { return false }
        return value.utf8.allSatisfy {
            $0 >= 0x21 && $0 <= 0x7E && $0 != 0x2C && $0 != 0x22
        }
    }

    private static func nonNegativeInteger(_ value: String) -> Int64? {
        guard !value.isEmpty, value.utf8.count <= 18 else { return nil }
        var result: Int64 = 0
        for byte in value.utf8 {
            guard byte >= 0x30, byte <= 0x39 else { return nil }
            result = result * 10 + Int64(byte - 0x30)
        }
        return result
    }

    private static func costUSDMicroCents(_ value: String) -> Int64? {
        let pieces = value.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 2,
              !pieces[0].isEmpty,
              pieces[0].utf8.count <= 9,
              pieces[1].utf8.count >= 2 else {
            return nil
        }
        guard let dollars = nonNegativeInteger(String(pieces[0])) else {
            return nil
        }
        let fraction = Array(pieces[1].utf8)
        guard fraction.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            return nil
        }
        if fraction.count > 8 {
            guard fraction[8...].allSatisfy({ $0 == 0x30 }) else { return nil }
        }
        let significant = Array(fraction.prefix(8))
        var micro: Int64 = 0
        for byte in significant {
            micro = micro * 10 + Int64(byte - 0x30)
        }
        for _ in significant.count..<8 {
            micro *= 10
        }
        let (scaled, overflow) = dollars.multipliedReportingOverflow(by: 100_000_000)
        guard !overflow else { return nil }
        let (result, sumOverflow) = scaled.addingReportingOverflow(micro)
        guard !sumOverflow else { return nil }
        return result
    }

    private static func splitFields(_ line: String) -> [String]? {
        var fields: [String] = []
        var field = ""
        var index = line.startIndex
        var quoted = false
        var closedQuote = false
        var atFieldStart = true

        while index < line.endIndex {
            let character = line[index]
            if quoted {
                if character == "\"" {
                    let next = line.index(after: index)
                    if next < line.endIndex, line[next] == "\"" {
                        field.append("\"")
                        index = line.index(after: next)
                        continue
                    }
                    quoted = false
                    closedQuote = true
                    index = next
                    continue
                }
                field.append(character)
                index = line.index(after: index)
                continue
            }

            switch character {
            case ",":
                fields.append(field)
                field = ""
                atFieldStart = true
                closedQuote = false
                index = line.index(after: index)
            case "\"":
                guard atFieldStart, field.isEmpty, !closedQuote else { return nil }
                quoted = true
                atFieldStart = false
                index = line.index(after: index)
            default:
                guard !closedQuote else { return nil }
                field.append(character)
                atFieldStart = false
                index = line.index(after: index)
            }
        }

        guard !quoted else { return nil }
        fields.append(field)
        return fields
    }
}
