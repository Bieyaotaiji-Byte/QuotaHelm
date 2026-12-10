import Combine
import Foundation

/// A published QuotaHelm release that is offered for viewing only.
///
/// The checker never downloads or installs an asset. `pageURL` is the official
/// GitHub release page, validated before it is stored or handed to the UI.
struct AvailableRelease: Equatable, Identifiable {
    let versionLabel: String
    let pageURL: URL

    var id: String { versionLabel }
}

/// Strict numeric `X.Y.Z` ordering used for release tags.
///
/// GitHub exposes a `prerelease` flag, but the official QuotaHelm repository
/// publishes every build through prereleases. Selection therefore uses the
/// numeric tag itself, and a semantic tag such as `v0.3.0-rc.1` is deliberately
/// outside the accepted shape.
struct SemanticVersion: Comparable, Equatable {
    let major: Int
    let minor: Int
    let patch: Int

    init?(tag: String) {
        var text = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.first == "v" || text.first == "V" {
            text.removeFirst()
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts.allSatisfy({ part in
                  !part.isEmpty && part.allSatisfy { $0 >= "0" && $0 <= "9" }
              }),
              let major = Int(parts[0]),
              let minor = Int(parts[1]),
              let patch = Int(parts[2])
        else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Bundle versions are ordinarily plain `X.Y.Z`; tolerate a trailing
    /// build/prerelease suffix so a locally built app still compares sanely.
    init?(bundleVersion: String) {
        let numeric = bundleVersion.split(whereSeparator: { $0 == "-" || $0 == "+" }).first
        self.init(tag: numeric.map(String.init) ?? bundleVersion)
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

enum UpdateCheckError: LocalizedError, Equatable {
    case invalidResponse
    case responseTooLarge
    case invalidPayload
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "GitHub 返回了无法识别的响应。"
        case .responseTooLarge:
            return "GitHub 响应过大，已停止检查。"
        case .invalidPayload:
            return "GitHub 发布信息格式不正确。"
        case let .http(code):
            if code == 403 || code == 429 {
                return "GitHub 暂时限制了匿名检查，请稍后再试。（HTTP \(code)）"
            }
            if code == 404 {
                return "未找到官方发布仓库。（HTTP 404）"
            }
            return "检查失败：GitHub 返回 HTTP \(code)。"
        }
    }
}

/// Anonymous, read-only update check against the official QuotaHelm releases.
///
/// Design boundaries:
/// - `start()` is idempotent and only starts the low-frequency loop; `checkNow()`
///   works even when automatic checks are disabled.
/// - Automatic checks are throttled across launches by the persisted attempt
///   time. The last successfully discovered release is persisted too, so an
///   offline launch can still offer a previously found version.
/// - One in-flight request is shared by every caller. Failures keep the last
///   known release and surface only an error string.
/// - Only the first 30 release entries are requested. Drafts, non-numeric tags,
///   releases without a macOS arm64 ZIP, and pages that are not the official
///   GitHub release URL are ignored.
@MainActor
final class AppUpdateChecker: ObservableObject {
    nonisolated static let repository = "Bieyaotaiji-Byte/QuotaHelm"
    nonisolated static let releasesAPIURL = URL(
        string: "https://api.github.com/repos/\(repository)/releases?per_page=30"
    )!
    nonisolated static let releasesPageURL = URL(
        string: "https://github.com/\(repository)/releases"
    )!
    nonisolated static let defaultCheckInterval: TimeInterval = 24 * 60 * 60
    nonisolated static let maximumResponseBytes = 2 * 1024 * 1024

    nonisolated static let enabledDefaultsKey = "quotahelm.appUpdate.autoCheckEnabled"
    nonisolated static let lastCheckedDefaultsKey = "quotahelm.appUpdate.lastCheckedAt"
    nonisolated static let latestReleaseDefaultsKey = "quotahelm.appUpdate.latestRelease"

    /// Newer than `currentVersion`, if one was found. Kept across launches.
    @Published private(set) var availableRelease: AvailableRelease?
    /// Highest eligible release seen, even when it equals the running version.
    @Published private(set) var latestRelease: AvailableRelease?
    @Published private(set) var isChecking = false
    @Published private(set) var lastError: String?
    @Published private(set) var lastCheckedAt: Date?

    /// Automatic checking defaults to on. Turning it off cancels the timer and
    /// any in-flight automatic request; a manual check still works.
    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.enabledDefaultsKey)
            if isEnabled {
                if started { armAutomaticLoop() }
            } else {
                autoLoopTask?.cancel()
                autoLoopTask = nil
                if isChecking && !activeCheckIsManual {
                    // Invalidate the late completion so a cancelled automatic
                    // request cannot publish a result after the toggle changed.
                    checkGeneration += 1
                    isChecking = false
                    activeCheckIsManual = false
                }
            }
        }
    }

    let currentVersion: String

    private let defaults: UserDefaults
    private let session: URLSession
    private let now: () -> Date
    private let automaticCheckDelay: TimeInterval
    private let checkInterval: TimeInterval

    private var started = false
    private var autoLoopTask: Task<Void, Never>?
    private var manualTask: Task<Void, Never>?
    private var manualTaskID: UUID?
    private var checkGeneration = 0
    private var activeCheckIsManual = false

    init(
        defaults: UserDefaults = .standard,
        session: URLSession? = nil,
        currentVersion: String? = nil,
        now: @escaping () -> Date = Date.init,
        automaticCheckDelay: TimeInterval = 3,
        checkInterval: TimeInterval = AppUpdateChecker.defaultCheckInterval
    ) {
        self.defaults = defaults
        self.session = session ?? Self.makeSession()
        self.currentVersion = Self.normalizedCurrentVersion(
            currentVersion ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        )
        self.now = now
        self.automaticCheckDelay = max(0, automaticCheckDelay)
        self.checkInterval = max(60, checkInterval)
        self.isEnabled = defaults.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true
        self.lastCheckedAt = defaults.object(forKey: Self.lastCheckedDefaultsKey) as? Date

        if let data = defaults.data(forKey: Self.latestReleaseDefaultsKey),
           let cached = try? JSONDecoder().decode(CachedRelease.self, from: data),
           let pageURL = Self.officialReleasePageURL(cached.pageURL.absoluteString, tag: cached.versionLabel) {
            let release = AvailableRelease(versionLabel: cached.versionLabel, pageURL: pageURL)
            self.latestRelease = release
            self.availableRelease = Self.isNewer(release.versionLabel, than: self.currentVersion)
                ? release
                : nil
        }
    }

    // MARK: - Lifecycle

    /// Starts the automatic loop once. Calling it again is a no-op.
    func start() {
        guard !started else { return }
        started = true
        guard isEnabled else { return }
        armAutomaticLoop()
    }

    /// Stops automatic work and cancels any check in flight. Cached values stay.
    func stop() {
        started = false
        autoLoopTask?.cancel()
        autoLoopTask = nil
        manualTask?.cancel()
        manualTask = nil
        manualTaskID = nil
        checkGeneration += 1
        isChecking = false
        activeCheckIsManual = false
    }

    /// Manual checks bypass the automatic toggle and the 24-hour throttle.
    /// A check already in flight is shared rather than duplicated.
    func checkNow() {
        guard manualTask == nil, !isChecking else { return }
        let id = UUID()
        manualTaskID = id
        manualTask = Task { [weak self] in
            guard let self else { return }
            await self.runCheck(manual: true)
            if self.manualTaskID == id {
                self.manualTask = nil
                self.manualTaskID = nil
            }
        }
    }

    // MARK: - Scheduling

    private func armAutomaticLoop() {
        autoLoopTask?.cancel()
        autoLoopTask = nil
        guard started, isEnabled else { return }

        autoLoopTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let delay = self.delayUntilNextAutomaticCheck()
                if delay > 0 {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled, self.started, self.isEnabled else { return }
                await self.runCheck(manual: false)
                guard !Task.isCancelled else { return }
            }
        }
    }

    private func delayUntilNextAutomaticCheck() -> TimeInterval {
        guard let lastCheckedAt else { return automaticCheckDelay }
        let due = lastCheckedAt.addingTimeInterval(checkInterval)
        return max(0, due.timeIntervalSince(now()))
    }

    // MARK: - Checking

    private func runCheck(manual: Bool) async {
        guard !isChecking else { return }
        guard manual || isEnabled else { return }

        isChecking = true
        lastError = nil
        activeCheckIsManual = manual
        let generation = checkGeneration
        let attemptAt = now()
        lastCheckedAt = attemptAt
        // Record the attempt before the request. A failed or offline launch
        // must not retry on every restart.
        defaults.set(attemptAt, forKey: Self.lastCheckedDefaultsKey)

        defer {
            if generation == checkGeneration {
                isChecking = false
                activeCheckIsManual = false
            }
            // A manual check changes the throttle anchor; replace a sleeping
            // automatic loop so the next automatic check is ~24h from now.
            if generation == checkGeneration, manual, started, isEnabled {
                armAutomaticLoop()
            }
        }

        do {
            let latest = try await fetchLatestRelease()
            guard generation == checkGeneration, !Task.isCancelled else { return }
            apply(latest: latest)
        } catch {
            guard generation == checkGeneration, !Task.isCancelled else { return }
            if Self.isCancellation(error) { return }
            // Keep the last known release: a transient network failure should
            // not erase an update the user can still act on.
            lastError = Self.message(for: error)
        }
    }

    private func fetchLatestRelease() async throws -> AvailableRelease? {
        var request = URLRequest(url: Self.releasesAPIURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("QuotaHelm/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)

        guard let http = response as? HTTPURLResponse,
              http.url?.scheme?.lowercased() == "https",
              http.url?.host?.lowercased() == "api.github.com",
              http.url?.port == nil || http.url?.port == 443,
              http.url?.path == "/repos/\(Self.repository)/releases"
        else {
            throw UpdateCheckError.invalidResponse
        }
        guard http.statusCode == 200 else {
            throw UpdateCheckError.http(http.statusCode)
        }
        if http.expectedContentLength > Int64(Self.maximumResponseBytes)
            || data.count > Self.maximumResponseBytes {
            throw UpdateCheckError.responseTooLarge
        }
        return try Self.selectLatestRelease(from: data)
    }

    private func apply(latest: AvailableRelease?) {
        latestRelease = latest
        if let latest, Self.isNewer(latest.versionLabel, than: currentVersion) {
            availableRelease = latest
        } else {
            availableRelease = nil
        }

        if let latest,
           let data = try? JSONEncoder().encode(
               CachedRelease(versionLabel: latest.versionLabel, pageURL: latest.pageURL)
           ) {
            defaults.set(data, forKey: Self.latestReleaseDefaultsKey)
        } else if latest == nil {
            defaults.removeObject(forKey: Self.latestReleaseDefaultsKey)
        }
    }

    // MARK: - Release selection

    /// Decodes GitHub's release array and returns the highest numeric tag that
    /// is not a draft, has a macOS arm64 ZIP asset, and links to the official
    /// repository's release page. A prerelease flag is intentionally allowed.
    nonisolated static func selectLatestRelease(from data: Data) throws -> AvailableRelease? {
        let releases: [ReleasePayload]
        do {
            releases = try JSONDecoder().decode([ReleasePayload].self, from: data)
        } catch {
            throw UpdateCheckError.invalidPayload
        }

        var best: (version: SemanticVersion, release: AvailableRelease)?
        for payload in releases {
            guard !payload.draft,
                  let version = SemanticVersion(tag: payload.tagName),
                  let pageURL = officialReleasePageURL(payload.htmlURL, tag: payload.tagName),
                  payload.assets.contains(where: { isMacOSARM64Zip($0.name) })
            else { continue }

            let release = AvailableRelease(versionLabel: payload.tagName, pageURL: pageURL)
            if let current = best {
                if version > current.version {
                    best = (version, release)
                }
            } else {
                best = (version, release)
            }
        }
        return best?.release
    }

    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let candidate = SemanticVersion(tag: candidate),
              let current = SemanticVersion(bundleVersion: current)
        else { return false }
        return candidate > current
    }

    nonisolated static func isMacOSARM64Zip(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".zip")
            && lower.contains("macos")
            && lower.contains("arm64")
    }

    nonisolated static func officialReleasePageURL(_ raw: String, tag: String) -> URL? {
        guard SemanticVersion(tag: tag) != nil,
              let url = URL(string: raw),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "github.com",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil,
              components.percentEncodedPath == "/\(repository)/releases/tag/\(tag)"
        else { return nil }
        return url
    }

    nonisolated static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 25
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: RejectUpdateRedirects(), delegateQueue: nil)
    }

    nonisolated static func normalizedCurrentVersion(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return "0.0.0" }
        if trimmed.first == "v" || trimmed.first == "V" {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    nonisolated static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    nonisolated static func message(for error: Error) -> String {
        if let updateError = error as? UpdateCheckError {
            return updateError.errorDescription ?? "检查失败。"
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return "网络不可用，请稍后再试。"
            case .timedOut:
                return "检查超时，请稍后再试。"
            case .cancelled:
                return "检查已取消。"
            default:
                return "网络错误：\(urlError.localizedDescription)"
            }
        }
        return "检查失败：\(error.localizedDescription)"
    }
}

// MARK: - Wire format

private final class RejectUpdateRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private extension AppUpdateChecker {
    struct CachedRelease: Codable {
        let versionLabel: String
        let pageURL: URL
    }

    struct AssetPayload: Decodable {
        let name: String
    }

    struct ReleasePayload: Decodable {
        let tagName: String
        let draft: Bool
        /// Decoded for completeness; the official repository marks every
        /// release as a prerelease, so the flag must not hide an update.
        let prerelease: Bool
        let htmlURL: String
        let assets: [AssetPayload]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case draft
            case prerelease
            case htmlURL = "html_url"
            case assets
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            tagName = try container.decodeIfPresent(String.self, forKey: .tagName) ?? ""
            draft = try container.decodeIfPresent(Bool.self, forKey: .draft) ?? false
            prerelease = try container.decodeIfPresent(Bool.self, forKey: .prerelease) ?? false
            htmlURL = try container.decodeIfPresent(String.self, forKey: .htmlURL) ?? ""
            assets = try container.decodeIfPresent([AssetPayload].self, forKey: .assets) ?? []
        }
    }
}
