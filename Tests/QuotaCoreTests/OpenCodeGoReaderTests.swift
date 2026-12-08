import Foundation
import XCTest
@testable import QuotaCore

private final class StubURLProtocol: URLProtocol {
    struct StubResponse {
        let status: Int
        let headers: [String: String]
        let body: Data
    }

    static var responder: ((URLRequest) throws -> StubResponse)?
    static var requests: [URLRequest] = []
    static var hang = false

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.requests.append(request)
        if Self.hang {
            return
        }
        guard let responder = Self.responder else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }

        do {
            let stub = try responder(request)
            guard let url = request.url,
                  let response = HTTPURLResponse(
                    url: url,
                    statusCode: stub.status,
                    httpVersion: "HTTP/1.1",
                    headerFields: stub.headers
                  ) else {
                throw URLError(.badServerResponse)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !stub.body.isEmpty {
                client?.urlProtocol(self, didLoad: stub.body)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class OpenCodeGoReaderTests: XCTestCase {
    private let endpoint = URL(string: "https://opencode.ai/inference/go/v1/usage")!

    override func setUp() {
        super.setUp()
        StubURLProtocol.responder = nil
        StubURLProtocol.requests = []
        StubURLProtocol.hang = false
    }

    override func tearDown() {
        StubURLProtocol.responder = nil
        StubURLProtocol.requests = []
        StubURLProtocol.hang = false
        super.tearDown()
    }

    func testUsageMetersAndAuthorization() async throws {
        let body = #"{"usage":{"rolling":{"status":"ok","percent":30,"resetsAt":"2026-11-21T15:00:00.000Z"},"weekly":{"status":"rate-limited","percent":100,"resetsAt":"2026-11-23T00:00:00.000Z"},"monthly":{"status":"ok","percent":50,"resetsAt":"2026-12-01T00:00:00.000Z"}}}"#
        StubURLProtocol.responder = { _ in
            StubURLProtocol.StubResponse(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: Data(body.utf8)
            )
        }

        let windows = try await QuotaReader.openCodeGo(
            key: "synthetic-key",
            sessionConfiguration: stubConfiguration(),
            timeout: 3
        )

        XCTAssertEqual(windows.map(\.remainingPercent), [70, 0, 50])
        XCTAssertEqual(windows.map(\.label), ["Rolling (5-hour)", "Weekly", "Monthly"])
        XCTAssertEqual(
            windows[0].resetsAt,
            QuotaSupport.parseISODate("2026-11-21T15:00:00.000Z")
        )
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        XCTAssertEqual(StubURLProtocol.requests[0].url, endpoint)
        XCTAssertEqual(StubURLProtocol.requests[0].httpMethod, "GET")
        XCTAssertEqual(
            StubURLProtocol.requests[0].value(forHTTPHeaderField: "Authorization"),
            "Bearer synthetic-key"
        )
        XCTAssertEqual(
            StubURLProtocol.requests[0].value(forHTTPHeaderField: "Cache-Control"),
            "no-cache"
        )
        XCTAssertEqual(
            StubURLProtocol.requests[0].cachePolicy,
            .reloadIgnoringLocalCacheData
        )
    }

    func testHTTPStatusMapping() async throws {
        StubURLProtocol.responder = { _ in
            StubURLProtocol.StubResponse(status: 401, headers: [:], body: Data())
        }
        await assertQuotaFailure(.unauthorized) {
            _ = try await QuotaReader.openCodeGo(
                key: "key",
                sessionConfiguration: stubConfiguration(),
                timeout: 3
            )
        }

        StubURLProtocol.responder = { _ in
            StubURLProtocol.StubResponse(status: 403, headers: [:], body: Data())
        }
        await assertQuotaFailure(.unsupported) {
            _ = try await QuotaReader.openCodeGo(
                key: "key",
                sessionConfiguration: stubConfiguration(),
                timeout: 3
            )
        }

        StubURLProtocol.responder = { _ in
            StubURLProtocol.StubResponse(
                status: 429,
                headers: ["Retry-After": "12"],
                body: Data()
            )
        }
        do {
            _ = try await QuotaReader.openCodeGo(
                key: "key",
                sessionConfiguration: stubConfiguration(),
                timeout: 3
            )
            XCTFail("Expected rateLimited")
        } catch let failure as QuotaFailure {
            guard case .rateLimited(let date?) = failure else {
                XCTFail("Expected rateLimited with a Retry-After date, got \(failure)")
                return
            }
            XCTAssertEqual(date.timeIntervalSinceNow, 12, accuracy: 2)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testExpiredResetTimeIsPreserved() async throws {
        let body = #"{"usage":{"rolling":{"status":"ok","percent":30,"resetsAt":"2000-01-01T00:00:00.000Z"},"weekly":{"status":"ok","percent":0,"resetsAt":"2026-11-23T00:00:00.000Z"},"monthly":{"status":"ok","percent":50,"resetsAt":"2026-12-01T00:00:00.000Z"}}}"#
        StubURLProtocol.responder = { _ in
            StubURLProtocol.StubResponse(status: 200, headers: [:], body: Data(body.utf8))
        }

        let windows = try await QuotaReader.openCodeGo(
            key: "key",
            sessionConfiguration: stubConfiguration(),
            timeout: 3
        )

        XCTAssertEqual(windows[0].resetsAt, QuotaSupport.parseISODate("2000-01-01T00:00:00.000Z"))
    }

    func testBadPercentFailsClosed() async throws {
        let body = #"{"usage":{"rolling":{"status":"ok","percent":101,"resetsAt":"2026-11-21T15:00:00.000Z"},"weekly":{"status":"ok","percent":1,"resetsAt":"2026-11-23T00:00:00.000Z"},"monthly":{"status":"ok","percent":1,"resetsAt":"2026-12-01T00:00:00.000Z"}}}"#
        StubURLProtocol.responder = { _ in
            StubURLProtocol.StubResponse(status: 200, headers: [:], body: Data(body.utf8))
        }

        await assertQuotaFailure(.invalidResponse) {
            _ = try await QuotaReader.openCodeGo(
                key: "key",
                sessionConfiguration: stubConfiguration(),
                timeout: 3
            )
        }
    }

    func testKeyWithControlCharactersIsRejectedBeforeRequest() async throws {
        await assertQuotaFailure(.unauthorized) {
            _ = try await QuotaReader.openCodeGo(
                key: "bad\r\nkey",
                sessionConfiguration: stubConfiguration(),
                timeout: 3
            )
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testCallerCancellationStaysCancellationError() async throws {
        StubURLProtocol.hang = true
        let task = Task {
            try await QuotaReader.openCodeGo(
                key: "key",
                sessionConfiguration: stubConfiguration(),
                timeout: 30
            )
        }
        for _ in 0..<100 where StubURLProtocol.requests.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected caller cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Cancellation mapped to \(error)")
        }
    }

    func testInconsistentRateLimitedStatusFailsClosed() async throws {
        let body = #"{"usage":{"rolling":{"status":"ok","percent":30,"resetsAt":"2026-11-21T15:00:00.000Z"},"weekly":{"status":"rate-limited","percent":99,"resetsAt":"2026-11-23T00:00:00.000Z"},"monthly":{"status":"ok","percent":50,"resetsAt":"2026-12-01T00:00:00.000Z"}}}"#
        StubURLProtocol.responder = { _ in
            StubURLProtocol.StubResponse(status: 200, headers: [:], body: Data(body.utf8))
        }

        await assertQuotaFailure(.invalidResponse) {
            _ = try await QuotaReader.openCodeGo(
                key: "key",
                sessionConfiguration: stubConfiguration(),
                timeout: 3
            )
        }
    }

    func testHungRequestTimesOutAndCancels() async throws {
        StubURLProtocol.hang = true

        let started = Date()
        await assertQuotaFailure(.unavailable) {
            _ = try await QuotaReader.openCodeGo(
                key: "key",
                sessionConfiguration: stubConfiguration(),
                timeout: 0.25
            )
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testResponseSizeIsBounded() async throws {
        StubURLProtocol.responder = { _ in
            StubURLProtocol.StubResponse(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: Data(repeating: 0x61, count: QuotaSupport.maxHTTPBytes + 1)
            )
        }

        await assertQuotaFailure(.invalidResponse) {
            _ = try await QuotaReader.openCodeGo(
                key: "key",
                sessionConfiguration: stubConfiguration(),
                timeout: 3
            )
        }
    }

    func testRedirectIsNotFollowed() async throws {
        StubURLProtocol.responder = { request in
            StubURLProtocol.StubResponse(
                status: 302,
                headers: ["Location": "https://example.invalid/redirected"],
                body: Data()
            )
        }

        await assertQuotaFailure(.unavailable) {
            _ = try await QuotaReader.openCodeGo(
                key: "key",
                sessionConfiguration: stubConfiguration(),
                timeout: 3
            )
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        XCTAssertEqual(StubURLProtocol.requests.first?.url, endpoint)
    }

    private func stubConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }
}
