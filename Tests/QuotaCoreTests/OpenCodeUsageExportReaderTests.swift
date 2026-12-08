import Foundation
import XCTest
@testable import QuotaCore

private final class ExportStubURLProtocol: URLProtocol {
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

final class OpenCodeUsageExportReaderTests: XCTestCase {
    private let endpoint = URL(string: "https://opencode.ai/console/api/v2/usage/export?range=30d")!
    private let now = QuotaSupport.parseISODate("2026-12-08T12:00:00Z")!
    private let header = [
        "day", "user_type", "user_id", "user_name", "provider", "model",
        "requests", "input_tokens", "output_tokens", "cache_read_tokens",
        "cache_write_5m_tokens", "cache_write_1h_tokens", "cost_micro_cents", "cost_usd"
    ]

    override func setUp() {
        super.setUp()
        ExportStubURLProtocol.responder = nil
        ExportStubURLProtocol.requests = []
        ExportStubURLProtocol.hang = false
    }

    override func tearDown() {
        ExportStubURLProtocol.responder = nil
        ExportStubURLProtocol.requests = []
        ExportStubURLProtocol.hang = false
        super.tearDown()
    }

    func testAggregatesCSVAndSendsExactBoundedRequest() async throws {
        let body = csv([
            "2026-12-08,member,user_01ABC,ada@example.com,opencode,claude-sonnet-5-5,10,1000,200,300,40,5,12345678,0.12345678",
            "2026-12-07,service_account,svcacct_01XYZ,CI Pipeline,opencode,claude-haiku-5-5,5,500,100,100,0,0,5000000,0.05",
            "2026-12-01,member,user_01ABC,ada@example.com,anthropic,claude-sonnet-4-6,2,200,50,0,0,0,0,0.00"
        ])
        ExportStubURLProtocol.responder = { _ in
            ExportStubURLProtocol.StubResponse(
                status: 200,
                headers: ["Content-Type": "text/csv; charset=utf-8"],
                body: body
            )
        }

        let summary = try await QuotaReader.openCodeUsageExport(
            key: "synthetic-key",
            range: .thirtyDays,
            sessionConfiguration: stubConfiguration(),
            timeout: 3,
            now: now
        )

        XCTAssertEqual(summary.range, .thirtyDays)
        XCTAssertEqual(summary.windowStart, QuotaSupport.parseISODate("2026-11-09T00:00:00Z")!)
        XCTAssertEqual(summary.windowEnd, QuotaSupport.parseISODate("2026-12-09T00:00:00Z")!)
        XCTAssertEqual(summary.requests, 17)
        XCTAssertEqual(summary.inputTokens, 1_700)
        XCTAssertEqual(summary.outputTokens, 350)
        XCTAssertEqual(summary.cacheReadTokens, 400)
        XCTAssertEqual(summary.cacheWrite5mTokens, 40)
        XCTAssertEqual(summary.cacheWrite1hTokens, 5)
        XCTAssertEqual(summary.cachedInputTokens, 445)
        XCTAssertEqual(summary.costMicroCents, 17_345_678)
        XCTAssertEqual(summary.rowCount, 3)
        XCTAssertEqual(summary.dayCount, 3)
        XCTAssertEqual(summary.accountCount, 2)

        XCTAssertEqual(ExportStubURLProtocol.requests.count, 1)
        let request = try XCTUnwrap(ExportStubURLProtocol.requests.first)
        XCTAssertEqual(request.url, endpoint)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Bearer synthetic-key"
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/csv")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testHeaderOnlyResponseIsZeroUsage() async throws {
        ExportStubURLProtocol.responder = { _ in
            ExportStubURLProtocol.StubResponse(
                status: 200,
                headers: ["Content-Type": "text/csv"],
                body: self.csv([])
            )
        }

        let summary = try await QuotaReader.openCodeUsageExport(
            key: "key",
            range: .sevenDays,
            sessionConfiguration: stubConfiguration(),
            timeout: 3,
            now: now
        )

        XCTAssertEqual(summary.requests, 0)
        XCTAssertEqual(summary.rowCount, 0)
        XCTAssertEqual(summary.dayCount, 0)
        XCTAssertEqual(summary.accountCount, 0)
        XCTAssertEqual(summary.windowStart, QuotaSupport.parseISODate("2026-12-02T00:00:00Z")!)
        XCTAssertEqual(ExportStubURLProtocol.requests.first?.url?.absoluteString, "https://opencode.ai/console/api/v2/usage/export?range=7d")
    }

    func testOpaqueMemberIDsAndQuotedNamesAreAccepted() throws {
        let body = csv([
            #"2026-12-08,member,example-opaque-id,"Doe, Jane",opencode,claude-sonnet-5-5,1,10,2,0,0,0,0,0.00"#,
            "2026-12-08,service_account,example-opaque-id,CI,opencode,claude-sonnet-5-5,2,10,2,0,0,0,0,0.00"
        ])
        let summary = try OpenCodeUsageCSV.parse(body, range: .thirtyDays, now: now)
        XCTAssertEqual(summary.requests, 3)
        XCTAssertEqual(summary.accountCount, 2)
    }

