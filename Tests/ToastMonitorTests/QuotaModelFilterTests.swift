import XCTest
@testable import ToastMonitor

final class QuotaModelFilterTests: XCTestCase {
    private let geminiPool = ["Gemini Neon", "Gemini Helium", "Orchestrator (Neon)"]

    func testFamilyMatchesVersionedModelName() {
        XCTAssertTrue(QuotaCycleEstimator.matchesModelFilter("gemini-4-helium", filter: geminiPool))
        XCTAssertTrue(QuotaCycleEstimator.matchesModelFilter("gemini-4-neon", filter: geminiPool))
    }

    func testFamilyDoesNotMatchOtherModels() {
        XCTAssertFalse(QuotaCycleEstimator.matchesModelFilter("gemini-4-carbon", filter: geminiPool))
        XCTAssertFalse(QuotaCycleEstimator.matchesModelFilter("claude-opus-5-5", filter: geminiPool))
    }

    func testPlainSubstringFiltersStillMatch() {
        XCTAssertTrue(QuotaCycleEstimator.matchesModelFilter("claude-opus-5-5", filter: ["opus"]))
        XCTAssertTrue(QuotaCycleEstimator.matchesModelFilter("gemini-4-helium", filter: ["gemini"]))
        XCTAssertTrue(QuotaCycleEstimator.matchesModelFilter("claude-opus-5-5", filter: ["Claude Opus 5.5"]))
        XCTAssertTrue(QuotaCycleEstimator.matchesModelFilter("anything", filter: nil))
    }
}
