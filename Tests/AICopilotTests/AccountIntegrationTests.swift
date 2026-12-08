import XCTest
@testable import AICopilot

/// Persistent test target for the account layer. The assertions live in
/// `AccountScenarios.swift` so the same checks can run through an isolated
/// direct `swiftc` harness on machines whose SwiftPM manifest library is
/// broken.
@MainActor
final class AccountIntegrationTests: XCTestCase {
    func testAccountScenarios() async throws {
        try await AccountScenarios.runAll()
    }
}
