import Foundation
import XCTest
@testable import AICopilot

/// Synthetic update-check tests only: a private URLProtocol serves every
/// response, and an in-memory defaults store keeps launches isolated.
@MainActor
final class AppUpdateCheckerTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Version ordering

    func testNumericComparisonTreatsZeroTwoTenAsNewerThanZeroTwoNine() {
        XCTAssertTrue(AppUpdateChecker.isNewer("v0.2.10", than: "0.2.9"))
        XCTAssertFalse(AppUpdateChecker.isNewer("v0.2.9", than: "0.2.9"))
        XCTAssertFalse(AppUpdateChecker.isNewer("v0.2.9", than: "0.2.10"))
        XCTAssertTrue(SemanticVersion(tag: "v1.0.0")! > SemanticVersion(tag: "v0.99.99")!)
    }

    func testSemanticSuffixIsNotAStableNumericTag() {
        XCTAssertNil(SemanticVersion(tag: "v0.3.0-rc.1"))
        XCTAssertNil(SemanticVersion(tag: "v0.3"))
        XCTAssertNil(SemanticVersion(tag: "release-0.3.0"))
        XCTAssertEqual(SemanticVersion(bundleVersion: "0.2.9-beta")!, SemanticVersion(tag: "0.2.9")!)
    }

    // MARK: - Release selection

    func testPrereleaseFlagIsAllowedAndHighestNumericTagWins() throws {
        let data = releasesJSON([
            release("v0.2.9"),
            release("v0.2.10", prerelease: true),
            release("v0.2.11-rc.1"),
            release("v0.2.8", draft: true)
        ])

        let selected = try AppUpdateChecker.selectLatestRelease(from: data)

        XCTAssertEqual(selected?.versionLabel, "v0.2.10")
        XCTAssertEqual(
            selected?.pageURL.absoluteString,
            "https://github.com/Bieyaotaiji-Byte/QuotaHelm/releases/tag/v0.2.10"
        )
    }

    func testDraftWrongURLOtherHostAndMissingArm64AssetAreIgnored() throws {
        let data = releasesJSON([
            release("v9.9.9", draft: true),
            release("v0.4.0", pageURL: "https://github.com/attacker/QuotaHelm/releases/tag/v0.4.0"),
            release("v0.3.8", pageURL: "https://github.com/Bieyaotaiji-Byte/QuotaHelm/releases/tag/v0.3.0"),
            release("v0.3.7", pageURL: "https://github.com/Bieyaotaiji-Byte/QuotaHelm/releases/tag/v0.3.7?download=1"),
            release("v0.3.5", pageURL: "https://evil.example/QuotaHelm/releases/tag/v0.3.5"),
            release("v0.3.4", assets: ["QuotaHelm-macos-x86_64.zip"]),
            release("v0.3.3", assets: ["QuotaHelm-macos-arm64.zip.sha256"]),
            release("v0.3.0")
        ])

        let selected = try AppUpdateChecker.selectLatestRelease(from: data)

        XCTAssertEqual(selected?.versionLabel, "v0.3.0")
        XCTAssertEqual(selected?.pageURL.host, "github.com")
    }

    func testMalformedPayloadThrowsInsteadOfInventingARelease() {
        XCTAssertThrowsError(
            try AppUpdateChecker.selectLatestRelease(from: Data("not-json".utf8))
        ) { error in
            XCTAssertEqual(error as? UpdateCheckError, .invalidPayload)
        }
    }

    // MARK: - Applying results

    func testNewerReleaseBecomesAvailableAndEqualVersionDoesNot() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond(status: 200, json: releasesJSON([release("v0.2.10")]))

        let checker = makeChecker(currentVersion: "0.2.9")
        checker.checkNow()
        let foundNewer = await waitUntil { !checker.isChecking && checker.latestRelease != nil }
        XCTAssertTrue(foundNewer)

        XCTAssertEqual(checker.latestRelease?.versionLabel, "v0.2.10")
        XCTAssertEqual(checker.availableRelease?.versionLabel, "v0.2.10")
        XCTAssertNil(checker.lastError)

        let current = makeChecker(currentVersion: "0.2.10")
        current.checkNow()
        let foundCurrent = await waitUntil { !current.isChecking && current.latestRelease != nil }
        XCTAssertTrue(foundCurrent)

        XCTAssertEqual(current.latestRelease?.versionLabel, "v0.2.10")
        XCTAssertNil(current.availableRelease)
    }

    func testHTTPFailureKeepsTheCachedAvailableReleaseAndReportsAnError() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond(status: 500, json: Data("{}".utf8))

        let checker = makeChecker(currentVersion: "0.2.9") { defaults in
            let cached = TestCachedRelease(
                versionLabel: "v0.2.10",
                pageURL: URL(string: "https://github.com/Bieyaotaiji-Byte/QuotaHelm/releases/tag/v0.2.10")!
            )
            defaults.set(try! JSONEncoder().encode(cached), forKey: AppUpdateChecker.latestReleaseDefaultsKey)
        }

        // The cached release is usable before any new request finishes.
        XCTAssertEqual(checker.availableRelease?.versionLabel, "v0.2.10")

        checker.checkNow()
        let failed = await waitUntil { !checker.isChecking && checker.lastError != nil }
        XCTAssertTrue(failed)

        XCTAssertEqual(checker.availableRelease?.versionLabel, "v0.2.10")
        XCTAssertEqual(checker.latestRelease?.versionLabel, "v0.2.10")
        XCTAssertTrue(checker.lastError?.contains("500") == true)
    }

    func testPayloadWithoutAnEligibleAssetClearsTheStaleLatestRelease() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond(
            status: 200,
            json: releasesJSON([release("v0.3.0", assets: ["QuotaHelm-macos-x86_64.zip"])])
        )

        let checker = makeChecker(currentVersion: "0.2.9") { defaults in
            let cached = TestCachedRelease(
                versionLabel: "v0.2.10",
                pageURL: URL(string: "https://github.com/Bieyaotaiji-Byte/QuotaHelm/releases/tag/v0.2.10")!
            )
            defaults.set(try! JSONEncoder().encode(cached), forKey: AppUpdateChecker.latestReleaseDefaultsKey)
        }

        checker.checkNow()
        let completed = await waitUntil {
            StubURLProtocol.requestCount == 1 && !checker.isChecking
        }
        XCTAssertTrue(completed)

        XCTAssertNil(checker.latestRelease)
        XCTAssertNil(checker.availableRelease)
        XCTAssertNil(checker.lastError)
    }

    // MARK: - Scheduling and concurrency

    func testConcurrentManualChecksShareOneRequest() async {
        StubURLProtocol.reset()
        StubURLProtocol.respond(status: 200, json: releasesJSON([release("v0.2.10")]), delay: 0.2)

        let checker = makeChecker()
        checker.checkNow()
        checker.checkNow()

        let merged = await waitUntil {
            StubURLProtocol.requestCount == 1 && !checker.isChecking && checker.availableRelease != nil
        }
        XCTAssertTrue(merged)
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    func testStartIsIdempotentAndDoesNotRepeatWithinTheInterval() async {
        StubURLProtocol.reset()
        StubURLProtocol.respond(status: 200, json: releasesJSON([release("v0.2.10")]))

        let checker = makeChecker(automaticDelay: 0.05, checkInterval: 24 * 60 * 60)
        checker.start()
        checker.start()

        let completed = await waitUntil { !checker.isChecking && checker.latestRelease != nil }
        XCTAssertTrue(completed)
        try? await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    func testManualCheckRunsWhenAutomaticChecksAreDisabled() async {
        StubURLProtocol.reset()
        StubURLProtocol.respond(status: 200, json: releasesJSON([release("v0.2.10")]))

        let checker = makeChecker(enabled: false)
        XCTAssertFalse(checker.isEnabled)

        checker.checkNow()
        let completed = await waitUntil { !checker.isChecking && checker.latestRelease != nil }
        XCTAssertTrue(completed)

        XCTAssertEqual(checker.latestRelease?.versionLabel, "v0.2.10")
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    func testDisablingAutomaticChecksCancelsTheScheduledRequest() async {
        StubURLProtocol.reset()
        StubURLProtocol.respond(status: 200, json: releasesJSON([release("v0.2.10")]))

        let checker = makeChecker(automaticDelay: 0.2)
        checker.start()
        checker.isEnabled = false

        try? await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertEqual(StubURLProtocol.requestCount, 0)
        XCTAssertFalse(checker.isChecking)
    }

    func testDisablingDuringAnAutomaticCheckDiscardsTheLateResult() async {
        StubURLProtocol.reset()
        StubURLProtocol.respond(status: 200, json: releasesJSON([release("v0.2.10")]), delay: 0.5)

        let checker = makeChecker(automaticDelay: 0.01)
        checker.start()

        let reachedNetwork = await waitUntil { StubURLProtocol.requestCount == 1 }
        XCTAssertTrue(reachedNetwork)
        checker.isEnabled = false

        try? await Task.sleep(nanoseconds: 700_000_000)

        XCTAssertEqual(StubURLProtocol.requestCount, 1)
        XCTAssertNil(checker.latestRelease)
        XCTAssertNil(checker.availableRelease)
        XCTAssertFalse(checker.isChecking)
        XCTAssertNil(checker.lastError)
    }

    func testOversizedResponseIsRejected() async {
        StubURLProtocol.reset()
        StubURLProtocol.respond(
            status: 200,
            json: Data(count: AppUpdateChecker.maximumResponseBytes + 1)
        )

        let checker = makeChecker()
        checker.checkNow()
        let failed = await waitUntil { !checker.isChecking && checker.lastError != nil }
        XCTAssertTrue(failed)
        XCTAssertNil(checker.latestRelease)
    }

    func testPersistedAttemptTimeThrottlesTheNextLaunch() async {
        StubURLProtocol.reset()
        StubURLProtocol.respond(status: 200, json: releasesJSON([release("v0.2.10")]))

        let checker = makeChecker(automaticDelay: 0.02) { defaults in
            defaults.set(self.fixedNow, forKey: AppUpdateChecker.lastCheckedDefaultsKey)
        }

        checker.start()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(StubURLProtocol.requestCount, 0)

        // A manual check is never throttled.
        checker.checkNow()
        let completed = await waitUntil { !checker.isChecking && checker.latestRelease != nil }
        XCTAssertTrue(completed)
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    func testRequestUsesFixedAnonymousGitHubEndpoint() async {
        StubURLProtocol.reset()
        StubURLProtocol.respond(status: 200, json: releasesJSON([release("v0.2.10")]))

        let checker = makeChecker()
        checker.checkNow()
        let completed = await waitUntil {
            StubURLProtocol.requestCount == 1 && !checker.isChecking && checker.latestRelease != nil
        }
        XCTAssertTrue(completed)

        let request = StubURLProtocol.lastRequest
        XCTAssertEqual(request?.url?.absoluteString, AppUpdateChecker.releasesAPIURL.absoluteString)
        XCTAssertEqual(request?.url?.host, "api.github.com")
        XCTAssertNil(request?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
    }

    // MARK: - Helpers

    private func makeChecker(
        currentVersion: String = "0.2.9",
        enabled: Bool = true,
        automaticDelay: TimeInterval = 0.05,
        checkInterval: TimeInterval = AppUpdateChecker.defaultCheckInterval,
        prepare: (UpdateMemoryDefaults) -> Void = { _ in }
    ) -> AppUpdateChecker {
        let defaults = UpdateMemoryDefaults()
        defaults.set(enabled, forKey: AppUpdateChecker.enabledDefaultsKey)
        prepare(defaults)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)

        return AppUpdateChecker(
            defaults: defaults,
            session: session,
            currentVersion: currentVersion,
            now: { self.fixedNow },
            automaticCheckDelay: automaticDelay,
            checkInterval: checkInterval
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 3,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func release(
        _ tag: String,
        draft: Bool = false,
        prerelease: Bool = true,
        pageURL: String? = nil,
        assets: [String] = ["QuotaHelm-macos-arm64.zip"]
    ) -> [String: Any] {
        [
            "tag_name": tag,
            "draft": draft,
            "prerelease": prerelease,
            "html_url": pageURL ?? "https://github.com/Bieyaotaiji-Byte/QuotaHelm/releases/tag/\(tag)",
            "assets": assets.map { ["name": $0] }
        ]
    }

    private func releasesJSON(_ releases: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: releases, options: [])
    }
}

// MARK: - Synthetic cache and network doubles

private struct TestCachedRelease: Codable {
    let versionLabel: String
    let pageURL: URL
}

private final class UpdateMemoryDefaults: UserDefaults {
    private var storage: [String: Any] = [:]

    init() {
        super.init(suiteName: "AppUpdateCheckerTests-\(UUID().uuidString)")!
    }

    override func object(forKey defaultName: String) -> Any? {
        storage[defaultName]
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        if let value {
            storage[defaultName] = value
        } else {
            storage.removeValue(forKey: defaultName)
        }
    }

    override func removeObject(forKey defaultName: String) {
        storage.removeValue(forKey: defaultName)
    }

    override func data(forKey defaultName: String) -> Data? {
        storage[defaultName] as? Data
    }
}

private final class StubURLProtocol: URLProtocol {
    private struct Stub {
        var statusCode: Int
        var body: Data
        var delay: TimeInterval
    }

    private static let lock = NSLock()
    private static var stub = Stub(statusCode: 200, body: Data("[]".utf8), delay: 0)
    private static var requests: [URLRequest] = []

    static var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.count
    }

    static var lastRequest: URLRequest? {
        lock.lock()
        defer { lock.unlock() }
        return requests.last
    }

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        stub = Stub(statusCode: 200, body: Data("[]".utf8), delay: 0)
        requests = []
    }

    static func respond(status: Int, json: Data, delay: TimeInterval = 0) {
        lock.lock()
        defer { lock.unlock() }
        stub = Stub(statusCode: status, body: json, delay: delay)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        let stub = Self.stub
        Self.lock.unlock()

        DispatchQueue.global().asyncAfter(deadline: .now() + stub.delay) { [weak self] in
            guard let self else { return }
            guard let url = self.request.url,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: stub.statusCode,
                      httpVersion: "HTTP/1.1",
                      headerFields: ["Content-Type": "application/json"]
                  )
            else { return }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: stub.body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