    func testEmptyUserNameIsAllowed() throws {
        let body = csv([
            "2026-12-08,member,user_01ABC,,opencode,claude-sonnet-5-5,1,10,2,0,0,0,0,0.00"
        ])
        let summary = try OpenCodeUsageCSV.parse(body, range: .thirtyDays, now: now)
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(summary.accountCount, 1)
    }

    func testStrictCSVRejections() throws {
        let valid = "2026-12-08,member,user_01ABC,ada@example.com,opencode,claude-sonnet-5-5,1,10,2,0,0,0,0,0.00"

        assertInvalidCSV(csv([valid], header: ["day"]), "short header")
        assertInvalidCSV(csv([valid + ",extra"]), "extra column")
        assertInvalidCSV(Data(csv([valid]).dropLast()), "missing CRLF")
        assertInvalidCSV(Data((header.joined(separator: ",") + "\n" + valid + "\n").utf8), "bare LF")
        assertInvalidCSV(Data(), "empty body")
        assertInvalidCSV(Data([0xEF, 0xBB, 0xBF]) + csv([valid]), "BOM")
        assertInvalidCSV(csv(["2026-12-09,member,user_01ABC,ada@example.com,opencode,claude-sonnet-5-5,1,10,2,0,0,0,0,0.00"]), "day after window")
        assertInvalidCSV(csv(["2026-11-08,member,user_01ABC,ada@example.com,opencode,claude-sonnet-5-5,1,10,2,0,0,0,0,0.00"]), "day before window")
        assertInvalidCSV(csv(["2026-11-30,member,user_01ABC,ada@example.com,opencode,claude-sonnet-5-5,1,10,2,0,0,0,0,0.00", valid]), "ascending days")
        assertInvalidCSV(csv([valid, valid]), "duplicate row key")
        assertInvalidCSV(csv(["2026-12-08,owner,user_01ABC,ada@example.com,opencode,claude-sonnet-5-5,1,10,2,0,0,0,0,0.00"]), "unknown user type")
        assertInvalidCSV(csv(["2026-12-08,service_account,,CI,opencode,claude-sonnet-5-5,1,10,2,0,0,0,0,0.00"]), "empty actor ID")
        assertInvalidCSV(csv(["2026-12-08,member,user_01ABC,ada@example.com,opencode,claude-sonnet-5-5,-1,10,2,0,0,0,0,0.00"]), "negative count")
        assertInvalidCSV(csv(["2026-12-08,member,user_01ABC,ada@example.com,opencode,claude-sonnet-5-5,1,10,2,0,0,0,0,0.01"]), "cost mismatch")
        assertInvalidCSV(csv(["2026-12-08,member,user_01ABC,ada@example.com,opencode,claude-sonnet-5-5,1,10,2,0,0,0,0,0.000000001"]), "sub-micro-cent cost")
        assertInvalidCSV(csv(["2026-12-08,member,user_01ABC,ada@example.com,opencode,claude-sonnet-5-5,1,10,2,0,0,0,0,0"]), "cost without decimals")
        assertInvalidCSV(csv(["2026-02-30,member,user_01ABC,ada@example.com,opencode,claude-sonnet-5-5,1,10,2,0,0,0,0,0.00"]), "impossible date")
        assertInvalidCSV(csv(["2026-12-08,member,user_01ABC,ada\u{0001}@example.com,opencode,claude-sonnet-5-5,1,10,2,0,0,0,0,0.00"]), "control character")
        assertInvalidCSV(csv(["2026-12-08,member,user_01ABC,ada@example.com,open,code,claude-sonnet-5-5,1,10,2,0,0,0,0,0"]), "unquoted comma")
        assertInvalidCSV(csv(["2026-12-08,member,user_01ABC,ada@example.com,opencode,claude-sonnet-5-5,1234567890123456789,10,2,0,0,0,0,0.00"]), "integer length bound")
        assertInvalidCSV(csv(["2026-12-08,member,user_01ABC,ada@example.com,opencode,claude sonnet,1,10,2,0,0,0,0,0.00"]), "space in model")
        assertInvalidCSV(Data([0xFF, 0xFE, 0x0D, 0x0A]), "invalid UTF-8")
    }

