import Foundation
import XCTest
@testable import QuotaCore

final class CodexReaderTests: XCTestCase {
    func testHandshakeAndDeduplicatedRateLimitPools() async throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)
        let capture = temp.url.appendingPathComponent("methods.txt")
        let cwdCapture = temp.url.appendingPathComponent("cwd.txt")
        let metadataCapture = temp.url.appendingPathComponent("metadata.txt")
        let rateJSON = """
        {"rateLimits":{"limitId":"codex","limitName":"Codex","primary":{"usedPercent":99,"windowDurationMins":300,"resetsAt":1800000000},"secondary":{"usedPercent":99,"windowDurationMins":10080,"resetsAt":1800604800}},"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":"Codex","primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":1800000000},"secondary":{"usedPercent":60,"windowDurationMins":10080,"resetsAt":1800604800}},"codex_spark":{"limitId":"codex_spark","limitName":"Spark","primary":{"usedPercent":5,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null}}}
        """
        let executable = try makeCodexExecutable(
            in: temp.url,
            rateJSON: rateJSON,
            accountJSON: #"{"account":{"type":"chatgpt","email":null,"planType":"plus","workspaceName":null},"requiresOpenaiAuth":true}"#,
            capture: capture,
            cwdCapture: cwdCapture,
            metadataCapture: metadataCapture
        )

        let windows = try await QuotaReader.codex(
            executable: executable,
            home: home,
            timeout: 3
        )

        XCTAssertEqual(windows.count, 3)
        XCTAssertTrue(windows.contains { $0.label == "Codex · Primary 5-hour" && $0.remainingPercent == 75 })
        XCTAssertTrue(windows.contains { $0.label == "Codex · Secondary Weekly" && $0.remainingPercent == 40 })
        XCTAssertTrue(windows.contains { $0.label == "Spark (codex_spark) · Primary 5-hour" && $0.remainingPercent == 95 })
        XCTAssertEqual(windows.first { $0.label == "Codex · Primary 5-hour" }?.resetsAt?.timeIntervalSince1970, 1_800_000_000)

        let methods = try String(contentsOf: capture, encoding: .utf8)
        XCTAssertTrue(methods.contains("initialize"))
        XCTAssertTrue(methods.contains("account/read"))
        XCTAssertTrue(methods.contains("\"refreshToken\":false"))
        XCTAssertTrue(methods.contains("account/rateLimits/read"))
        XCTAssertFalse(methods.contains("thread/start"))
        XCTAssertFalse(methods.contains("turn/start"))
        XCTAssertFalse(methods.contains("prompt"))

        let scratchPath = try String(contentsOf: cwdCapture, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratchPath))

        let metadata = try String(contentsOf: metadataCapture, encoding: .utf8)
        XCTAssertTrue(metadata.contains(#"model_provider="openai""#))
        XCTAssertTrue(metadata.contains(#"openai_base_url="https://api.openai.com/v1""#))
        XCTAssertTrue(metadata.contains(#"chatgpt_base_url="https://chatgpt.com/backend-api/""#))
        XCTAssertTrue(metadata.contains("app-server --listen stdio://"))
        XCTAssertTrue(metadata.contains("--disable plugins"))
        XCTAssertTrue(metadata.contains("OPENAI_API_KEY=absent"))
        XCTAssertTrue(metadata.contains("OPENAI_BASE_URL=absent"))
        let canonicalHome = home.resolvingSymlinksInPath().path
        XCTAssertTrue(metadata.contains("CODEX_HOME=\(canonicalHome)"))
        XCTAssertFalse(metadata.contains("\nHOME=\(canonicalHome)"))
    }

    func testPlanFallsBackToAccountSnapshot() async throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)
        let capture = temp.url.appendingPathComponent("plan-methods.txt")
        let rateJSON = #"{"rateLimits":{"limitId":"codex","limitName":"Codex","primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null}}"#
        let executable = try makeCodexExecutable(
            in: temp.url,
            rateJSON: rateJSON,
            accountJSON: #"{"account":{"type":"chatgpt","email":"synthetic@example.invalid","planType":"plus","workspaceName":"Synthetic"},"requiresOpenaiAuth":true}"#,
            capture: capture
        )

        let snapshot = try await QuotaReader.codexSnapshot(
            executable: executable,
            home: home,
            timeout: 3
        )

        XCTAssertEqual(snapshot.plan, .plus)
        XCTAssertEqual(snapshot.plan?.displayName, "ChatGPT Plus")
        XCTAssertEqual(snapshot.windows.count, 1)
        XCTAssertEqual(snapshot.windows.first?.remainingPercent, 90)

        let methods = try String(contentsOf: capture, encoding: .utf8)
        XCTAssertEqual(
            methods.components(separatedBy: "\"method\":\"account/rateLimits/read\"").count - 1,
            1,
            "reading the plan must not add an API call"
        )
    }

    func testCanonicalCodexPoolPlanWinsOverAccountAndOtherBuckets() async throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)
        let rateJSON = """
        {"rateLimits":{"limitId":"codex","limitName":"Codex","planType":"team","primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null},"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":"Codex","planType":"pro","primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null},"codex_spark":{"limitId":"codex_spark","limitName":"Spark","planType":"enterprise","primary":{"usedPercent":5,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null}}}
        """
        let executable = try makeCodexExecutable(
            in: temp.url,
            rateJSON: rateJSON,
            accountJSON: #"{"account":{"type":"chatgpt","planType":"plus"},"requiresOpenaiAuth":true}"#
        )

        let snapshot = try await QuotaReader.codexSnapshot(
            executable: executable,
            home: home,
            timeout: 3
        )

        XCTAssertEqual(
            snapshot.plan,
            .pro,
            "the canonical codex pool is authoritative; codex_spark and the account must not override it"
        )
        XCTAssertEqual(snapshot.plan?.displayName, "ChatGPT Pro 200")
        XCTAssertEqual(snapshot.windows.count, 2)
    }

    func testLegacyRateLimitPoolPlanIsUsedWhenMultiBucketViewIsAbsent() async throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)
        let rateJSON = #"{"rateLimits":{"limitId":"codex","limitName":"Codex","planType":"pro","primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null}}"#
        let executable = try makeCodexExecutable(
            in: temp.url,
            rateJSON: rateJSON,
            accountJSON: #"{"account":{"type":"chatgpt"},"requiresOpenaiAuth":true}"#
        )

        let snapshot = try await QuotaReader.codexSnapshot(
            executable: executable,
            home: home,
            timeout: 3
        )

        XCTAssertEqual(snapshot.plan, .pro)
        XCTAssertEqual(snapshot.plan?.displayName, "ChatGPT Pro 200")
        XCTAssertEqual(snapshot.windows.count, 1)
    }

    func testPlanDegradesSafelyWithoutBreakingQuota() async throws {
        let temp = try TemporaryDirectory()
        let window = #""primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null"#
        let cases: [(name: String, accountJSON: String, rateJSON: String, expected: CodexPlan?)] = [
            (
                "both-missing",
                #"{"account":{"type":"chatgpt"},"requiresOpenaiAuth":true}"#,
                "{\"rateLimits\":{\"limitId\":\"codex\",\"limitName\":\"Codex\",\(window)}}",
                nil
            ),
            (
                "both-null",
                #"{"account":{"type":"chatgpt","planType":null},"requiresOpenaiAuth":true}"#,
                "{\"rateLimits\":{\"limitId\":\"codex\",\"limitName\":\"Codex\",\"planType\":null,\(window)}}",
                nil
            ),
            (
                "both-unknown",
                #"{"account":{"type":"chatgpt","planType":"future_plus"},"requiresOpenaiAuth":true}"#,
                "{\"rateLimits\":{\"limitId\":\"codex\",\"limitName\":\"Codex\",\"planType\":\"future_pro\",\(window)}}",
                nil
            ),
            (
                "both-wrong-type",
                #"{"account":{"type":"chatgpt","planType":42},"requiresOpenaiAuth":true}"#,
                "{\"rateLimits\":{\"limitId\":\"codex\",\"limitName\":\"Codex\",\"planType\":42,\(window)}}",
                nil
            ),
            (
                "rate-null-falls-back-to-account",
                #"{"account":{"type":"chatgpt","planType":"plus"},"requiresOpenaiAuth":true}"#,
                "{\"rateLimits\":{\"limitId\":\"codex\",\"limitName\":\"Codex\",\"planType\":null,\(window)}}",
                .plus
            ),
            (
                "rate-unknown-falls-back-to-account",
                #"{"account":{"type":"chatgpt","planType":"plus"},"requiresOpenaiAuth":true}"#,
                "{\"rateLimits\":{\"limitId\":\"codex\",\"limitName\":\"Codex\",\"planType\":\"future_pro\",\(window)}}",
                .plus
            ),
            (
                "empty-values",
                #"{"account":{"type":"chatgpt","planType":""},"requiresOpenaiAuth":true}"#,
                "{\"rateLimits\":{\"limitId\":\"codex\",\"limitName\":\"Codex\",\"planType\":\"\",\(window)}}",
                nil
            ),
            (
                "other-bucket-is-not-a-hint",
                #"{"account":{"type":"chatgpt","planType":"plus"},"requiresOpenaiAuth":true}"#,
                "{\"rateLimits\":{\"limitId\":\"codex\",\"limitName\":\"Codex\",\(window)},\"rateLimitsByLimitId\":{\"codex\":{\"limitId\":\"codex\",\"limitName\":\"Codex\",\(window)},\"codex_spark\":{\"limitId\":\"codex_spark\",\"limitName\":\"Spark\",\"planType\":\"enterprise\",\(window)}}}",
                .plus
            ),
            (
                "other-bucket-alone-does-not-invent",
                #"{"account":{"type":"chatgpt"},"requiresOpenaiAuth":true}"#,
                "{\"rateLimits\":{\"limitId\":\"codex\",\"limitName\":\"Codex\",\(window)},\"rateLimitsByLimitId\":{\"codex\":{\"limitId\":\"codex\",\"limitName\":\"Codex\",\(window)},\"codex_spark\":{\"limitId\":\"codex_spark\",\"limitName\":\"Spark\",\"planType\":\"enterprise\",\(window)}}}",
                nil
            )
        ]

        for testCase in cases {
            let directory = temp.url.appendingPathComponent(testCase.name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let home = try makeDedicatedHome(directory)
            let executable = try makeCodexExecutable(
                in: directory,
                rateJSON: testCase.rateJSON,
                accountJSON: testCase.accountJSON
            )

            let snapshot = try await QuotaReader.codexSnapshot(
                executable: executable,
                home: home,
                timeout: 3
            )

            XCTAssertFalse(snapshot.windows.isEmpty, testCase.name)
            XCTAssertEqual(snapshot.windows.first?.remainingPercent, 90, testCase.name)
            XCTAssertEqual(snapshot.plan, testCase.expected, testCase.name)
        }
    }

    func testCodexPlanWhitelistDisplayNamesAndCodable() throws {
        let cases: [(wire: String, plan: CodexPlan, display: String)] = [
            ("free", .free, "ChatGPT Free"),
            ("go", .go, "ChatGPT Go"),
            ("plus", .plus, "ChatGPT Plus"),
            ("pro", .pro, "ChatGPT Pro 200"),
            ("prolite", .proLite, "ChatGPT Pro 100"),
            ("promax", .proMax, "ChatGPT Pro 500"),
            ("team", .team, "ChatGPT Team"),
            ("business", .business, "ChatGPT Business"),
            ("self_serve_business_prolite", .businessProLite, "ChatGPT Business Premium"),
            ("self_serve_business_usage_based", .businessUsageBased, "ChatGPT Business (Usage Based)"),
            ("enterprise", .enterprise, "ChatGPT Enterprise"),
            ("enterprise_cbp_automation", .enterpriseAutomation, "ChatGPT Enterprise (Automation)"),
            ("enterprise_cbp_usage_based", .enterpriseUsageBased, "ChatGPT Enterprise (Usage Based)"),
            ("edu", .edu, "ChatGPT Edu"),
            ("edu_plus", .eduPlus, "ChatGPT Edu Plus"),
            ("edu_pro", .eduPro, "ChatGPT Edu Pro"),
            ("sci", .academic, "ChatGPT Academic Researchers"),
            ("sci_plus", .academicPlus, "ChatGPT Academic Researchers Plus"),
            ("education", .edu, "ChatGPT Edu"),
            ("hc", .enterprise, "ChatGPT Enterprise"),
            ("ent26", .enterprise, "ChatGPT Enterprise"),
            ("hc_consumption", .enterprise, "ChatGPT Enterprise"),
            ("law", .enterprise, "ChatGPT Enterprise"),
            ("finserv", .enterprise, "ChatGPT Enterprise"),
            (" PLUS ", .plus, "ChatGPT Plus")
        ]

        for testCase in cases {
            XCTAssertEqual(CodexPlan(wireValue: testCase.wire), testCase.plan, testCase.wire)
            XCTAssertEqual(
                CodexPlan(wireValue: testCase.wire)?.displayName,
                testCase.display,
                testCase.wire
            )
        }
        for raw in ["", "   ", "unknown", "chatgpt_plus", "new_tier"] {
            XCTAssertNil(CodexPlan(wireValue: raw), raw)
        }

        let encoded = try JSONEncoder().encode(CodexPlan.proMax)
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), "\"promax\"")
        XCTAssertEqual(try JSONDecoder().decode(CodexPlan.self, from: encoded), .proMax)
    }

    func testSnapshotInitializerKeepsLegacyCallSitesWorking() {
        let legacy = CodexQuotaSnapshot(windows: [], resetCredits: nil)
        XCTAssertNil(legacy.plan)

        let withPlan = CodexQuotaSnapshot(windows: [], resetCredits: nil, plan: .enterprise)
        XCTAssertEqual(withPlan.plan?.displayName, "ChatGPT Enterprise")
    }

    func testLegacyRateLimitsFieldStillWorks() async throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)
        let rateJSON = #"{"rateLimits":{"limitId":"codex","limitName":"Codex","primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null}}"#
        let executable = try makeCodexExecutable(in: temp.url, rateJSON: rateJSON)

        let windows = try await QuotaReader.codex(executable: executable, home: home, timeout: 3)

        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0].remainingPercent, 90)
    }

    func testResetCreditsAreMappedWithoutUsingWindowResetsAt() async throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)
        let capture = temp.url.appendingPathComponent("methods.txt")
        let rateJSON = """
        {"rateLimits":{"limitId":"codex","limitName":"Codex","primary":{"usedPercent":99,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null},"rateLimitResetCredits":{"availableCount":3,"credits":[{"id":"opaque-a","resetType":"codexRateLimits","status":"available","grantedAt":1790000000,"expiresAt":1900000000},{"id":"opaque-b","resetType":"codexRateLimits","status":"available","grantedAt":1790000000,"expiresAt":null},{"id":"opaque-c","resetType":"codexRateLimits","status":"redeeming","grantedAt":1790000000,"expiresAt":1900000000},{"id":"opaque-d","resetType":"codexRateLimits","status":"redeemed","grantedAt":1790000000,"expiresAt":1900000000},{"id":"opaque-e","resetType":"codexRateLimits","status":"available","grantedAt":1790000000},{"id":"opaque-f","resetType":"otherReset","status":"available","grantedAt":1790000000,"expiresAt":1900000000},{"id":"opaque-g","resetType":"codexRateLimits","status":"available","grantedAt":1790000000,"expiresAt":"tomorrow"},"not-an-object"]}}
        """
        let executable = try makeCodexExecutable(in: temp.url, rateJSON: rateJSON, capture: capture)

        let snapshot = try await QuotaReader.codexSnapshot(executable: executable, home: home, timeout: 3)

        XCTAssertEqual(snapshot.windows.count, 1)
        XCTAssertEqual(snapshot.windows.first?.resetsAt?.timeIntervalSince1970, 1_800_000_000)
        let summary = try XCTUnwrap(snapshot.resetCredits)
        XCTAssertEqual(summary.availableCount, 3)
        let credits = try XCTUnwrap(summary.credits)
        XCTAssertEqual(credits.count, 2, "only displayable available Codex credits")
        XCTAssertEqual(credits[0].expiresAt?.timeIntervalSince1970, 1_900_000_000)
        XCTAssertNil(credits[1].expiresAt, "explicit null expiry means it does not expire")
        XCTAssertNotEqual(
            credits[0].expiresAt?.timeIntervalSince1970,
            snapshot.windows.first?.resetsAt?.timeIntervalSince1970,
            "credit expiry must not be copied from the quota window reset"
        )

        let methods = try String(contentsOf: capture, encoding: .utf8)
        XCTAssertTrue(methods.contains("\"excludeResetCreditDetails\":false"))
        XCTAssertTrue(methods.contains("account/rateLimits/read"))
        XCTAssertFalse(methods.contains("consume"))
        XCTAssertFalse(methods.contains("account/rateLimitResetCredit/consume"))
    }

    func testResetCreditAbsentNullEmptyAndZeroAreDistinct() async throws {
        let temp = try TemporaryDirectory()
        let cases: [(name: String, field: String, count: Int?, credits: [Date?]?)] = [
            ("absent", "", nil, nil),
            ("null-summary", ",\"rateLimitResetCredits\":null", nil, nil),
            ("count-only", ",\"rateLimitResetCredits\":{\"availableCount\":2,\"credits\":null}", 2, nil),
            ("missing-details-key", ",\"rateLimitResetCredits\":{\"availableCount\":2}", 2, nil),
            ("unknown-details-shape", ",\"rateLimitResetCredits\":{\"availableCount\":2,\"credits\":{\"rows\":[]}}", 2, nil),
            ("empty-details", ",\"rateLimitResetCredits\":{\"availableCount\":0,\"credits\":[]}", 0, []),
            (
                "zero-count-drops-contradictory-row",
                ",\"rateLimitResetCredits\":{\"availableCount\":0,\"credits\":[{\"id\":\"opaque\",\"resetType\":\"codexRateLimits\",\"status\":\"available\",\"expiresAt\":1900000000}]}",
                0,
                []
            )
        ]

        for testCase in cases {
            let directory = temp.url.appendingPathComponent(testCase.name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let home = try makeDedicatedHome(directory)
            let rateJSON = #"{"rateLimits":{"limitId":"codex","limitName":"Codex","primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null}\#(testCase.field)}"#
            let executable = try makeCodexExecutable(in: directory, rateJSON: rateJSON)

            let snapshot = try await QuotaReader.codexSnapshot(executable: executable, home: home, timeout: 3)
            XCTAssertEqual(snapshot.windows.count, 1, testCase.name)
            guard let count = testCase.count else {
                XCTAssertNil(snapshot.resetCredits, testCase.name)
                continue
            }
            let summary = try XCTUnwrap(snapshot.resetCredits, testCase.name)
            XCTAssertEqual(summary.availableCount, count, testCase.name)
            guard let expectedCredits = testCase.credits else {
                XCTAssertNil(summary.credits, testCase.name)
                continue
            }
            let credits = try XCTUnwrap(summary.credits, testCase.name)
            XCTAssertEqual(credits.count, expectedCredits.count, testCase.name)
            for (credit, expected) in zip(credits, expectedCredits) {
                XCTAssertEqual(credit.expiresAt, expected, testCase.name)
            }
        }
    }

    func testMalformedResetCreditSummariesDoNotBreakWindows() async throws {
        let temp = try TemporaryDirectory()
        let fields = [
            "missing-count": #"{"credits":[]}"#,
            "string-count": #"{"availableCount":"three","credits":[]}"#,
            "negative-count": #"{"availableCount":-1,"credits":[]}"#,
            "overflowing-count": #"{"availableCount":9223372036854775808,"credits":[]}"#,
            "array-summary": #"[]"#
        ]

        for (name, field) in fields {
            let directory = temp.url.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let home = try makeDedicatedHome(directory)
            let rateJSON = #"{"rateLimits":{"limitId":"codex","limitName":"Codex","primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null},"rateLimitResetCredits":\#(field)}"#
            let executable = try makeCodexExecutable(in: directory, rateJSON: rateJSON)

            let snapshot = try await QuotaReader.codexSnapshot(executable: executable, home: home, timeout: 3)
            XCTAssertEqual(snapshot.windows.count, 1, name)
            XCTAssertEqual(snapshot.windows.first?.remainingPercent, 90, name)
            XCTAssertNil(snapshot.resetCredits, name)
        }
    }

    func testAPIKeyAccountIsUnsupported() async throws {
        try await expectAccountFailure(
            accountJSON: #"{"account":{"type":"apiKey"},"requiresOpenaiAuth":true}"#,
            expected: .unsupported
        )
    }

    func testMissingChatGPTAuthIsUnauthorized() async throws {
        try await expectAccountFailure(
            accountJSON: #"{"account":null,"requiresOpenaiAuth":true}"#,
            expected: .unauthorized
        )
    }

    func testNoOpenAIAuthRequirementIsUnsupported() async throws {
        try await expectAccountFailure(
            accountJSON: #"{"account":null,"requiresOpenaiAuth":false}"#,
            expected: .unsupported
        )
    }

    func testAuthModeNameIsNotAcceptedAsAccountType() async throws {
        try await expectAccountFailure(
            accountJSON: #"{"account":{"type":"chatgptAuthTokens"},"requiresOpenaiAuth":true}"#,
            expected: .invalidResponse
        )
    }

    func testChatGPTAccountWithoutOptionalMetadataIsAccepted() async throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)
        let rateJSON = #"{"rateLimits":{"limitId":"codex","limitName":"Codex","primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null}}"#
        let executable = try makeCodexExecutable(
            in: temp.url,
            rateJSON: rateJSON,
            accountJSON: #"{"account":{"type":"chatgpt"},"requiresOpenaiAuth":true}"#
        )

        let windows = try await QuotaReader.codex(executable: executable, home: home, timeout: 3)

        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0].remainingPercent, 90)
    }

    func testMalformedChatGPTAccountFailsClosed() async throws {
        try await expectAccountFailure(
            accountJSON: #"{"account":{"email":null},"requiresOpenaiAuth":true}"#,
            expected: .invalidResponse
        )
    }

    func testMalformedPercentFailsClosed() async throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)
        let rateJSON = #"{"rateLimits":{"limitId":"codex","primary":{"usedPercent":101,"windowDurationMins":300,"resetsAt":null},"secondary":null}}"#
        let executable = try makeCodexExecutable(in: temp.url, rateJSON: rateJSON)

        await assertQuotaFailure(.invalidResponse) {
            _ = try await QuotaReader.codex(executable: executable, home: home, timeout: 3)
        }
    }

    func testExecutableConfigSurfacesAreRejected() async throws {
        let temp = try TemporaryDirectory()
        let home = temp.url.appendingPathComponent("codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)

        // Empty `skills` and `.tmp` directories are accepted official runtime
        // state; injected variants are covered by
        // testInjectedThirdPartySkillsAndRuntimeStateAreRejected.
        for entry in ["config.toml", "requirements.toml", "hooks.json", "plugins", "marketplaces", "hooks", "rules", "AGENTS.md"] {
            let url = home.appendingPathComponent(entry)
            if entry == "config.toml" || entry == "requirements.toml" || entry == "hooks.json" || entry == "AGENTS.md" {
                try Data().write(to: url)
            } else {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
            await assertQuotaFailure(.unsupported) {
                _ = try QuotaSupport.validateDedicatedCodexHome(home)
            }
            let mode = try FileManager.default.attributesOfItem(atPath: home.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(mode?.intValue, 0o700)
            try FileManager.default.removeItem(at: url)
        }
    }

    func testOfficialRuntimeStateSurvivesConsecutiveRefreshes() async throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)
        let rateJSON = #"{"rateLimits":{"limitId":"codex","limitName":"Codex","primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null}}"#
        let stateScript = #"""
        mkdir -p "$CODEX_HOME/.tmp/.staging" "$CODEX_HOME/skills/.system/review-agent/agents"
        : > "$CODEX_HOME/.tmp/plugins.sync.lock"
        : > "$CODEX_HOME/.tmp/.staging.lock"
        printf '%s' '6fac8acc0c6abb7b' > "$CODEX_HOME/skills/.system/.codex-system-skills.marker"
        printf '%s' '# Review' > "$CODEX_HOME/skills/.system/review-agent/SKILL.md"
        printf '%s' 'interface: {}' > "$CODEX_HOME/skills/.system/review-agent/agents/openai.yaml"
        """#
        let executable = try makeCodexExecutable(
            in: temp.url,
            rateJSON: rateJSON,
            stateScript: stateScript
        )

        for attempt in 1...2 {
            let windows = try await QuotaReader.codex(executable: executable, home: home, timeout: 3)
            XCTAssertEqual(windows.count, 1, "attempt \(attempt)")
            XCTAssertEqual(windows[0].remainingPercent, 90, "attempt \(attempt)")
        }

        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: home.appendingPathComponent(".tmp/plugins.sync.lock").path
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: home.appendingPathComponent("skills/.system/review-agent/SKILL.md").path
            )
        )
    }

    func testOfficialSystemSkillsDirectoryIsAccepted() throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)

        let scratch = home.appendingPathComponent(".tmp", isDirectory: true)
        let staging = scratch.appendingPathComponent(".staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data().write(to: scratch.appendingPathComponent("plugins.sync.lock"))
        try Data().write(to: scratch.appendingPathComponent(".staging.lock"))

        let system = home.appendingPathComponent("skills/.system", isDirectory: true)
        let skill = system.appendingPathComponent("review-agent", isDirectory: true)
        try FileManager.default.createDirectory(
            at: skill.appendingPathComponent("agents", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("6fac8acc0c6abb7b".utf8).write(
            to: system.appendingPathComponent(".codex-system-skills.marker")
        )
        try Data("# Review".utf8).write(to: skill.appendingPathComponent("SKILL.md"))
        try Data("interface: {}".utf8).write(
            to: skill.appendingPathComponent("agents/openai.yaml")
        )

        let canonical = try QuotaSupport.validateDedicatedCodexHome(home)
        XCTAssertEqual(canonical, home.resolvingSymlinksInPath().standardizedFileURL)
    }

    func testEmptyOfficialRuntimeDirectoriesAreAccepted() throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".tmp", isDirectory: true),
            withIntermediateDirectories: false
        )
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("skills", isDirectory: true),
            withIntermediateDirectories: false
        )

        _ = try QuotaSupport.validateDedicatedCodexHome(home)
    }

    func testInjectedThirdPartySkillsAndRuntimeStateAreRejected() async throws {
        let temp = try TemporaryDirectory()

        let thirdPartyHome = try makeDedicatedHome(temp.url, name: "third-party")
        let thirdPartySkill = thirdPartyHome.appendingPathComponent("skills/third-party", isDirectory: true)
        try FileManager.default.createDirectory(at: thirdPartySkill, withIntermediateDirectories: true)
        try Data("# third party".utf8).write(to: thirdPartySkill.appendingPathComponent("SKILL.md"))
        await assertQuotaFailure(.unsupported) {
            _ = try QuotaSupport.validateDedicatedCodexHome(thirdPartyHome)
        }

        let unmarkedHome = try makeDedicatedHome(temp.url, name: "unmarked-system")
        try FileManager.default.createDirectory(
            at: unmarkedHome.appendingPathComponent("skills/.system/review-agent", isDirectory: true),
            withIntermediateDirectories: true
        )
        await assertQuotaFailure(.unsupported) {
            _ = try QuotaSupport.validateDedicatedCodexHome(unmarkedHome)
        }

        let stagedHome = try makeDedicatedHome(temp.url, name: "staged-plugin")
        let staging = stagedHome.appendingPathComponent(".tmp/.staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("pending".utf8).write(to: staging.appendingPathComponent("plugin.json"))
        await assertQuotaFailure(.unsupported) {
            _ = try QuotaSupport.validateDedicatedCodexHome(stagedHome)
        }

        let unknownHome = try makeDedicatedHome(temp.url, name: "unknown-scratch")
        let unknown = unknownHome.appendingPathComponent(".tmp/config.toml", isDirectory: false)
        try FileManager.default.createDirectory(
            at: unknown.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data().write(to: unknown)
        await assertQuotaFailure(.unsupported) {
            _ = try QuotaSupport.validateDedicatedCodexHome(unknownHome)
        }

        let symlinkHome = try makeDedicatedHome(temp.url, name: "symlinked-skills")
        let outside = temp.url.appendingPathComponent("outside-skills", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: symlinkHome.appendingPathComponent("skills"),
            withDestinationURL: outside
        )
        await assertQuotaFailure(.unsupported) {
            _ = try QuotaSupport.validateDedicatedCodexHome(symlinkHome)
        }

        let nestedSymlinkHome = try makeDedicatedHome(temp.url, name: "nested-symlink")
        let system = nestedSymlinkHome.appendingPathComponent("skills/.system", isDirectory: true)
        let skill = system.appendingPathComponent("review-agent", isDirectory: true)
        try FileManager.default.createDirectory(
            at: skill.appendingPathComponent("agents", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("6fac8acc0c6abb7b".utf8).write(
            to: system.appendingPathComponent(".codex-system-skills.marker")
        )
        try Data("# Review".utf8).write(to: skill.appendingPathComponent("SKILL.md"))
        try FileManager.default.createSymbolicLink(
            at: skill.appendingPathComponent("agents/link"),
            withDestinationURL: outside
        )
        await assertQuotaFailure(.unsupported) {
            _ = try QuotaSupport.validateDedicatedCodexHome(nestedSymlinkHome)
        }
    }

    func testMissingDedicatedHomeIsNotCreated() async throws {
        let temp = try TemporaryDirectory()
        let home = temp.url.appendingPathComponent("absent-codex-home", isDirectory: true)

        await assertQuotaFailure(.unavailable) {
            _ = try QuotaSupport.validateDedicatedCodexHome(home)
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: home.path),
            "validation must not create the selected directory"
        )
    }

    func testPermissiveDedicatedHomeIsRejectedWithoutChangingMode() async throws {
        let temp = try TemporaryDirectory()
        let home = temp.url.appendingPathComponent("codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.path)

        await assertQuotaFailure(.unsupported) {
            _ = try QuotaSupport.validateDedicatedCodexHome(home)
        }
        let mode = try FileManager.default.attributesOfItem(atPath: home.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o755, "validation must not chmod the selected directory")
    }

    func testDefaultCodexHomeIsRejected() async throws {
        let defaultHome = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
        await assertQuotaFailure(.unsupported) {
            _ = try QuotaSupport.validateDedicatedCodexHome(defaultHome)
        }
    }

    func testRealUserHomeIsRejectedAsNotDedicated() async throws {
        await assertQuotaFailure(.unsupported) {
            _ = try QuotaSupport.validateDedicatedCodexHome(
                FileManager.default.homeDirectoryForCurrentUser
            )
        }
    }

    func testSymlinkAliasOfProtectedHomeIsRejected() async throws {
        let temp = try TemporaryDirectory()
        let protected = temp.url.appendingPathComponent("protected-home", isDirectory: true)
        let alias = temp.url.appendingPathComponent("alias-home", isDirectory: true)
        try FileManager.default.createDirectory(at: protected, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: protected)

        await assertQuotaFailure(.unsupported) {
            _ = try QuotaSupport.validateDedicatedCodexHome(
                alias,
                additionalProtectedURLs: [protected]
            )
        }
    }

    func testDedicatedRuntimeDirectoryIsAccepted() async throws {
        let temp = try TemporaryDirectory()
        let home = temp.url.appendingPathComponent("codex-home", isDirectory: true)
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("tmp/arg0-macos"),
            withIntermediateDirectories: true
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        try Data().write(to: home.appendingPathComponent("auth.json"))

        let canonical = try QuotaSupport.validateDedicatedCodexHome(home)
        XCTAssertTrue(FileManager.default.fileExists(atPath: canonical.path))
    }

    func testSubprocessTimeoutTerminatesAndCleansScratch() async throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)
        let cwdCapture = temp.url.appendingPathComponent("timeout-cwd.txt")
        let reclaimed = temp.url.appendingPathComponent("timeout-reclaimed.txt")
        let executable = try makeExecutable(
            in: temp.url,
            script: """
            #!/bin/sh
            pwd -P > \(shellQuoted(cwdCapture.path))
            reclaimed_path=\(shellQuoted(reclaimed.path))
            trap 'printf reclaimed > "$reclaimed_path"; exit 0' TERM
            while :; do :; done
            """
        )
        let started = Date()
        await assertQuotaFailure(.unavailable) {
            _ = try await QuotaReader.codex(executable: executable, home: home, timeout: 0.5)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: reclaimed.path))

        let scratchPath = try String(contentsOf: cwdCapture, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratchPath))
    }

    func testCallerCancellationStaysCancellationErrorAndCleansScratch() async throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)
        let cwdCapture = temp.url.appendingPathComponent("cancel-cwd.txt")
        let executable = try makeExecutable(
            in: temp.url,
            script: """
            #!/bin/sh
            pwd -P > \(shellQuoted(cwdCapture.path))
            IFS= read -r _
            exec /bin/sleep 30
            """
        )

        let task = Task {
            try await QuotaReader.codex(executable: executable, home: home, timeout: 30)
        }
        for _ in 0..<40 where !FileManager.default.fileExists(atPath: cwdCapture.path) {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cwdCapture.path))
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected caller cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Cancellation mapped to \(error)")
        }

        let scratchPath = try String(contentsOf: cwdCapture, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratchPath))
    }

    private func makeDedicatedHome(_ directory: URL, name: String = "codex-home") throws -> URL {
        let home = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        return home
    }

    private func expectAccountFailure(
        accountJSON: String,
        expected: QuotaFailure
    ) async throws {
        let temp = try TemporaryDirectory()
        let home = try makeDedicatedHome(temp.url)
        let executable = try makeCodexExecutable(
            in: temp.url,
            rateJSON: #"{"rateLimits":null}"#,
            accountJSON: accountJSON
        )

        await assertQuotaFailure(expected) {
            _ = try await QuotaReader.codex(executable: executable, home: home, timeout: 3)
        }
    }

    private func makeCodexExecutable(
        in directory: URL,
        rateJSON: String,
        accountJSON: String = #"{"account":{"type":"chatgpt","email":null,"planType":"plus","workspaceName":null},"requiresOpenaiAuth":true}"#,
        capture: URL? = nil,
        cwdCapture: URL? = nil,
        metadataCapture: URL? = nil,
        stateScript: String = ""
    ) throws -> URL {
        let captureLine = capture.map {
            "printf '%s\\n' \"$line\" >> \(shellQuoted($0.path))"
        } ?? ""
        let cwdLine = cwdCapture.map {
            "pwd -P > \(shellQuoted($0.path))"
        } ?? ""
        let metadataLine = metadataCapture.map {
            """
            {
              printf 'args=%s\\n' "$*"
              printf 'CODEX_HOME=%s\\n' "$CODEX_HOME"
              printf 'HOME=%s\\n' "$HOME"
              if [ -n "${OPENAI_API_KEY+x}" ]; then
                printf 'OPENAI_API_KEY=present\\n'
              else
                printf 'OPENAI_API_KEY=absent\\n'
              fi
              if [ -n "${OPENAI_BASE_URL+x}" ]; then
                printf 'OPENAI_BASE_URL=present\\n'
              else
                printf 'OPENAI_BASE_URL=absent\\n'
              fi
            } > \(shellQuoted($0.path))
            """
        } ?? ""
        let accountMessage = #"{"id":2,"result":\#(accountJSON)}"#
        let rateLimitMessage = #"{"id":3,"result":\#(rateJSON)}"#
        let script = """
        #!/bin/sh
        \(stateScript)
        \(cwdLine)
        \(metadataLine)
        while IFS= read -r line; do
          \(captureLine)
          case "$line" in
            *'"method":"initialize"'*)
              printf '%s\\n' '{"id":1,"result":{"userAgent":"fake","codexHome":"/private/tmp/fake","platformFamily":"unix","platformOs":"macos"}}'
              ;;
            *'"method":"account/read"'*)
              printf '%s\\n' \(shellQuoted(accountMessage))
              ;;
            *'"method":"account/rateLimits/read"'*)
              printf '%s\\n' \(shellQuoted(rateLimitMessage))
              ;;
          esac
        done
        """
        return try makeExecutable(in: directory, script: script)
    }
}
