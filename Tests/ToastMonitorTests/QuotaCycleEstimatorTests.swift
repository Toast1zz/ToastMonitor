import XCTest
@testable import ToastMonitor

final class QuotaCycleEstimatorTests: XCTestCase {
    func testCalibratedCapacityAndPerModelEquivalents() {
        let resetAt: Int64 = 1_800_604_800
        let windowSec: Int64 = 604_800
        // Two historical intervals in the same cycle:
        // Interval 0: +10% for $5 -> $0.50/pct -> $50 pool
        // Interval 1: +10% for $5 -> $0.50/pct -> $50 pool
        let samples: [QuotaCycleEstimator.Sample] = [
            .init(source: "claude", windowKey: "Weekly", ts: resetAt - 500_000, usedPct: 10, resetAt: resetAt, windowSeconds: windowSec),
            .init(source: "claude", windowKey: "Weekly", ts: resetAt - 400_000, usedPct: 20, resetAt: resetAt, windowSeconds: windowSec),
            .init(source: "claude", windowKey: "Weekly", ts: resetAt - 300_000, usedPct: 30, resetAt: resetAt, windowSeconds: windowSec),
        ]
        let locals: [QuotaCycleEstimator.IntervalLocal] = [
            .init(tokens: 10_000_000, apiCost: 5.0),
            .init(tokens: 10_000_000, apiCost: 5.0),
        ]
        // Current cycle: 50% used, $25 local cost across Opus ($20 for 20M) and Haiku ($5 for 50M)
        let rawModels: [QuotaCycleEstimator.RawModelUsage] = [
            .init(rawModel: "claude-opus-5-5", tokens: 20_000_000, apiCost: 20.0),
            .init(rawModel: "claude-haiku-5-5", tokens: 50_000_000, apiCost: 5.0),
        ]

        let summary = QuotaCycleEstimator.estimate(
            source: "claude",
            windowKey: "Weekly",
            usedPercent: 50,
            resetAt: resetAt,
            windowSeconds: windowSec,
            rawModels: rawModels,
            samples: samples,
            intervalLocals: locals
        )

        XCTAssertTrue(summary.isCalibrated)
        XCTAssertEqual(summary.localTokens, 70_000_000)
        XCTAssertEqual(summary.localCost, 25.0, accuracy: 0.001)
        XCTAssertEqual(summary.estimatedPoolCost ?? 0, 50.0, accuracy: 0.001)
        // Blended: 70M / $25 = 2.8M/$, remaining $25 -> 70M remaining -> 140M total
        XCTAssertEqual(summary.estimatedRemainingTokens, 70_000_000)
        XCTAssertEqual(summary.estimatedTotalTokens, 140_000_000)
        XCTAssertNil(summary.nonLocalPct)
        // Sorted by tokens descending: Haiku (50M) then Opus (20M)
        XCTAssertEqual(summary.models.map(\.displayName), ["Claude Haiku 5.5", "Claude Opus 5.5"])
        // Remaining $25 on one model; total = 70M used + that remainder.
        // Most expensive first: Opus (1M/$) then Haiku (10M/$).
        XCTAssertEqual(summary.modelCapacities.count, 2)
        XCTAssertEqual(summary.modelCapacities[0].shortName, "Opus 5.5")
        XCTAssertEqual(summary.modelCapacities[0].remainingTokens, 25_000_000)
        XCTAssertEqual(summary.modelCapacities[0].totalTokens, 95_000_000)
        XCTAssertEqual(summary.modelCapacities[1].shortName, "Haiku 5.5")
        XCTAssertEqual(summary.modelCapacities[1].remainingTokens, 250_000_000)
        XCTAssertEqual(summary.modelCapacities[1].totalTokens, 320_000_000)
    }

    /// Antigravity reports usage a few minutes late, so the rise lands in a
    /// later sample interval than the tokens behind it and calibration reads
    /// a pool far smaller than what the week already cost. The pool can never
    /// be smaller than local spend over the used share.
    func testPoolIsNeverSmallerThanWhatThisCycleAlreadySpent() {
        let resetAt: Int64 = 1_800_604_800
        let windowSec: Int64 = 604_800
        let samples: [QuotaCycleEstimator.Sample] = [10, 20, 30].enumerated().map { i, pct in
            .init(source: "antigravity", windowKey: "Gemini Weekly", ts: resetAt - 500_000 + Int64(i) * 100_000,
                  usedPct: Double(pct), resetAt: resetAt, windowSeconds: windowSec)
        }
        let locals: [QuotaCycleEstimator.IntervalLocal] = [.init(tokens: 1_000_000, apiCost: 0.5),
                                                           .init(tokens: 1_000_000, apiCost: 0.5)]
        let summary = QuotaCycleEstimator.estimate(
            source: "antigravity", windowKey: "Gemini Weekly", usedPercent: 60, resetAt: resetAt,
            windowSeconds: windowSec,
            rawModels: [.init(rawModel: "gemini-4-neon", tokens: 100_000_000, apiCost: 30)],
            samples: samples, intervalLocals: locals)
        XCTAssertTrue(summary.isCalibrated)
        XCTAssertEqual(summary.estimatedPoolCost ?? 0, 50, accuracy: 0.001, "$30 spent at 60% used")
        XCTAssertEqual(summary.estimatedRemainingTokens ?? 0, 66_666_667, accuracy: 2)
    }

