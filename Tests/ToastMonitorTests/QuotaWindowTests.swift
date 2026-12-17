import XCTest
import SwiftUI
@testable import ToastMonitor

final class QuotaWindowTests: XCTestCase {
    private let window = QuotaWindow(label: "5h", usedPercent: 80, resetIn: nil, elapsed: 0.25)

    func testUsedModeShowsUsage() {
        XCTAssertEqual(QuotaWindow.shownPercent(used: 80, showsRemaining: false), 80)
    }

    func testRemainingModeShowsWhatIsLeft() {
        XCTAssertEqual(QuotaWindow.shownPercent(used: 80, showsRemaining: true), 20)
    }

    func testRemainingModeAtBothEnds() {
        XCTAssertEqual(QuotaWindow.shownPercent(used: 0, showsRemaining: true), 100)
        XCTAssertEqual(QuotaWindow.shownPercent(used: 100, showsRemaining: true), 0)
    }

    func testOnlyUsedModeComparesAgainstTime() {
        XCTAssertEqual(window.barElapsed(showsRemaining: false), 0.25)
        XCTAssertNil(window.barElapsed(showsRemaining: true))
    }
}

extension QuotaWindowTests {
    private func codex(_ pct: Double, weekly: Bool = true, tokens: Int64 = 1_680_000,
                       mixed: Bool = false) -> QuotaWindow {
        let label = weekly ? "Weekly" : "5h"
        var usage: [QuotaCycleEstimator.RawModelUsage] = [
            .init(rawModel: "gpt-6.3-astra", tokens: tokens, apiCost: 0)
        ]
        if mixed { usage.append(.init(rawModel: "gpt-6.1-sol", tokens: 320_000, apiCost: 0.5)) }
        let cycle = QuotaCycleEstimator.estimate(
            source: "codex", windowKey: label, usedPercent: pct, resetAt: 1_800_000_000,
            windowSeconds: weekly ? 604800 : 18000, rawModels: usage,
            recentModels: usage + [.init(rawModel: "older", tokens: 1_000_000, apiCost: 1)],
            samples: [], intervalLocals: [])
        return QuotaWindow(id: "codex:" + label, label: label, usedPercent: pct,
                           resetIn: weekly ? "7.0d" : "4.4h", elapsed: 0.01, cycle: cycle)
    }

    func testCodexOverlappingWindowsUseIndependentPercentagesWithoutPrices() throws {
        let short = codex(10, weekly: false)
        let week = codex(2)
        XCTAssertEqual(short.tokenText(showsRemaining: false), "1.68M / ≈16.8M")
        XCTAssertEqual(week.tokenText(showsRemaining: false), "1.68M / ≈84.0M")
        XCTAssertEqual(week.tokenText(showsRemaining: true), "≈82.3M left")
        XCTAssertEqual(short.cycle?.isRoughProjection, false)
        XCTAssertEqual(week.cycle?.isRoughProjection, true)
        for window in [short, week] {
            let cycle = try XCTUnwrap(window.cycle)
            XCTAssertTrue(window.canExpand)
            XCTAssertEqual(cycle.modelCapacities.count, 1)
            XCTAssertEqual(cycle.modelCapacities.first?.remainingTokens, cycle.estimatedRemainingTokens)
            XCTAssertNil(cycle.estimatedPoolCost)
        }
    }

    func testConflictingWeeklyProjectionRetainsUsageAndPercentage() throws {
        let short = try XCTUnwrap(codex(10, weekly: false).cycle)
        let week = try XCTUnwrap(codex(20).cycle)
        let checked = week.checkedAgainstShortWindow(short)
        XCTAssertNil(checked.estimatedTotalTokens)
        XCTAssertNil(checked.estimatedRemainingTokens)
        XCTAssertTrue(checked.modelCapacities.isEmpty)
        XCTAssertEqual(checked.models, week.models)
        XCTAssertEqual(checked.usedPercent, 20)
        XCTAssertEqual(checked.localTokens, 1_680_000)
        let normal = try XCTUnwrap(codex(2).cycle)
        XCTAssertEqual(normal.checkedAgainstShortWindow(short), normal)
    }

    func testInsufficientEvidenceShowsUsageOnly() {
        for window in [codex(0), codex(1), codex(2, tokens: 10), codex(8, weekly: false)] {
            XCTAssertTrue(window.canExpand)
            XCTAssertTrue(window.tokenText(showsRemaining: false)?.hasSuffix(" used") == true)
            XCTAssertNil(window.tokenText(showsRemaining: true))
            XCTAssertEqual(window.cycle?.modelCapacities.count, 0)
        }
        XCTAssertFalse(codex(0, tokens: 0).canExpand)
        XCTAssertEqual(codex(100).tokenText(showsRemaining: true), "0 left")
    }

    func testPartlyPricedMixNeverAssignsPoolToOneModel() {
        let week = codex(20, mixed: true)
        XCTAssertEqual(week.cycle?.estimatedTotalTokens, 10_000_000)
        XCTAssertEqual(week.cycle?.modelCapacities.count, 0)
        XCTAssertEqual(week.cycle?.models.count, 2)
        XCTAssertTrue(week.canExpand)
    }

    func testQuotaSnapshotDoesNotCountCallsAfterReading() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = Database.testInstance(path: dir.appendingPathComponent("test.db").path)
        defer { db.close() }
        let now: Int64 = 1_800_000_000
        let turns = [now, now + 1].map { ts in
            TurnRecord(tool: .codex, sessionID: "a", project: nil, model: "unpriced", ts: ts,
                       inputTokens: 1_680_000, outputTokens: 0, cacheRead: 1_000_000,
                       cacheWrite: 0, cost: 0)
        }
        XCTAssertTrue(db.insertTurns(turns))
        let summary = db.quotaCycleSummary(source: "codex", tool: "codex", windowKey: "Weekly",
                                           usedPercent: 2, resetAt: now + 600000,
                                           windowSeconds: 604800, now: now)
        XCTAssertEqual(summary.localTokens, 1_680_000)
        XCTAssertEqual(summary.estimatedTotalTokens, 84_000_000)
    }
}

extension QuotaWindowTests {
    @MainActor func testExpandedWeeklyRenderInBothAppearances() async throws {
        _ = NSApplication.shared
        let row = codex(2)
        let collapsed = NSHostingView(rootView: QuotaWindowLine(window: row, tint: TMDesign.openAI))
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let host = NSHostingView(rootView: QuotaWindowLine(window: row, tint: TMDesign.openAI, isExpanded: true))
            host.appearance = NSAppearance(named: appearance)
            host.frame.size = NSSize(width: 352, height: host.fittingSize.height)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertGreaterThan(host.fittingSize.height, collapsed.fittingSize.height)
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            XCTAssertNotNil(rep.representation(using: .png, properties: [:]))
        }
    }
}
