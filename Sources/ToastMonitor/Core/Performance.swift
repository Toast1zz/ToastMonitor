import Foundation

/// Timing for one model call. A call's records can arrive across several
/// reads (request line, then one line per content block), so every field is
/// optional and rows merge in the database by (tool, key).
struct PerfSample: Equatable {
    let tool: ToolKind
    /// Request identity within the tool (Claude request id, OpenCode message id).
    let key: String
    var model: String?
    /// When the request was sent.
    var requestMs: Int64?
    /// When the first output token arrived.
    var firstTokenMs: Int64?
    /// When the last output token arrived.
    var lastMs: Int64?
    /// Generated tokens, reasoning included.
    var outputTokens: Int64 = 0

    /// Folds a later record for the same call into this one.
    mutating func merge(_ other: PerfSample) {
        model = model ?? other.model
        requestMs = requestMs ?? other.requestMs
        firstTokenMs = firstTokenMs ?? other.firstTokenMs
        if let end = other.lastMs { lastMs = max(lastMs ?? end, end) }
        outputTokens = max(outputTokens, other.outputTokens)
    }
}

/// How output speed (tokens/second) is calculated.
enum SpeedMode: String, CaseIterable, Identifiable, Sendable {
    /// Output tokens divided by streaming time (`last_ms - first_ms`).
    case streaming = "Streaming"
    /// Output tokens divided by total call time (`last_ms - request_ms`),
    /// including pre-first-token wait and hidden thinking.
    case endToEnd = "End-to-End"
    var id: String { rawValue }
}

/// One measured call, ready for charting. Any figure may be missing.
struct PerfPoint: Equatable, Sendable {
    let day: Int64
    let tool: String
    let model: String
    let ttftMs: Double?
    let tokensPerSecond: Double?
    let endToEndTokensPerSecond: Double?

    init(day: Int64, tool: String, model: String, ttftMs: Double?,
         tokensPerSecond: Double?, endToEndTokensPerSecond: Double? = nil) {
        self.day = day
        self.tool = tool
        self.model = model
        self.ttftMs = ttftMs
        self.tokensPerSecond = tokensPerSecond
        self.endToEndTokensPerSecond = endToEndTokensPerSecond
    }
}

enum PerfStats {
    /// Calls shorter than this are dominated by write and clock granularity.
    static let minOutputTokens: Int64 = 50
    static let minGenerationMs: Int64 = 250

    static func median(_ values: [Double]) -> Double? {
        percentile(values, p: 0.5)
    }

    static func percentile(_ values: [Double], p: Double) -> Double? {
        let finite = values.filter(\.isFinite)
        guard !finite.isEmpty else { return nil }
        let sorted = finite.sorted()
        let clamped = min(max(p, 0), 1)
        let pos = clamped * Double(sorted.count - 1)
        let lo = Int(floor(pos))
        let hi = Int(ceil(pos))
        if lo == hi { return sorted[lo] }
        let frac = pos - Double(lo)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * frac
    }
}
