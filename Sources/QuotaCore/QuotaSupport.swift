import Darwin
import Dispatch
import Foundation

enum TimeoutMarker: Error, Sendable {
    case expired
}

private enum TimeoutEvent<T: Sendable>: @unchecked Sendable {
    case value(T, UInt64)
    case failure(Error, UInt64)
    case timeout
}

private final class TimeoutEventSlot<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: TimeoutEvent<T>?

    func store(_ event: TimeoutEvent<T>) {
        lock.lock()
        if stored == nil {
            stored = event
        }
        lock.unlock()
    }

    func snapshot() -> TimeoutEvent<T>? {
        lock.lock()
        let event = stored
        lock.unlock()
        return event
    }
}

enum QuotaSupport {
    static let standardPath = "/usr/bin:/bin:/usr/sbin:/sbin"
    static let maxJSONBytes = 1_048_576
    static let maxErrorBytes = 16_384
    static let maxHTTPBytes = 65_536

    static func validateExecutable(_ url: URL) throws -> URL {
        guard url.isFileURL, url.path.hasPrefix("/") else {
            throw QuotaFailure.unsupported
        }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: resolved.path) else {
            throw QuotaFailure.unavailable
        }
        return resolved
    }

    static func validateDedicatedCodexHome(
        _ url: URL,
        additionalProtectedURLs: [URL] = []
    ) throws -> URL {
        guard url.isFileURL, url.path.hasPrefix("/") else {
            throw QuotaFailure.unsupported
        }

        let requested = url.standardizedFileURL.resolvingSymlinksInPath()
        let protected = protectedCodexHomes() + additionalProtectedURLs
        let canonicalProtected = protected.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        guard !canonicalProtected.contains(requested) else {
            throw QuotaFailure.unsupported
        }

        // Read-only validation: this function never creates, chmods, repairs,
        // or otherwise touches the selected directory. A missing path, a
        // permissive mode, or a leftover config file is reported to the caller
        // so the user can fix it manually.
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: requested.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw QuotaFailure.unavailable
        }

        let directory = requested.standardizedFileURL.resolvingSymlinksInPath()
        guard !canonicalProtected.contains(directory) else {
            throw QuotaFailure.unsupported
        }

        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
            guard let owner = attributes[.ownerAccountID] as? NSNumber,
                  owner.uint32Value == getuid() else {
                throw QuotaFailure.unsupported
            }
            guard let permissions = attributes[.posixPermissions] as? NSNumber,
                  (permissions.uint16Value & 0o777) == 0o700 else {
                throw QuotaFailure.unsupported
            }

            // app-server has no supported --ignore-user-config switch. A
            // dedicated login home may contain auth, Codex-owned runtime state,
            // and the bundled `.system` skills that the official app-server
            // installs on first launch. It must not contain user config, hooks,
            // rules, plugins, user-installed skills, or bundled marketplaces.
            // `.tmp` and `skills/.system` are official runtime artifacts, so
            // they are validated structurally instead of rejected by name.
            let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            for entry in entries {
                let lower = entry.lowercased()
                let entryURL = directory.appendingPathComponent(entry)
                switch lower {
                case ".tmp":
                    try validateCodexRuntimeTemporaryDirectory(entryURL)
                case "skills":
                    try validateCodexSystemSkillsDirectory(entryURL)
                case "config.toml",
                     "requirements.toml",
                     "hooks.json",
                     "hooks",
                     "agents.md",
                     "plugins",
                     "marketplaces",
                     "rules",
                     ".rules":
                    throw QuotaFailure.unsupported
                default:
                    if lower.hasSuffix(".rules") {
                        throw QuotaFailure.unsupported
                    }
                }
            }
        } catch let failure as QuotaFailure {
            throw failure
        } catch {
            throw QuotaFailure.unavailable
        }

        return directory
    }

    // `.tmp` is the official app-server's runtime scratch area. The verified
    // layout is a set of lock files plus an empty `.staging` directory. A
    // pending plugin payload is intentionally rejected because this reader
    // never permits plugins.
    private static func validateCodexRuntimeTemporaryDirectory(_ url: URL) throws {
        guard isPlainDirectory(url) else {
            throw QuotaFailure.unsupported
        }
        for entry in try directoryContents(url) {
            let child = url.appendingPathComponent(entry)
            if entry == ".staging" {
                guard isPlainDirectory(child), try directoryContents(child).isEmpty else {
                    throw QuotaFailure.unsupported
                }
            } else if entry.hasSuffix(".lock") {
                guard isPlainRegularFile(child) else {
                    throw QuotaFailure.unsupported
                }
            } else {
                throw QuotaFailure.unsupported
            }
        }
    }

    // `skills/.system` is the reserved namespace where the official CLI
    // installs its bundled skills. Only that namespace is tolerated; every
    // other entry under `skills` is a user or third-party skill.
    private static func validateCodexSystemSkillsDirectory(_ url: URL) throws {
        guard isPlainDirectory(url) else {
            throw QuotaFailure.unsupported
        }
        let entries = try directoryContents(url)
        guard entries.allSatisfy({ $0 == ".system" }) else {
            throw QuotaFailure.unsupported
        }
        guard entries.contains(".system") else { return }

        let system = url.appendingPathComponent(".system")
        guard isPlainDirectory(system) else {
            throw QuotaFailure.unsupported
        }
        let children = try directoryContents(system)
        let markerName = ".codex-system-skills.marker"
        guard children.contains(markerName) else {
            throw QuotaFailure.unsupported
        }
        for child in children {
            let childURL = system.appendingPathComponent(child)
            if child == markerName {
                guard isPlainRegularFile(childURL, maximumBytes: 256),
                      let marker = try? Data(contentsOf: childURL),
                      !marker.isEmpty else {
                    throw QuotaFailure.unsupported
                }
                continue
            }
            guard isPlainDirectory(childURL),
                  isPlainRegularFile(childURL.appendingPathComponent("SKILL.md")) else {
                throw QuotaFailure.unsupported
            }
            try rejectSymbolicLinks(in: childURL)
        }
    }

    private static func directoryContents(_ url: URL) throws -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: url.path)
        } catch {
            throw QuotaFailure.unavailable
        }
    }

    private static func isPlainDirectory(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func isPlainRegularFile(_ url: URL, maximumBytes: Int? = nil) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        if let maximumBytes, info.st_size < 0 || info.st_size > maximumBytes {
            return false
        }
        return true
    }

    // The bundled skill tree is data, not a trust extension. Reject symlinks
    // (and other special files) so a `.system` entry cannot point back at user
    // files or outside the dedicated home.
    private static func rejectSymbolicLinks(in root: URL) throws {
        var pending: [(url: URL, depth: Int)] = [(root, 0)]
        var inspected = 0
        while let item = pending.popLast() {
            guard item.depth <= 8 else {
                throw QuotaFailure.unsupported
            }
            for entry in try directoryContents(item.url) {
                inspected += 1
                guard inspected <= 4_096 else {
                    throw QuotaFailure.unsupported
                }
                let child = item.url.appendingPathComponent(entry)
                var info = stat()
                guard lstat(child.path, &info) == 0 else {
                    throw QuotaFailure.unavailable
                }
                switch info.st_mode & S_IFMT {
                case S_IFLNK:
                    throw QuotaFailure.unsupported
                case S_IFDIR:
                    pending.append((child, item.depth + 1))
                case S_IFREG:
                    continue
                default:
                    throw QuotaFailure.unsupported
                }
            }
        }
    }

    private static func protectedCodexHomes() -> [URL] {
        var homes: [URL] = []
        let currentHome = FileManager.default.homeDirectoryForCurrentUser
        homes.append(currentHome)
        homes.append(currentHome.appendingPathComponent(".codex", isDirectory: true))
        homes.append(URL(fileURLWithPath: "/", isDirectory: true))
        homes.append(URL(fileURLWithPath: "/tmp", isDirectory: true))
        homes.append(URL(fileURLWithPath: "/private/tmp", isDirectory: true))

        if let environmentHome = ProcessInfo.processInfo.environment["HOME"], !environmentHome.isEmpty {
            let url = URL(fileURLWithPath: environmentHome, isDirectory: true)
            homes.append(url)
            homes.append(url.appendingPathComponent(".codex", isDirectory: true))
        }
        if let activeCodexHome = ProcessInfo.processInfo.environment["CODEX_HOME"], !activeCodexHome.isEmpty {
            homes.append(URL(fileURLWithPath: activeCodexHome, isDirectory: true))
        }
        return homes
    }

    static func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaCore-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw QuotaFailure.unavailable
        }
        return url
    }

    static func removeTemporaryDirectory(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    static func codexEnvironment(codexHome: URL, scratch: URL) -> [String: String] {
        var environment: [String: String] = [
            "HOME": scratch.path,
            "TMPDIR": scratch.path,
            "CODEX_HOME": codexHome.path,
            "PATH": standardPath,
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "TERM": "dumb",
            "NO_COLOR": "1"
        ]
        if let user = ProcessInfo.processInfo.environment["USER"], !user.isEmpty {
            environment["USER"] = user
        }
        if let logname = ProcessInfo.processInfo.environment["LOGNAME"], !logname.isEmpty {
            environment["LOGNAME"] = logname
        }
        return environment
    }

    static func antigravityEnvironment(scratch: URL) -> [String: String] {
        var environment: [String: String] = [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "TMPDIR": scratch.path,
            "PATH": standardPath,
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "TERM": "dumb",
            "NO_COLOR": "1",
            "AGY_CLI_DISABLE_AUTO_UPDATE": "true"
        ]
        if let user = ProcessInfo.processInfo.environment["USER"], !user.isEmpty {
            environment["USER"] = user
        }
        if let logname = ProcessInfo.processInfo.environment["LOGNAME"], !logname.isEmpty {
            environment["LOGNAME"] = logname
        }
        return environment
    }

    static func parseISODate(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return date
        }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }

    static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func validatePercentUsed(_ value: Double) -> Double? {
        guard value.isFinite, value >= 0, value <= 100 else { return nil }
        return 100 - value
    }

    static func classifyFailureText(_ data: Data) -> QuotaFailure {
        let text = String(decoding: data, as: UTF8.self).lowercased()
        if text.contains("unauthorized") || text.contains("not logged in") ||
            text.contains("not signed in") || text.contains("please login") ||
            text.contains("please log in") || text.contains("sign in") ||
            text.contains("credential") || text.contains("http 401") ||
            text.contains("status 401") || text.contains("permission denied") {
            return .unauthorized
        }
        if text.contains("unknown command") || text.contains("unrecognized command") ||
            text.contains("requires antigravity cli v1.5.22") ||
            text.contains("gemini api key") {
            return .unsupported
        }
        if text.contains("rate limited") || text.contains("rate-limit") ||
            text.contains("too many requests") || text.contains("http 429") ||
            text.contains("status 429") {
            return .rateLimited(nil)
        }
        return .unavailable
    }

    static func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        onTimeout: @escaping @Sendable () -> Void,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let requested = seconds.isFinite ? max(0.001, seconds) : 0.001
        let maximumSeconds = Double(UInt64.max) / 1_000_000_000
        let nanoseconds = UInt64(min(requested, maximumSeconds) * 1_000_000_000)
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let (sum, overflow) = startedAt.addingReportingOverflow(nanoseconds)
        let deadline = overflow ? UInt64.max : sum
        let slot = TimeoutEventSlot<T>()

        return try await withThrowingTaskGroup(of: TimeoutEvent<T>.self) { group in
            group.addTask {
                let event: TimeoutEvent<T>
                do {
                    let value = try await operation()
                    event = .value(value, DispatchTime.now().uptimeNanoseconds)
                } catch {
                    event = .failure(error, DispatchTime.now().uptimeNanoseconds)
                }
                slot.store(event)
                return event
            }
            group.addTask {
                while true {
                    if let stored = slot.snapshot() {
                        switch stored {
                        case .value(_, let finishedAt), .failure(_, let finishedAt):
                            if finishedAt < deadline {
                                return stored
                            }
                            return .timeout
                        case .timeout:
                            return .timeout
                        }
                    }
                    let now = DispatchTime.now().uptimeNanoseconds
                    guard now < deadline else {
                        return .timeout
                    }
                    do {
                        try await Task.sleep(nanoseconds: deadline - now)
                    } catch {
                        throw CancellationError()
                    }
                }
            }

            do {
                guard let event = try await group.next() else {
                    throw QuotaFailure.unavailable
                }
                switch event {
                case .value(let value, let finishedAt) where finishedAt < deadline:
                    group.cancelAll()
                    return value
                case .failure(let error, let finishedAt) where finishedAt < deadline:
                    group.cancelAll()
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    throw error
                case .value, .failure, .timeout:
                    onTimeout()
                    group.cancelAll()
                    throw TimeoutMarker.expired
                }
            } catch {
                group.cancelAll()
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw error
            }
        }
    }
}
