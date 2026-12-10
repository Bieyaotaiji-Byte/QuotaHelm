import XCTest
@testable import AICopilot

@MainActor
final class QuotaPanelPresentationTests: XCTestCase {
    func testQuotaPanelPresentationScenarios() throws {
        try QuotaPanelPresentationScenarios.runAll()
    }
}
