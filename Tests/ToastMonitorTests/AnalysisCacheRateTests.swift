import XCTest
@testable import ToastMonitor

final class AnalysisCacheRateTests: XCTestCase {
    private var todayKey: Int64 {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return Int64((c.year ?? 2026) * 10_000 + (c.month ?? 1) * 100 + (c.day ?? 1))
    }

    /// Cache rate is cache reads over every prompt token, whether a tool
    /// reports cache reads apart from input or inside it.
    func testCacheRateByModelHandlesBothInputConventions() {
        let aggs: [(day: Int64, model: String, input: Int64, output: Int64, cacheRead: Int64, cost: Double, count: Int64, totalTokens: Int64, cacheWrite: Int64)] = [
            // Cache reads apart from input, writes count as fresh: 900 / (50 + 900 + 50).
            (todayKey, "claude-opus-5-5", 50, 50, 900, 1, 1, 1_000, 50),
            // Cache reads inside input: 800 / 1000.
            (todayKey, "gpt-6-sol", 1_000, 50, 800, 1, 1, 1_050, 0),
            // Output only: no rate.
            (todayKey, "gemini-4-neon", 0, 50, 0, 1, 1, 50, 0),
        ]
        let data = UsageAnalysisView.build(aggs: [], modelAggs: aggs, grouping: .byModel,
                                           range: .d7, modelColors: [:])
        let rates = Dictionary(uniqueKeysWithValues: data.aggregates.map { ($0.name, $0.cacheRate) })
        XCTAssertEqual(rates[ModelName.display("claude-opus-5-5")]!!, 0.9, accuracy: 0.0001)
        XCTAssertEqual(rates[ModelName.display("gpt-6-sol")]!!, 0.8, accuracy: 0.0001)
        XCTAssertNil(rates[ModelName.display("gemini-4-neon")]!)
    }
}