    func testHTTPStatusMapping() async throws {
        ExportStubURLProtocol.responder = { _ in
            ExportStubURLProtocol.StubResponse(status: 401, headers: [:], body: Data())
        }
        await assertQuotaFailure(.unauthorized) {
            _ = try await QuotaReader.openCodeUsageExport(
                key: "key", range: .thirtyDays,
                sessionConfiguration: stubConfiguration(), timeout: 3, now: now
            )
        }

        ExportStubURLProtocol.responder = { _ in
            ExportStubURLProtocol.StubResponse(status: 403, headers: [:], body: Data())
        }
        await assertQuotaFailure(.unsupported) {
            _ = try await QuotaReader.openCodeUsageExport(
                key: "key", range: .thirtyDays,
                sessionConfiguration: stubConfiguration(), timeout: 3, now: now
            )
        }

        ExportStubURLProtocol.responder = { _ in
            ExportStubURLProtocol.StubResponse(
                status: 429,
                headers: ["Retry-After": "12"],
                body: Data()
            )
        }
        do {
            _ = try await QuotaReader.openCodeUsageExport(
                key: "key", range: .thirtyDays,
                sessionConfiguration: stubConfiguration(), timeout: 3, now: now
            )
            XCTFail("Expected rateLimited")
        } catch let failure as QuotaFailure {
            guard case .rateLimited(let date?) = failure else {
                XCTFail("Expected a Retry-After date, got \(failure)")
                return
            }
            XCTAssertEqual(date.timeIntervalSinceNow, 12, accuracy: 3)
        }

        ExportStubURLProtocol.responder = { _ in
            ExportStubURLProtocol.StubResponse(status: 503, headers: [:], body: Data())
        }
        await assertQuotaFailure(.unavailable) {
            _ = try await QuotaReader.openCodeUsageExport(
                key: "key", range: .thirtyDays,
                sessionConfiguration: stubConfiguration(), timeout: 3, now: now
            )
        }
    }

    func testWrongContentTypeFailsClosed() async throws {
        ExportStubURLProtocol.responder = { _ in
            ExportStubURLProtocol.StubResponse(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: self.csv([])
            )
        }
        await assertQuotaFailure(.invalidResponse) {
            _ = try await QuotaReader.openCodeUsageExport(
                key: "key", range: .thirtyDays,
                sessionConfiguration: stubConfiguration(), timeout: 3, now: now
            )
        }
    }

    func testRedirectIsNotFollowed() async throws {
        ExportStubURLProtocol.responder = { _ in
            ExportStubURLProtocol.StubResponse(
                status: 302,
                headers: ["Location": "https://example.invalid/redirected"],
                body: Data()
            )
        }
        await assertQuotaFailure(.unavailable) {
            _ = try await QuotaReader.openCodeUsageExport(
                key: "key", range: .thirtyDays,
                sessionConfiguration: stubConfiguration(), timeout: 3, now: now
            )
        }
        XCTAssertEqual(ExportStubURLProtocol.requests.count, 1)
        XCTAssertEqual(ExportStubURLProtocol.requests.first?.url, endpoint)
    }

    func testDeclaredOversizeResponseFailsClosed() async throws {
        ExportStubURLProtocol.responder = { _ in
            ExportStubURLProtocol.StubResponse(
                status: 200,
                headers: [
                    "Content-Type": "text/csv",
                    "Content-Length": "\(OpenCodeUsageCSV.maximumBytes + 1)"
                ],
                body: Data()
            )
        }
        await assertQuotaFailure(.invalidResponse) {
            _ = try await QuotaReader.openCodeUsageExport(
                key: "key", range: .thirtyDays,
                sessionConfiguration: stubConfiguration(), timeout: 5, now: now
            )
        }
    }

    func testHungRequestTimesOutAndCancels() async throws {
        ExportStubURLProtocol.hang = true
        let started = Date()
        await assertQuotaFailure(.unavailable) {
            _ = try await QuotaReader.openCodeUsageExport(
                key: "key", range: .thirtyDays,
                sessionConfiguration: stubConfiguration(), timeout: 0.25, now: now
            )
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertEqual(ExportStubURLProtocol.requests.count, 1)
    }

    func testUnsafeKeyIsRejectedBeforeRequest() async throws {
        for key in ["bad key", "bad\r\nkey", ""] {
            await assertQuotaFailure(.unauthorized) {
                _ = try await QuotaReader.openCodeUsageExport(
                    key: key, range: .thirtyDays,
                    sessionConfiguration: stubConfiguration(), timeout: 3, now: now
                )
            }
        }
        XCTAssertTrue(ExportStubURLProtocol.requests.isEmpty)
    }

    private func csv(_ rows: [String], header: [String]? = nil) -> Data {
        let lines = [(header ?? self.header).joined(separator: ",")] + rows
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    private func assertInvalidCSV(
        _ data: Data,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            _ = try OpenCodeUsageCSV.parse(data, range: .thirtyDays, now: now)
            XCTFail("Expected invalidResponse for \(message)", file: file, line: line)
        } catch let failure as QuotaFailure {
            guard case .invalidResponse = failure else {
                XCTFail("Expected invalidResponse for \(message), got \(failure)", file: file, line: line)
                return
            }
        } catch {
            XCTFail("Expected QuotaFailure for \(message), got \(error)", file: file, line: line)
        }
    }

    private func stubConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ExportStubURLProtocol.self]
        return configuration
    }
}
