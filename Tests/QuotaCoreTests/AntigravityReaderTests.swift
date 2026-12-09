import Darwin
import Foundation
import XCTest
@testable import QuotaCore

final class AntigravityReaderTests: XCTestCase {
    func testUsageSchemaAndRemainingAmountText() async throws {
        let temp = try TemporaryDirectory()
        let usageJSON = """
        {"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.95,"reset_time":"2026-12-08T05:01:45Z"},{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.8,"reset_time":"2026-12-14T11:09:13Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-5h","window":"5h","remaining_amount":42,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
        """
        let executable = try makeAntigravityExecutable(
            in: temp.url,
            version: "1.5.25",
            usageJSON: usageJSON
        )

        let windows = try await QuotaReader.antigravity(executable: executable, timeout: 3)

        XCTAssertEqual(windows.count, 3)
        XCTAssertEqual(windows[0].label, "Gemini Models · 5h")
        XCTAssertEqual(windows[0].remainingPercent, 95)
        XCTAssertEqual(windows[1].label, "Gemini Models · weekly")
        XCTAssertEqual(windows[1].remainingPercent, 80)
        XCTAssertEqual(windows[2].remainingPercent, nil)
        XCTAssertEqual(windows[2].remainingText, "42")
        XCTAssertNil(windows[2].resetsAt)
        XCTAssertNil(windows[2].resetText)
    }

