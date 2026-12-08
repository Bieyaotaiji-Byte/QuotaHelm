import Foundation
import XCTest
@testable import QuotaCore

final class TemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

func makeExecutable(in directory: URL, name: String = "fake-cli", script: String) throws -> URL {
    let url = directory.appendingPathComponent(name)
    try Data(script.utf8).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

func shellQuoted(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
}

func assertQuotaFailure(
    _ expected: QuotaFailure,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ operation: () async throws -> Void
) async {
    do {
        try await operation()
        XCTFail("Expected QuotaFailure", file: file, line: line)
    } catch let actual as QuotaFailure {
        switch (expected, actual) {
        case (.unauthorized, .unauthorized),
             (.unsupported, .unsupported),
             (.unavailable, .unavailable),
             (.invalidResponse, .invalidResponse):
            break
        case (.rateLimited, .rateLimited):
            break
        default:
            XCTFail("Expected \(expected), got \(actual)", file: file, line: line)
        }
    } catch {
        XCTFail("Expected QuotaFailure, got \(error)", file: file, line: line)
    }
}
