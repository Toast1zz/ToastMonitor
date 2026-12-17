import XCTest
import SwiftUI
@testable import ToastMonitor

final class AuditFixUITests: XCTestCase {

    // MARK: - UsageAnalysisView strict weak ordering

    func testUsageAnalysisSortedAggregatesDescendingWithEqualValuesAndNilCacheDoesNotCrash() {
        var rows: [UsageAnalysisView.AggregateRow] = []
        for i in (0..<40).reversed() {
            let name = String(format: "model-%02d", i)
            let cacheRate: Double? = (i % 3 == 0) ? nil : (i % 2 == 0 ? 0.5 : 0.75)
            rows.append(UsageAnalysisView.AggregateRow(
                name: name,
                tokens: 1_000,
                calls: 5,
                cost: 0,
                ratio: 1.0 / 40.0,
                color: .accentColor,
                cacheRate: cacheRate
            ))
        }

        for column in [UsageAnalysisView.SortColumn.tokens, .calls, .cost, .cache] {
            for ascending in [true, false] {
                let sorted = UsageAnalysisView.sortedAggregates(
                    rows,
                    by: UsageAnalysisView.TableSort(column: column, ascending: ascending)
                )
                XCTAssertEqual(sorted.count, rows.count)

                if column == .cache {
                    let firstNil = sorted.firstIndex { $0.cacheRate == nil }
                    let lastNonNil = sorted.lastIndex { $0.cacheRate != nil }
                    if let firstNil, let lastNonNil {
                        XCTAssertGreaterThan(firstNil, lastNonNil,
                                             "nil cacheRate must sort last (ascending=\(ascending))")
                    }
                    // Equal cacheRate rows break ties by name ascending.
                    let nilNames = sorted.filter { $0.cacheRate == nil }.map(\.name)
                    XCTAssertEqual(nilNames, nilNames.sorted())
                } else {
                    // All rows are equal on tokens/calls/cost, so tie-breaker sorts by name.
                    XCTAssertEqual(sorted.map(\.name), rows.map(\.name).sorted())
                }
            }
        }
    }

    // MARK: - PopoverHomeView quota estimate markers & rough note

    func testQuotaWindowEstimateMarkersAndRoughProjectionNote() {
        let usage = [QuotaCycleEstimator.RawModelUsage(rawModel: "gpt-6.3-astra", tokens: 1_680_000, apiCost: 0)]
        let roughCycle = QuotaCycleEstimator.estimate(
            source: "codex", windowKey: "Weekly", usedPercent: 2, resetAt: 1_800_000_000,
            windowSeconds: 604_800, rawModels: usage, recentModels: usage, samples: [], intervalLocals: [])
        let roughWindow = QuotaWindow(id: "codex:Weekly", label: "Weekly", usedPercent: 2,
                                      resetIn: "7.0d", elapsed: 0.01, cycle: roughCycle)

        XCTAssertEqual(roughWindow.tokenText(showsRemaining: false), "1.68M / ≈84.0M")
        XCTAssertEqual(roughWindow.tokenText(showsRemaining: true), "≈82.3M left")
        let note = roughWindow.roughProjectionNote
        XCTAssertNotNil(note)
        XCTAssertTrue(note?.contains("Rough estimate") == true)
        XCTAssertTrue(note?.contains("2%") == true)

        let normalCycle = QuotaCycleEstimator.estimate(
            source: "codex", windowKey: "5h", usedPercent: 10, resetAt: 1_800_000_000,
            windowSeconds: 18_000, rawModels: usage, recentModels: usage, samples: [], intervalLocals: [])
        let normalWindow = QuotaWindow(id: "codex:5h", label: "5h", usedPercent: 10,
                                       resetIn: "4.4h", elapsed: 0.1, cycle: normalCycle)
        XCTAssertEqual(normalWindow.tokenText(showsRemaining: false), "1.68M / ≈16.8M")
        XCTAssertNil(normalWindow.roughProjectionNote)

        let exhaustedCycle = QuotaCycleEstimator.estimate(
            source: "codex", windowKey: "5h", usedPercent: 100, resetAt: 1_800_000_000,
            windowSeconds: 18_000, rawModels: usage, recentModels: usage, samples: [], intervalLocals: [])
        let exhaustedWindow = QuotaWindow(id: "codex:5h", label: "5h", usedPercent: 100,
                                          resetIn: "1.0h", elapsed: 0.8, cycle: exhaustedCycle)
        XCTAssertEqual(exhaustedWindow.tokenText(showsRemaining: true), "0 left")
    }

    // MARK: - QuotaAlertManager currency formatting

    @MainActor
    func testRenewalPriceFormattingRespectsCurrency() {
        XCTAssertEqual(QuotaAlertManager.formattedRenewalPrice(20, currency: "USD"), "$20.00")
        XCTAssertEqual(QuotaAlertManager.formattedRenewalPrice(20, currency: ""), "$20.00")
        XCTAssertEqual(QuotaAlertManager.formattedRenewalPrice(140, currency: "CNY"), "¥140.00")
        XCTAssertEqual(QuotaAlertManager.formattedRenewalPrice(19.99, currency: "eur"), "€19.99")
        XCTAssertEqual(QuotaAlertManager.formattedRenewalPrice(15.5, currency: "GBP"), "£15.50")
        XCTAssertEqual(QuotaAlertManager.formattedRenewalPrice(3000, currency: "JPY"), "¥3000")
        XCTAssertEqual(QuotaAlertManager.formattedRenewalPrice(25, currency: "CAD"), "CAD 25.00")
    }

    // MARK: - UsageQueryService loadDailyAggsByModel cache

    func testDailyAggsByModelCacheReusesAndInvalidates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = Database.testInstance(path: dir.appendingPathComponent("test.db").path)
        defer { db.close() }
        let fixedNow = Date(timeIntervalSince1970: 1_760_000_000)
        let service = UsageQueryService(database: db, now: { fixedNow })

        let turn = TurnRecord(tool: .claude, sessionID: "s1", project: nil, model: "claude-sonnet-4",
                              ts: 1_759_999_000, inputTokens: 100, outputTokens: 50,
                              cacheRead: 0, cacheWrite: 0, cost: 0.01)
        XCTAssertTrue(db.insertTurns([turn]))

        let first = expectation(description: "first load")
        service.loadDailyAggsByModel(days: 7) { rows in
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows.first?.totalTokens, 150)
            first.fulfill()
        }
        wait(for: [first], timeout: 5)

        let second = expectation(description: "cached load")
        service.loadDailyAggsByModel(days: 7) { rows in
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows.first?.totalTokens, 150)
            second.fulfill()
        }
        wait(for: [second], timeout: 5)

        let turn2 = TurnRecord(tool: .claude, sessionID: "s2", project: nil, model: "claude-sonnet-4",
                               ts: 1_759_999_500, inputTokens: 200, outputTokens: 100,
                               cacheRead: 0, cacheWrite: 0, cost: 0.02)
        XCTAssertTrue(db.insertTurns([turn2]))

        let third = expectation(description: "post-write load")
        service.loadDailyAggsByModel(days: 7) { rows in
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows.first?.totalTokens, 450)
            third.fulfill()
        }
        wait(for: [third], timeout: 5)
    }
}