    func testDirectDataEnvelopeIsAccepted() async throws {
        let temp = try TemporaryDirectory()
        let usageJSON = #"{"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5,"reset_time":"2026-12-08T05:01:45Z"}]}]}}"#
        let executable = try makeAntigravityExecutable(
            in: temp.url,
            version: "1.5.25",
            usageJSON: usageJSON
        )

        let windows = try await QuotaReader.antigravity(executable: executable, timeout: 3)
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0].remainingPercent, 50)
    }

    func testVersionBefore1522IsUnsupported() async throws {
        let temp = try TemporaryDirectory()
        let executable = try makeAntigravityExecutable(
            in: temp.url,
            version: "1.5.21",
            usageJSON: #"{"command":{"data":{"groups":[]}}}"#
        )

        await assertQuotaFailure(.unsupported) {
            _ = try await QuotaReader.antigravity(executable: executable, timeout: 3)
        }
    }

    func testInvalidFractionFailsClosed() async throws {
        let temp = try TemporaryDirectory()
        let usageJSON = #"{"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":1.1,"reset_time":"2026-12-08T05:01:45Z"}]}]}}}"#
        let executable = try makeAntigravityExecutable(
            in: temp.url,
            version: "1.5.25",
            usageJSON: usageJSON
        )

        await assertQuotaFailure(.invalidResponse) {
            _ = try await QuotaReader.antigravity(executable: executable, timeout: 3)
        }
    }

    func testExpiredResetTimeIsPreserved() async throws {
        let temp = try TemporaryDirectory()
        let usageJSON = #"{"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5,"reset_time":"2000-01-01T00:00:00Z"}]}]}}}"#
        let executable = try makeAntigravityExecutable(
            in: temp.url,
            version: "1.5.25",
            usageJSON: usageJSON
        )

        let windows = try await QuotaReader.antigravity(executable: executable, timeout: 3)

        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0].resetsAt, QuotaSupport.parseISODate("2000-01-01T00:00:00Z"))
    }

    func testDisabledBucketsDoNotHideActiveBucketsOrRequireValues() async throws {
        let temp = try TemporaryDirectory()
        let usageJSON = #"{"command":{"data":{"groups":[{"display_name":"Gemini Models","buckets":[{"bucket_id":"gemini-5h","display_name":"Session","refresh_window_label":"5-hour","remaining_fraction":0.75,"reset_time":"2026-12-08T05:01:45Z"},{"bucket_id":"off","refresh_window_label":"Unused","disabled":true},{"bucket_id":"skip","refresh_window_label":"Skipped","skip":true},{"bucket_id":"display","refresh_window_label":"Hidden","display":false}]}]}}}"#
        let executable = try makeAntigravityExecutable(
            in: temp.url,
            version: "1.5.25",
            usageJSON: usageJSON
        )

        let windows = try await QuotaReader.antigravity(executable: executable, timeout: 3)

        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0].label, "Gemini Models · Session")
        XCTAssertEqual(windows[0].remainingPercent, 75)
    }

    func testAllDisabledBucketsReturnEmptyInsteadOfInvalid() async throws {
        let temp = try TemporaryDirectory()
        let usageJSON = #"{"command":{"data":{"groups":[{"display_name":"Gemini Models","buckets":[{"bucket_id":"off","disabled":true},{"bucket_id":"off2","skip":true}]}]}}}"#
        let executable = try makeAntigravityExecutable(
            in: temp.url,
            version: "1.5.25",
            usageJSON: usageJSON
        )

        let windows = try await QuotaReader.antigravity(executable: executable, timeout: 3)
        XCTAssertTrue(windows.isEmpty)
    }

    func testUsageTimeoutIsUnavailableAndReclaimsProcess() async throws {
        let temp = try TemporaryDirectory()
        let pidFile = temp.url.appendingPathComponent("usage.pid")
        let executable = try makeExecutable(
            in: temp.url,
            script: """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
              printf '%s\\n' '1.5.25'
              exit 0
            fi
            printf '%s\\n' "$$" > \(shellQuoted(pidFile.path))
            trap 'exit 0' TERM
            while :; do :; done
            """
        )

        let started = Date()
        await assertQuotaFailure(.unavailable) {
            _ = try await QuotaReader.antigravity(executable: executable, timeout: 0.8)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
        let pid = try XCTUnwrap(pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertGreaterThan(pid, 1)
        guard pid > 1 else { return }
        let alive = Darwin.kill(pid, 0)
        let error = errno
        XCTAssertEqual(alive, -1)
        XCTAssertEqual(error, ESRCH)
    }

    func testEmptyGroupsFailClosed() async throws {
        let temp = try TemporaryDirectory()
        let executable = try makeAntigravityExecutable(
            in: temp.url,
            version: "1.5.25",
            usageJSON: #"{"command":{"data":{"groups":[]}}}"#
        )

        await assertQuotaFailure(.invalidResponse) {
            _ = try await QuotaReader.antigravity(executable: executable, timeout: 3)
        }
    }

    func testAuthenticationFailureDoesNotExposeBody() async throws {
        let temp = try TemporaryDirectory()
        let executable = try makeExecutable(
            in: temp.url,
            script: """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
              printf '%s\\n' '1.5.25'
              exit 0
            fi
            printf '%s\\n' 'Please login' >&2
            exit 1
            """
        )

        await assertQuotaFailure(.unauthorized) {
            _ = try await QuotaReader.antigravity(executable: executable, timeout: 3)
        }
    }

    // MARK: - Snapshot entry point (multi-account binding)

    func testSnapshotMatchesLivePathForStandardJSON() async throws {
        let temp = try TemporaryDirectory()
        let usageJSON = """
        {"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.95,"reset_time":"2026-12-08T05:01:45Z"},{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.8,"reset_time":"2026-12-14T11:09:13Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-5h","window":"5h","remaining_amount":42,"reset_time":"1970-01-01T00:00:00Z"},{"id":"off","window":"5h","disabled":true}]}]}}}
        """
        let executable = try makeAntigravityExecutable(
            in: temp.url,
            version: "1.5.25",
            usageJSON: usageJSON
        )

        let live = try await QuotaReader.antigravity(executable: executable, timeout: 3)
        let snapshot = try QuotaReader.antigravitySnapshot(data: Data(usageJSON.utf8))

        assertSameWindows(live, snapshot)
        XCTAssertEqual(snapshot.count, 3)
        XCTAssertEqual(snapshot[0].label, "Gemini Models · 5h")
        XCTAssertEqual(snapshot[0].remainingPercent, 95)
        XCTAssertEqual(snapshot[0].resetText, "2026-12-08T05:01:45Z")
        XCTAssertEqual(snapshot[2].remainingText, "42")
        XCTAssertNil(snapshot[2].resetsAt)
    }

    func testSnapshotMatchesLivePathForDirectDataEnvelope() async throws {
        let temp = try TemporaryDirectory()
        let usageJSON = #"{"data":{"groups":[{"display_name":"Gemini Models","buckets":[{"bucket_id":"gemini-5h","display_name":"Session","refresh_window_label":"5-hour","remaining_fraction":0.75,"reset_time":"2026-12-08T05:01:45Z"}]}]}}"#
        let executable = try makeAntigravityExecutable(
            in: temp.url,
            version: "1.5.25",
            usageJSON: usageJSON
        )

        let live = try await QuotaReader.antigravity(executable: executable, timeout: 3)
        let snapshot = try QuotaReader.antigravitySnapshot(data: Data(usageJSON.utf8))

        assertSameWindows(live, snapshot)
        XCTAssertEqual(snapshot.map(\.label), ["Gemini Models · Session"])
        XCTAssertEqual(snapshot.map(\.remainingPercent), [75])
    }

    func testSnapshotIsDeterministic() throws {
        let data = Data(#"{"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5,"reset_time":"2026-12-08T05:01:45Z"}]}]}}}"#.utf8)

        let first = try QuotaReader.antigravitySnapshot(data: data)
        let second = try QuotaReader.antigravitySnapshot(data: data)

        assertSameWindows(first, second)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0].remainingPercent, 50)
        XCTAssertEqual(first[0].resetsAt, QuotaSupport.parseISODate("2026-12-08T05:01:45Z"))
    }

    func testSnapshotSkipsDisabledBuckets() throws {
        let data = Data(#"{"command":{"data":{"groups":[{"display_name":"Gemini Models","buckets":[{"bucket_id":"gemini-5h","display_name":"Session","refresh_window_label":"5-hour","remaining_fraction":0.75,"reset_time":"2026-12-08T05:01:45Z"},{"bucket_id":"off","refresh_window_label":"Unused","disabled":true},{"bucket_id":"skip","refresh_window_label":"Skipped","skip":true},{"bucket_id":"display","refresh_window_label":"Hidden","display":false}]}]}}}"#.utf8)

        let windows = try QuotaReader.antigravitySnapshot(data: data)

        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0].label, "Gemini Models · Session")
        XCTAssertEqual(windows[0].remainingPercent, 75)
    }

    func testSnapshotWithOnlyDisabledBucketsReturnsEmpty() throws {
        let data = Data(#"{"command":{"data":{"groups":[{"display_name":"Gemini Models","buckets":[{"bucket_id":"off","disabled":true},{"bucket_id":"off2","skip":true},{"bucket_id":"off3","display":false}]}]}}}"#.utf8)

        XCTAssertTrue(try QuotaReader.antigravitySnapshot(data: data).isEmpty)
    }

    func testSnapshotRejectsPayloadsWithoutSupportedStructure() {
        let payloads: [(String, Data)] = [
            ("empty", Data()),
            ("whitespace", Data("   \n".utf8)),
            ("empty object", Data("{}".utf8)),
            ("top-level array", Data("[]".utf8)),
            ("unknown keys", Data(#"{"foo":"bar"}"#.utf8)),
            ("not json", Data("usage: nothing".utf8)),
            ("truncated json", Data(#"{"command":{"data":{"groups":[{"name":"G","buckets":[{"id":"b","remaining_fraction":0.5}]}]}}"#.utf8)),
            ("invalid utf8", Data([0x7B, 0xFF, 0xFE, 0x7D])),
            ("command without data", Data(#"{"command":{}}"#.utf8)),
            ("empty groups", Data(#"{"command":{"data":{"groups":[]}}}"#.utf8)),
            ("groups without buckets", Data(#"{"command":{"data":{"groups":[{"name":"G","buckets":[]}]}}}"#.utf8)),
            ("non-success status", Data(#"{"status":"FAILED","command":{"data":{"groups":[{"name":"G","buckets":[{"id":"b","remaining_fraction":0.5}]}]}}}"#.utf8)),
            ("wrong status type", Data(#"{"status":7,"command":{"data":{"groups":[]}}}"#.utf8)),
            ("groups wrong type", Data(#"{"command":{"data":{"groups":{}}}}"#.utf8)),
            ("null groups", Data(#"{"command":{"data":{"groups":null}}}"#.utf8))
        ]

        for (name, data) in payloads {
            XCTAssertThrowsError(try QuotaReader.antigravitySnapshot(data: data), name) { error in
                guard let failure = error as? QuotaFailure, case .invalidResponse = failure else {
                    return XCTFail("\(name): expected invalidResponse, got \(error)")
                }
            }
        }
    }

    func testSnapshotRejectsInvalidValues() {
        let payloads: [(String, Data)] = [
            ("fraction above one", snapshotPayloadJSON(#"{"id":"b","remaining_fraction":1.1,"reset_time":"2026-12-08T05:01:45Z"}"#)),
            ("negative fraction", snapshotPayloadJSON(#"{"id":"b","remaining_fraction":-0.1}"#)),
            ("negative amount", snapshotPayloadJSON(#"{"id":"b","remaining_amount":-3}"#)),
            ("fraction wrong type", snapshotPayloadJSON(#"{"id":"b","remaining_fraction":"0.5"}"#)),
            ("amount wrong type", snapshotPayloadJSON(#"{"id":"b","remaining_amount":"many"}"#)),
            ("unparsable reset", snapshotPayloadJSON(#"{"id":"b","remaining_fraction":0.5,"reset_time":"tomorrow"}"#)),
            ("blank reset", snapshotPayloadJSON(#"{"id":"b","remaining_fraction":0.5,"reset_time":"  "}"#)),
            ("reset wrong type", snapshotPayloadJSON(#"{"id":"b","remaining_fraction":0.5,"reset_time":123}"#)),
            ("no remaining value", snapshotPayloadJSON(#"{"id":"b","reset_time":"2026-12-08T05:01:45Z"}"#)),
            ("no label source", snapshotPayloadJSON(#"{"remaining_fraction":0.5}"#)),
            ("disabled flag wrong type", snapshotPayloadJSON(#"{"id":"b","remaining_fraction":0.5,"disabled":"yes"}"#)),
            (
                "label too long",
                snapshotPayloadJSON("{\"display_name\":\"\(String(repeating: "x", count: 300))\",\"remaining_fraction\":0.5}")
            )
        ]

        for (name, data) in payloads {
            XCTAssertThrowsError(try QuotaReader.antigravitySnapshot(data: data), name) { error in
                guard let failure = error as? QuotaFailure, case .invalidResponse = failure else {
                    return XCTFail("\(name): expected invalidResponse, got \(error)")
                }
            }
        }
    }

    func testSnapshotEnforcesStructuralLimits() {
        let activeBucket = #"{"id":"b","remaining_fraction":0.5}"#
        let overGroups = snapshotEnvelopeJSON(
            groups: (0..<65).map { snapshotGroupJSON(name: "G\($0)", buckets: [activeBucket]) }
        )
        let overBuckets = snapshotEnvelopeJSON(
            groups: [snapshotGroupJSON(name: "G", buckets: (0..<65).map { _ in activeBucket })]
        )
        let overWindows = snapshotEnvelopeJSON(
            groups: (0..<5).map { index in
                snapshotGroupJSON(
                    name: "G\(index)",
                    buckets: (0..<60).map { bucket in #"{"id":"b\#(bucket)","remaining_fraction":0.5}"# }
                )
            }
        )

        for (name, json) in [("65 groups", overGroups), ("65 buckets", overBuckets), ("320 windows", overWindows)] {
            XCTAssertThrowsError(try QuotaReader.antigravitySnapshot(data: Data(json.utf8)), name) { error in
                guard let failure = error as? QuotaFailure, case .invalidResponse = failure else {
                    return XCTFail("\(name): expected invalidResponse, got \(error)")
                }
            }
        }
    }

    func testSnapshotRejectsPayloadAboveLimit() {
        let padding = String(repeating: "a", count: QuotaSupport.maxJSONBytes)
        let json = "{\"padding\":\"\(padding)\",\"command\":{\"data\":{\"groups\":[{\"name\":\"G\",\"buckets\":[{\"id\":\"b\",\"remaining_fraction\":0.5}]}]}}}"
        XCTAssertGreaterThan(json.utf8.count, QuotaSupport.maxJSONBytes)

        XCTAssertThrowsError(try QuotaReader.antigravitySnapshot(data: Data(json.utf8))) { error in
            guard let failure = error as? QuotaFailure, case .invalidResponse = failure else {
                return XCTFail("expected invalidResponse, got \(error)")
            }
        }
    }

    func testSnapshotAcceptsPayloadAtLimit() throws {
        let base = #"{"padding":"","command":{"data":{"groups":[{"name":"G","buckets":[{"id":"b","remaining_fraction":0.25}]}]}}}"#
        let padding = String(repeating: "a", count: QuotaSupport.maxJSONBytes - base.utf8.count)
        let json = base.replacingOccurrences(of: #""padding":"""#, with: #""padding":"\#(padding)""#)
        XCTAssertEqual(json.utf8.count, QuotaSupport.maxJSONBytes)

        let windows = try QuotaReader.antigravitySnapshot(data: Data(json.utf8))
        XCTAssertEqual(windows.map(\.label), ["G · b"])
        XCTAssertEqual(windows.map(\.remainingPercent), [25])
    }

    private func snapshotPayloadJSON(_ bucket: String) -> Data {
        Data(snapshotEnvelopeJSON(groups: [snapshotGroupJSON(name: "G", buckets: [bucket])]).utf8)
    }

    private func snapshotGroupJSON(name: String, buckets: [String]) -> String {
        "{\"name\":\"\(name)\",\"buckets\":[\(buckets.joined(separator: ","))]}"
    }

    private func snapshotEnvelopeJSON(groups: [String]) -> String {
        "{\"status\":\"SUCCESS\",\"command\":{\"data\":{\"groups\":[\(groups.joined(separator: ","))]}}}"
    }

    private func assertSameWindows(
        _ lhs: [QuotaWindow],
        _ rhs: [QuotaWindow],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(lhs.count, rhs.count, file: file, line: line)
        for (left, right) in zip(lhs, rhs) {
            XCTAssertEqual(left.label, right.label, file: file, line: line)
            XCTAssertEqual(left.remainingPercent, right.remainingPercent, file: file, line: line)
            XCTAssertEqual(left.remainingText, right.remainingText, file: file, line: line)
            XCTAssertEqual(left.resetsAt, right.resetsAt, file: file, line: line)
            XCTAssertEqual(left.resetText, right.resetText, file: file, line: line)
        }
    }

    private func makeAntigravityExecutable(
        in directory: URL,
        version: String,
        usageJSON: String
    ) throws -> URL {
        let script = """
        #!/bin/sh
        case "$1" in
          --version)
            printf '%s\\n' \(shellQuoted(version))
            ;;
          usage)
            printf '%s\\n' \(shellQuoted(usageJSON))
            ;;
          *)
            exit 2
            ;;
        esac
        """
        return try makeExecutable(in: directory, script: script)
    }
}
