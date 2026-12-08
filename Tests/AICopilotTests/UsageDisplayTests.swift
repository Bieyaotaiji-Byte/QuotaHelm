import XCTest
import UsageCore
@testable import AICopilot

/// Pure arithmetic and formatting checks for the usage overview. No store,
/// window, network, or real user path is touched.
final class UsageDisplayTests: XCTestCase {
    func testCompactCountPromotesInsteadOfPrinting1000() {
        XCTAssertEqual(Display.compactCount(nil), "—")
        XCTAssertEqual(Display.compactCount(0), "0")
        XCTAssertEqual(Display.compactCount(999), "999")
        XCTAssertEqual(Display.compactCount(1_000), "1.0K")
        XCTAssertEqual(Display.compactCount(1_500), "1.5K")
        XCTAssertEqual(Display.compactCount(999_949), "999.9K")
        XCTAssertEqual(Display.compactCount(999_950), "1.00M")
        XCTAssertEqual(Display.compactCount(999_999), "1.00M")
        XCTAssertEqual(Display.compactCount(1_000_000), "1.00M")
        XCTAssertEqual(Display.compactCount(999_994_999), "999.99M")
        XCTAssertEqual(Display.compactCount(999_995_000), "1.00B")
        XCTAssertEqual(Display.compactCount(999_999_999), "1.00B")
        XCTAssertEqual(Display.compactCount(999_999_999_999_999), "1.00P")
        XCTAssertEqual(Display.compactCount(999_999_999_999_999_999), "1.00E")
        XCTAssertEqual(Display.compactCount(1_234_567_890), "1.23B")
        XCTAssertEqual(Display.compactCount(1_234_567_890_123), "1.23T")
        XCTAssertEqual(Display.compactCount(1_234_567_890_123_456), "1.23P")
        XCTAssertEqual(Display.compactCount(1_234_567_890_123_456_789), "1.23E")
        XCTAssertEqual(Display.compactCount(Int64.max), "9.22E")
        XCTAssertEqual(Display.compactCount(-1_234), "-1.2K")
        XCTAssertEqual(Display.compactCount(Int64.min), "-9.22E")

        for value in [999_950, 999_999, 999_995_000, 999_999_999, Int64.max] {
            XCTAssertFalse(
                Display.compactCount(value).contains("1000"),
                "\(value) rendered a rollover: \(Display.compactCount(value))"
            )
        }
    }

    func testExactCountStaysGroupedForTooltips() {
        XCTAssertEqual(Display.count(999_950), "999,950")
        XCTAssertEqual(Display.count(Int64.max), "9,223,372,036,854,775,807")
        XCTAssertEqual(Display.count(nil), "—")
    }

    func testOverviewExcludesCCSwitchAndReportsPartialFields() {
        let summaries = [
            UsageSummary(
                source: .codex,
                provider: "openai",
                model: "gpt-a",
                requests: 10,
                inputTokens: 100,
                outputTokens: 10,
                cachedInputTokens: 50,
                reasoningTokens: 5
            ),
            UsageSummary(
                source: .openCode,
                provider: "opencode-go",
                model: "oc-a",
                requests: 5,
                inputTokens: 50,
                outputTokens: 5,
                cachedInputTokens: nil,
                reasoningTokens: 2
            ),
            UsageSummary(
                source: .antigravity,
                provider: "google",
                model: "agy-a",
                requests: 2,
                inputTokens: 20,
                outputTokens: 2,
                cachedInputTokens: 10,
                reasoningTokens: nil
            ),
            UsageSummary(
                source: .ccSwitch,
                provider: "legacy",
                model: "legacy-a",
                requests: 999,
                inputTokens: 9_999,
                outputTokens: 9_999,
                cachedInputTokens: 9_999,
                reasoningTokens: 9_999
            )
        ]

        let aggregate = UsageOverviewAggregate.make(from: summaries)
        XCTAssertEqual(aggregate.requests, 17)
        XCTAssertEqual(aggregate.input, 170)
        XCTAssertEqual(aggregate.output, 17)
        XCTAssertNil(aggregate.cached, "one model lacks cache data, so no partial total")
        XCTAssertNil(aggregate.reasoning, "one model lacks reasoning data")
        XCTAssertEqual(aggregate.modelCount, 3)
        XCTAssertEqual(aggregate.sourcesWithData, [.codex, .openCode, .antigravity])
        XCTAssertFalse(aggregate.didClamp)

        let complete = UsageOverviewAggregate.make(from: [
            UsageSummary(
                source: .codex,
                provider: "openai",
                model: "gpt-a",
                requests: 1,
                inputTokens: 10,
                outputTokens: 2,
                cachedInputTokens: 3,
                reasoningTokens: 4
            ),
            UsageSummary(
                source: .antigravity,
                provider: "google",
                model: "agy-a",
                requests: 2,
                inputTokens: 20,
                outputTokens: 4,
                cachedInputTokens: 5,
                reasoningTokens: 6
            )
        ])
        XCTAssertEqual(complete.cached, 8)
        XCTAssertEqual(complete.reasoning, 10)
    }

    func testOverviewSaturatesKnownInt64Overflow() {
        let maximum = UsageSummary(
            source: .codex,
            provider: "openai",
            model: "max",
            requests: .max,
            inputTokens: .max,
            outputTokens: .max,
            cachedInputTokens: .max,
            reasoningTokens: .max
        )
        let one = UsageSummary(
            source: .openCode,
            provider: "opencode-go",
            model: "one",
            requests: 1,
            inputTokens: 1,
            outputTokens: 1,
            cachedInputTokens: 1,
            reasoningTokens: 1
        )

        let aggregate = UsageOverviewAggregate.make(from: [maximum, one])
        XCTAssertEqual(aggregate.requests, .max)
        XCTAssertEqual(aggregate.input, .max)
        XCTAssertEqual(aggregate.output, .max)
        XCTAssertEqual(aggregate.cached, .max)
        XCTAssertEqual(aggregate.reasoning, .max)
        XCTAssertTrue(aggregate.didClamp)
    }
}
