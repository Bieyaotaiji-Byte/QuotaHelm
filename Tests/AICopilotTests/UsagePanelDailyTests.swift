import XCTest

final class UsagePanelDailyTests: XCTestCase {
    func testUsagePanelDailyScenarios() async throws {
        try await UsagePanelDailyScenarios.runAll()
    }
}