    func testColdStartBelowThresholdRefusesToFabricateTotal() {
        let resetAt: Int64 = 1_800_018_000
        let summary = QuotaCycleEstimator.estimate(
            source: "codex",
            windowKey: "5h",
            // Under 10%, a whole percent's rounding is too coarse to extrapolate.
            usedPercent: 8,
            resetAt: resetAt,
            windowSeconds: 18_000,
            rawModels: [.init(rawModel: "gpt-5.6-sol", tokens: 500_000, apiCost: 0.5)],
            samples: [],
            intervalLocals: []
        )
        XCTAssertFalse(summary.isCalibrated)
        XCTAssertEqual(summary.localTokens, 500_000)
        XCTAssertNil(summary.estimatedPoolCost)
        XCTAssertNil(summary.estimatedTotalTokens)
        XCTAssertNil(summary.estimatedRemainingTokens)
    }

    func testColdStartFallbackAboveThresholdExtrapolatesFromCurrentCycle() {
        let resetAt: Int64 = 1_800_018_000
        let summary = QuotaCycleEstimator.estimate(
            source: "codex",
            windowKey: "5h",
            usedPercent: 20,
            resetAt: resetAt,
            windowSeconds: 18_000,
            rawModels: [.init(rawModel: "gpt-5.6-sol", tokens: 4_000_000, apiCost: 2.0)],
            samples: [],
            intervalLocals: []
        )
        XCTAssertFalse(summary.isCalibrated)
        XCTAssertEqual(summary.estimatedPoolCost ?? 0, 10.0, accuracy: 0.001)
        XCTAssertEqual(summary.estimatedTotalTokens, 20_000_000)
        XCTAssertEqual(summary.estimatedRemainingTokens, 16_000_000)
    }

    func testNonLocalShareDetectedWhenCalibrated() {
        let resetAt: Int64 = 1_800_604_800
        let windowSec: Int64 = 604_800
        let samples: [QuotaCycleEstimator.Sample] = [
            .init(source: "claude", windowKey: "Weekly", ts: resetAt - 500_000, usedPct: 10, resetAt: resetAt, windowSeconds: windowSec),
            .init(source: "claude", windowKey: "Weekly", ts: resetAt - 400_000, usedPct: 20, resetAt: resetAt, windowSeconds: windowSec),
        ]
        let locals: [QuotaCycleEstimator.IntervalLocal] = [
            .init(tokens: 10_000_000, apiCost: 5.0),
        ]
        // Pool calibrated at $50. Local cost is $10 (20% expected), but API reports 50% used -> ~30% non-local.
        let summary = QuotaCycleEstimator.estimate(
            source: "claude",
            windowKey: "Weekly",
            usedPercent: 50,
            resetAt: resetAt,
            windowSeconds: windowSec,
            rawModels: [.init(rawModel: "claude-opus-5-5", tokens: 10_000_000, apiCost: 10.0)],
            samples: samples,
            intervalLocals: locals
        )
        XCTAssertEqual(summary.nonLocalPct, 30)
    }

    func testDatabaseStoresGenericQuotaSamples() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = Database.testInstance(path: dir.appendingPathComponent("test.db").path)
        defer { db.close() }

