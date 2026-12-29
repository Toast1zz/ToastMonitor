import XCTest
@testable import ToastMonitor

final class VercelTokenPassTests: XCTestCase {
    private func pass(_ json: String) throws -> VercelTokenPassClient.Pass? {
        try VercelTokenPassClient.parse(Data(json.utf8)).get()
    }

    private func error(_ json: String) -> ServiceError? {
        if case .failure(let error) = VercelTokenPassClient.parse(Data(json.utf8)) { return error }
        return nil
    }

    func testTokenPassReportsBothWindows() throws {
        let reading = try XCTUnwrap(pass("""
        {"balance":"38.57","total_used":"1.90","token_pass":{"granted":"5.00","remaining":"4.00",
         "resets_at":"2027-01-14T00:00:00.000Z","window":{"limit":"1.00","used":"0.62",
         "started_at":"2026-12-23T18:30:00.000Z","resets_at":"2026-12-23T23:30:00.000Z"}}}
        """))
        XCTAssertEqual(try XCTUnwrap(reading.fiveHourUsedPercent), 62, accuracy: 0.001)
        XCTAssertEqual(reading.fiveHourResetAt, 1_798_068_600)
        // From granted − remaining, not from the lifetime total_used.
        XCTAssertEqual(try XCTUnwrap(reading.monthlyUsedPercent), 20, accuracy: 0.001)
        XCTAssertEqual(reading.monthlyRemaining, 4)
        XCTAssertEqual(reading.monthlyResetAt, 1_799_884_800)
    }

    /// The sample in Vercel's REST docs, which leaves out `granted`.
    func testMissingGrantComesFromTheWindowLimit() throws {
        let reading = try XCTUnwrap(pass("""
        {"balance":"95.50","token_pass":{"remaining":"12.34","resets_at":"2026-12-01T00:00:00.000Z",
         "window":{"limit":"4.00","used":"1.25","started_at":"2026-11-15T12:00:00.000Z",
         "resets_at":"2026-11-15T17:00:00.000Z"}},"total_used":"4.50"}
        """))
        XCTAssertEqual(try XCTUnwrap(reading.monthlyUsedPercent), 38.3, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(reading.fiveHourUsedPercent), 31.25, accuracy: 0.001)
    }

    func testPlusHasNoFiveHourWindow() throws {
        let reading = try XCTUnwrap(pass(
            #"{"balance":"0","token_pass":{"granted":"20","remaining":"5","resets_at":null,"window":null}}"#))
        XCTAssertNil(reading.fiveHourUsedPercent)
        XCTAssertNil(reading.monthlyResetAt)
        XCTAssertEqual(try XCTUnwrap(reading.monthlyUsedPercent), 75, accuracy: 0.001)
    }

    func testPlusWithoutGrantShowsNoInventedPercentage() throws {
        let reading = try XCTUnwrap(pass(#"{"token_pass":{"remaining":"5","window":null}}"#))
        XCTAssertNil(reading.monthlyUsedPercent)
        XCTAssertEqual(reading.monthlyRemaining, 5)
    }

    func testIdleWindowIsUnused() throws {
        let reading = try XCTUnwrap(pass("""
        {"token_pass":{"granted":"5","remaining":"0","window":{"limit":"1","used":"0",
         "started_at":null,"resets_at":null}}}
        """))
        XCTAssertEqual(reading.fiveHourUsedPercent, 0)
        XCTAssertNil(reading.fiveHourResetAt)
        XCTAssertEqual(reading.monthlyUsedPercent, 100)
    }

    func testNoActivePass() throws {
        XCTAssertNil(try pass(#"{"balance":"4.20","token_pass":null,"total_used":"1"}"#))
        XCTAssertNil(try pass(#"{"balance":"4.20","total_used":"1"}"#))
    }

    func testUnreadableResponsesFail() {
        XCTAssertEqual(error(#"{"token_pass":{"granted":"5","remaining":null,"window":null}}"#)?.kind, .server)
        XCTAssertNotNil(error(#"{"token_pass":{"remaining":"5","window":{"limit":"0","used":"0"}}}"#))
        XCTAssertNotNil(error(#"{"token_pass":"yes"}"#))
        XCTAssertNotNil(error("{}"))
        XCTAssertNotNil(error("<html>"))
    }
}
