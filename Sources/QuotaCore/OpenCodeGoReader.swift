import Foundation

// Trust boundary: the public API has one fixed HTTPS endpoint and a caller-held
// opaque key. The request is non-cached, bounded in time and bytes, and never
// follows redirects. Error bodies are not logged or surfaced.

private struct OpenCodeUsageEnvelope: Decodable {
    let usage: OpenCodeUsage
}

private struct OpenCodeUsage: Decodable {
    let rolling: OpenCodeMeter
    let weekly: OpenCodeMeter
    let monthly: OpenCodeMeter
}

private struct OpenCodeMeter: Decodable {
    let status: String
    let percent: Int
    let resetsAt: String
}

private enum OpenCodeEndpoint {
    static let usage = URL(string: "https://opencode.ai/inference/go/v1/usage")!

    static func isOfficialUsageURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        return components.scheme == "https" &&
            components.host == "opencode.ai" &&
            components.user == nil &&
            components.password == nil &&
            (components.port == nil || components.port == 443) &&
            components.path == "/inference/go/v1/usage" &&
            components.query == nil &&
            components.fragment == nil
    }
}

private struct HTTPPayload: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data
}

private final class BoundedHTTPLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private var continuation: CheckedContinuation<HTTPPayload, Error>?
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
        authorization: String,
        configuration: URLSessionConfiguration,
        timeout: TimeInterval
    ) async throws -> HTTPPayload {
        let endpoint = OpenCodeEndpoint.usage
        guard OpenCodeEndpoint.isOfficialUsageURL(endpoint) else {
            throw QuotaFailure.unsupported
        }
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                self.continuation = continuation
                self.expectedURL = endpoint
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                self.session = session
                var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
                request.httpMethod = "GET"
                request.setValue(authorization, forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Accept")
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
            dataTask.cancel()
            finish(.failure(QuotaFailure.invalidResponse))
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
        let body = buffer
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { partial, item in
            if let key = item.key as? String, let value = item.value as? String {
                partial[key] = value
            }
        }
        let payload = HTTPPayload(
            statusCode: response.statusCode,
            headers: headers,
            body: body
        )
        lock.unlock()
        finish(.success(payload))
    }

    private func finish(_ result: Result<HTTPPayload, Error>) {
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

extension QuotaReader {
    static func openCodeGo(
        key: String,
        sessionConfiguration: URLSessionConfiguration? = nil,
        timeout: TimeInterval = 15
    ) async throws -> [QuotaWindow] {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty,
              !trimmedKey.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw QuotaFailure.unauthorized
        }

        guard OpenCodeEndpoint.isOfficialUsageURL(OpenCodeEndpoint.usage) else {
            throw QuotaFailure.unsupported
        }
        let configuration = sessionConfiguration ?? .ephemeral
        let loader = BoundedHTTPLoader(maxBytes: QuotaSupport.maxHTTPBytes)

        let payload: HTTPPayload
        do {
            payload = try await QuotaSupport.withTimeout(
                seconds: timeout,
                onTimeout: { loader.cancel() },
                operation: {
                    try await loader.load(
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

        switch payload.statusCode {
        case 200..<300:
            break
        case 401:
            throw QuotaFailure.unauthorized
        case 403:
            throw QuotaFailure.unsupported
        case 429:
            throw QuotaFailure.rateLimited(parseRetryAfter(payload.headers))
        case 300..<400:
            throw QuotaFailure.unavailable
        default:
            throw QuotaFailure.unavailable
        }

        let envelope: OpenCodeUsageEnvelope
        do {
            envelope = try JSONDecoder().decode(OpenCodeUsageEnvelope.self, from: payload.body)
        } catch {
            throw QuotaFailure.invalidResponse
        }

        return try mapOpenCodeUsage(envelope.usage)
    }

    private static func mapOpenCodeUsage(_ usage: OpenCodeUsage) throws -> [QuotaWindow] {
        let meters: [(identifier: String, label: String, duration: Int?, meter: OpenCodeMeter)] = [
            ("rolling", "Rolling (5-hour)", 300, usage.rolling),
            ("weekly", "Weekly", 10_080, usage.weekly),
            // "Monthly" is the API's meter name, not a promised 30-day window.
            // Its exact duration is not exposed, so it stays unknown.
            ("monthly", "Monthly", nil, usage.monthly)
        ]
        return try meters.map { item in
            let meter = item.meter
            guard meter.status == "ok" || meter.status == "rate-limited",
                  meter.status != "rate-limited" || meter.percent == 100,
                  let remaining = QuotaSupport.validatePercentUsed(Double(meter.percent)),
                  let reset = QuotaSupport.parseISODate(meter.resetsAt) else {
                throw QuotaFailure.invalidResponse
            }
            return QuotaWindow(
                label: item.label,
                remainingPercent: remaining,
                remainingText: nil,
                resetsAt: reset,
                resetText: meter.resetsAt,
                windowDurationMinutes: item.duration,
                windowIdentifier: item.identifier
            )
        }
    }

    private static func parseRetryAfter(_ headers: [String: String]) -> Date? {
        guard let raw = headers.first(where: { $0.key.caseInsensitiveCompare("Retry-After") == .orderedSame })?.value else {
            return nil
        }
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