        let s1 = QuotaCycleEstimator.Sample(source: "codex", windowKey: "Weekly", ts: 1_800_000_000,
                                            usedPct: 12, resetAt: 1_800_500_000, windowSeconds: 604_800)
        let s2 = QuotaCycleEstimator.Sample(source: "codex", windowKey: "Weekly", ts: 1_800_003_600,
                                            usedPct: 18, resetAt: 1_800_500_000, windowSeconds: 604_800)
        XCTAssertTrue(db.insertQuotaSamples([s1, s2]))
        let loaded = db.quotaSamples(source: "codex", windowKey: "Weekly", since: 1_799_000_000)
        XCTAssertEqual(loaded, [s1, s2])
    }

    func testRecentModelsPopulatePerModelCapacitiesEvenWhenUntouchedInCurrentCycle() {
        let resetAt: Int64 = 1_800_604_800
        let summary = QuotaCycleEstimator.estimate(
            source: "antigravity",
            windowKey: "Gemini Weekly",
            usedPercent: 30,
            resetAt: resetAt,
            windowSeconds: 604_800,
            rawModels: [
                .init(rawModel: "gemini-4-neon", tokens: 30_000_000, apiCost: 6.0),
            ],
            recentModels: [
                .init(rawModel: "gemini-4-neon", tokens: 100_000_000, apiCost: 20.0),
                .init(rawModel: "gemini-4-carbon", tokens: 40_000_000, apiCost: 10.0),
                .init(rawModel: "gemini-4-hydrogen", tokens: 10_000_000, apiCost: 5.0),
            ],
            samples: [],
            intervalLocals: []
        )
        // Pool cost fallback = $6 / 0.30 = $20; remaining = $14
        // Sorted most expensive -> cheapest: Hydrogen ($0.50/M) -> Carbon ($0.25/M) -> Neon ($0.20/M)
        XCTAssertEqual(summary.modelCapacities.map(\.displayName),
                       ["Gemini Hydrogen", "Gemini Carbon", "Gemini Neon"])
        // Carbon: 4M/$ * $14 = 56M left; total = 30M already used + 56M
        XCTAssertEqual(summary.modelCapacities[1].totalTokens, 86_000_000)
        XCTAssertEqual(summary.modelCapacities[1].remainingTokens, 56_000_000)
    }

    /// A cache-heavy cycle gets more tokens per dollar than the lookback.
    /// The headline must still sit between the models, not above all of them.
    func testHeadlineStaysWithinPerModelRange() {
        let resetAt: Int64 = 1_800_604_800
        let summary = QuotaCycleEstimator.estimate(
            source: "antigravity",
            windowKey: "Gemini Weekly",
            usedPercent: 30,
            resetAt: resetAt,
            windowSeconds: 604_800,
            // This cycle: 6.2M tokens per dollar.
            rawModels: [.init(rawModel: "gemini-4-neon", tokens: 49_600_000, apiCost: 8)],
            // Lookback: Neon 4.3M/$, Argon 5.5M/$, Carbon 3.4M/$.
            recentModels: [
                .init(rawModel: "gemini-4-neon", tokens: 310_000_000, apiCost: 72),
                .init(rawModel: "gemini-4-argon", tokens: 52_000_000, apiCost: 9.4),
                .init(rawModel: "gemini-4-carbon", tokens: 397_000_000, apiCost: 117),
            ],
            samples: [],
            intervalLocals: []
        )
        let caps = summary.modelCapacities
        XCTAssertEqual(caps.count, 3)
        let remaining = try! XCTUnwrap(summary.estimatedRemainingTokens)
        let total = try! XCTUnwrap(summary.estimatedTotalTokens)
        XCTAssertLessThanOrEqual(remaining, caps.map(\.remainingTokens).max()!)
        XCTAssertGreaterThanOrEqual(remaining, caps.map(\.remainingTokens).min()!)
        XCTAssertLessThanOrEqual(total, caps.map(\.totalTokens).max()!)
        XCTAssertGreaterThanOrEqual(total, caps.map(\.totalTokens).min()!)
        // All spend this cycle was Neon, so the headline matches Neon's row.
        let neon = caps.first { $0.displayName.contains("Neon") }!
        XCTAssertEqual(remaining, neon.remainingTokens)
    }

    /// Rows compare list prices on one shared mix. Hydrogen costs half of
    /// Neon, so it must show twice the tokens even when it was used with
    /// fewer cache reads (which made its own history look pricier).
    func testPerModelRatesPriceTheSharedMix() {
        let neon = QuotaCycleEstimator.RawModelUsage(
            rawModel: "gemini-4-neon", tokens: 100_000_000, apiCost: 20,
            input: 8_000_000, output: 1_000_000, cacheRead: 91_000_000)
        let hydrogen = QuotaCycleEstimator.RawModelUsage(
            rawModel: "gemini-4-hydrogen", tokens: 100_000_000, apiCost: 12,
            input: 20_000_000, output: 2_000_000, cacheRead: 78_000_000)
        let summary = QuotaCycleEstimator.estimate(
            source: "antigravity", windowKey: "Gemini Weekly", usedPercent: 30,
            resetAt: 1_800_604_800, windowSeconds: 604_800,
            rawModels: [neon], recentModels: [neon, hydrogen],
            samples: [], intervalLocals: []
        )
        let byName = Dictionary(uniqueKeysWithValues: summary.modelCapacities.map { ($0.displayName, $0) })
        let n = try! XCTUnwrap(byName["Gemini Neon"]?.remainingTokens)
        let h = try! XCTUnwrap(byName["Gemini Hydrogen"]?.remainingTokens)
        XCTAssertEqual(Double(h) / Double(n), 2, accuracy: 0.001)
    }
}
