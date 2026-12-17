import Foundation

/// Approximate per-1M-token pricing (USD) for common models.
/// Unknown models fall back to nil cost (tokens still shown).
/// Matching picks the longest prefix. A shorter family name never wins
/// because it happens to be a substring (`gpt-5` does not price `gpt-5-mini`).
struct ModelPrice {
    let input: Double      // per 1M input tokens
    let output: Double     // per 1M output tokens
    let cacheRead: Double  // per 1M cache-read input tokens
    let cacheWrite: Double // per 1M cache-write input tokens
    /// Every rate is multiplied when one request's prompt is over this size.
    var longPromptThreshold: Int64? = nil
    var longPromptMultiplier: Double = 1
    /// Replaces `longPromptMultiplier` for output when the two differ.
    var longPromptOutputMultiplier: Double? = nil
}

enum Pricing {
    /// Labels the table that priced a row. Bumping it does not touch stored
    /// costs: a price change applies to new usage, and history keeps what it
    /// was priced at. Only `correctedModels` below are ever repriced.
    static let version = "2026-12-12"
    /// A row priced before this revision by a model in `correctedModels` was
    /// priced from a wrong table entry, so its stored cost is an error rather
    /// than history. Add to this only when the table itself was wrong.
    /// 2026-12-11: Gemini 4 had no entry and was priced as generic Gemini.
    static let correctionRevision = "2026-12-11"
    static let correctedModels = ["%sonnet-5-5%", "%sonnet-5.5%", "%haiku-5-5%", "%haiku-5.5%",
                                    "%gpt-5.6%", "%gpt-5.5%", "%gpt-5.4-mini%", "%gpt-5.4-nano%",
                                    "%gpt-5.4-pro%", "%gpt-5.2%", "%gpt-5-pro%", "%gpt-5.3-codex%",
                                    "%gpt-4.1-mini%", "%gemini-4-%"]
    /// Claude Haiku 5.5 only: a prompt counts input, cache reads and writes.
    static let longPromptThreshold: Int64 = 100_000
    /// OpenAI's long context starts above this many input tokens.
    static let longContextThreshold: Int64 = 272_000
    /// Models with a long-context entry below, for matching stored rows in SQL.
    // Ends-with patterns (`%gpt-5.4`) plus dated snapshots (`%gpt-5.4-20%`)
    // and suffixed variants (`:online`, `[1m]`, `-latest`).
    // A trailing % on `gpt-5.4` would also mark mini and nano, which have no
    // long-context rate.
    static let longContextModels = ["%gpt-6.3-astra%", "%gpt-6.2-astra%", "%gpt-6.1-sol%", "%gpt-6.1-terra%", "%gpt-6-astra%", "%gpt-6-sol%", "%gpt-6-luna%",
                                    "%gpt-5.6-sol%", "%gpt-5.6-terra%", "%gpt-5.6-luna%", "%gpt-5.6-20%", "%gpt-5.6-latest%", "%gpt-5.6:%", "%gpt-5.6[%", "%gpt-5.6",
                                    "%gpt-5.5-pro%", "%gpt-5.5-20%", "%gpt-5.5-latest%", "%gpt-5.5:%", "%gpt-5.5[%", "%gpt-5.5",
                                    "%gpt-5.4-pro%", "%gpt-5.4-20%", "%gpt-5.4-latest%", "%gpt-5.4:%", "%gpt-5.4[%", "%gpt-5.4"]
    /// Marks an estimated row whose computed price is zero, so the 60s
    /// backfill does not select it again until this revision changes.
    static let zeroCostStamp = version + "#0"
    static let table: [(pattern: String, price: ModelPrice)] = [
        // Claude
        // Five-minute cache writes only; one-hour writes cost twice the input rate.
        ("claude-fable-5-2", ModelPrice(input: 8, output: 40, cacheRead: 0.20, cacheWrite: 10)),
        ("claude-fable-5-1", ModelPrice(input: 10, output: 50, cacheRead: 0.25, cacheWrite: 12.5)),
        ("claude-fable-5", ModelPrice(input: 10, output: 50, cacheRead: 1, cacheWrite: 12.5)),
        ("claude-mythos-5-2", ModelPrice(input: 8, output: 40, cacheRead: 0.20, cacheWrite: 10)),
        ("claude-mythos-5-1", ModelPrice(input: 10, output: 50, cacheRead: 0.25, cacheWrite: 12.5)),
        ("claude-mythos-5", ModelPrice(input: 10, output: 50, cacheRead: 1, cacheWrite: 12.5)),
        ("claude-opus-5-5", ModelPrice(input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5)),
        ("claude-opus-5", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25)),
        ("claude-opus-4-8", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25)),
        ("claude-opus-4-7", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25)),
        ("claude-opus-4-6", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25)),
        ("claude-opus-4-5", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25)),
        ("claude-opus-4-1", ModelPrice(input: 15, output: 75, cacheRead: 1.5, cacheWrite: 18.75)),
        ("claude-opus-4", ModelPrice(input: 15, output: 75, cacheRead: 1.5, cacheWrite: 18.75)),
        ("claude-sonnet-5-5", ModelPrice(input: 2, output: 10, cacheRead: 0.1, cacheWrite: 2.5)),
        ("claude-sonnet-5", ModelPrice(input: 2, output: 10, cacheRead: 0.2, cacheWrite: 2.5)),
        ("claude-sonnet-4-6", ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75)),
        ("claude-sonnet-4-5", ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75)),
        ("claude-sonnet-4", ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75)),
        ("claude-3-7-sonnet", ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75)),
        // Dashed variants: "claude-3-5-haiku" does NOT contain "claude-3.5"
        // or "claude-3-haiku" — without these entries it would fall to the
        // catch-all claude rate (3/15), pricing haiku ~12x too high.
        ("claude-3-5-haiku", ModelPrice(input: 0.8, output: 4, cacheRead: 0.08, cacheWrite: 1)),
        ("claude-3-5-opus", ModelPrice(input: 15, output: 75, cacheRead: 1.5, cacheWrite: 18.75)),
        ("claude-3-5-sonnet", ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75)),
        ("claude-3-haiku", ModelPrice(input: 0.25, output: 1.25, cacheRead: 0.03, cacheWrite: 0.3)),
        // Every rate is 5× for a prompt over 100k tokens. The one-hour write is
        // 2× input ($0.20, or $1 long), applied by estimate(cacheWrite1h:).
        // https://platform.claude.com/docs/en/about-claude/pricing
        ("claude-haiku-5-5", ModelPrice(input: 0.10, output: 0.50, cacheRead: 0.01, cacheWrite: 0.125,
                                        longPromptThreshold: longPromptThreshold, longPromptMultiplier: 5)),
        ("claude-haiku-4-5", ModelPrice(input: 1, output: 5, cacheRead: 0.1, cacheWrite: 1.25)),
        // Short-context list prices. The cache-write column is the 30-minute
        // write; 12-hour writes are not modeled. Over 272k input tokens these
        // cost 2× input and cache, 1.5× output. OpenAI does not say whether the
        // whole request pays that, so charging all of it is an estimate.
        // https://developers.openai.com/api/docs/pricing
        ("gpt-6.3-astra", longContext(ModelPrice(input: 8, output: 40, cacheRead: 0.40, cacheWrite: 10))),
        ("gpt-6.2-astra", longContext(ModelPrice(input: 8, output: 40, cacheRead: 0.40, cacheWrite: 10))),
        ("gpt-6.1-sol", longContext(ModelPrice(input: 2, output: 10, cacheRead: 0.10, cacheWrite: 2.50))),
        ("gpt-6.1-terra", longContext(ModelPrice(input: 1, output: 5, cacheRead: 0.05, cacheWrite: 1.25))),
        ("gpt-6-astra", longContext(ModelPrice(input: 10, output: 50, cacheRead: 1, cacheWrite: 12.50))),
        ("gpt-6-sol", longContext(ModelPrice(input: 2, output: 10, cacheRead: 0.20, cacheWrite: 2.50))),
        ("gpt-6-luna", longContext(ModelPrice(input: 0.10, output: 0.50, cacheRead: 0.01, cacheWrite: 0.125))),
        // GPT-5 family. Longer names are listed before the family so a reader
        // can see the intended rate; matching itself picks the longest prefix.
        // `gpt-5.6` is the official alias for gpt-5.6-sol and uses Sol's rate.
        // Cyber models have no long-context SKU. Pro models list no cache SKU.
        // Where the page omits a 30-minute write, cacheWrite is 1.25× input,
        // the published family rule for GPT-5.6 and later.
        // https://developers.openai.com/api/docs/pricing
        ("gpt-5.6-cyber", ModelPrice(input: 12.50, output: 75, cacheRead: 1.25, cacheWrite: 15.625)),
        ("gpt-5.6-sol", longContext(ModelPrice(input: 4, output: 20, cacheRead: 0.40, cacheWrite: 5))),
        ("gpt-5.6-terra", longContext(ModelPrice(input: 2, output: 12, cacheRead: 0.20, cacheWrite: 2.50))),
        ("gpt-5.6-luna", longContext(ModelPrice(input: 0.20, output: 1.20, cacheRead: 0.02, cacheWrite: 0.25))),
        ("gpt-5.6", longContext(ModelPrice(input: 4, output: 20, cacheRead: 0.40, cacheWrite: 5))),
        ("gpt-5.5-cyber", ModelPrice(input: 12.50, output: 75, cacheRead: 1.25, cacheWrite: 15.625)),
        ("gpt-5.5-pro", longContext(ModelPrice(input: 30, output: 180, cacheRead: 0, cacheWrite: 0))),
        ("gpt-5.5", longContext(ModelPrice(input: 5, output: 30, cacheRead: 0.50, cacheWrite: 6.25))),
        ("gpt-5.4-mini", ModelPrice(input: 0.75, output: 4.50, cacheRead: 0.075, cacheWrite: 0.9375)),
        ("gpt-5.4-nano", ModelPrice(input: 0.20, output: 1.25, cacheRead: 0.02, cacheWrite: 0.25)),
        ("gpt-5.4-pro", longContext(ModelPrice(input: 30, output: 180, cacheRead: 0, cacheWrite: 0))),
        ("gpt-5.4", longContext(ModelPrice(input: 2.5, output: 15, cacheRead: 0.25, cacheWrite: 1.875))),
        ("gpt-5.3-codex", ModelPrice(input: 1.75, output: 14, cacheRead: 0.175, cacheWrite: 2.1875)),
        ("gpt-5.2-pro", ModelPrice(input: 21, output: 168, cacheRead: 0, cacheWrite: 0)),
        ("gpt-5.2", ModelPrice(input: 1.75, output: 14, cacheRead: 0.175, cacheWrite: 2.1875)),
        ("gpt-5.1-codex-mini", ModelPrice(input: 0.25, output: 2, cacheRead: 0.025, cacheWrite: 0.375)),
        ("gpt-5-pro", ModelPrice(input: 15, output: 120, cacheRead: 0, cacheWrite: 0)),
        ("gpt-5-nano", ModelPrice(input: 0.05, output: 0.4, cacheRead: 0.005, cacheWrite: 0.075)),
        ("gpt-5-mini", ModelPrice(input: 0.25, output: 2, cacheRead: 0.025, cacheWrite: 0.375)),
        ("gpt-5", ModelPrice(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite: 1.875)),
        ("gpt-4.1-nano", ModelPrice(input: 0.1, output: 0.4, cacheRead: 0.025, cacheWrite: 0.15)),
        ("gpt-4.1-mini", ModelPrice(input: 0.4, output: 1.6, cacheRead: 0.10, cacheWrite: 0.6)),
        ("gpt-4.1", ModelPrice(input: 2, output: 8, cacheRead: 0.5, cacheWrite: 3)),
        ("gpt-4o-mini", ModelPrice(input: 0.15, output: 0.6, cacheRead: 0.075, cacheWrite: 0.15)),
        ("gpt-4o", ModelPrice(input: 2.5, output: 10, cacheRead: 1.25, cacheWrite: 2.5)),
        ("gpt-4", ModelPrice(input: 2.5, output: 10, cacheRead: 1.25, cacheWrite: 2.5)),
        // DeepSeek
        // `deepseek-flash` currently aliases `deepseek-v4.1-flash`.
        ("deepseek-v4.1-flash", ModelPrice(input: 0.28, output: 0.42, cacheRead: 0.028, cacheWrite: 0.28)),
        ("deepseek-v4-flash", ModelPrice(input: 0.28, output: 0.42, cacheRead: 0.028, cacheWrite: 0.28)),
        ("deepseek-flash", ModelPrice(input: 0.28, output: 0.42, cacheRead: 0.028, cacheWrite: 0.28)),
        ("deepseek-v4", ModelPrice(input: 0.28, output: 0.42, cacheRead: 0.028, cacheWrite: 0.28)),
        ("deepseek-chat", ModelPrice(input: 0.28, output: 0.42, cacheRead: 0.028, cacheWrite: 0.28)),
        ("deepseek-r1", ModelPrice(input: 0.55, output: 2.19, cacheRead: 0.055, cacheWrite: 0.55)),
        ("deepseek-reasoner", ModelPrice(input: 0.56, output: 1.68, cacheRead: 0.056, cacheWrite: 0.56)),
        ("deepseek", ModelPrice(input: 0.28, output: 0.42, cacheRead: 0.028, cacheWrite: 0.28)),
        // Others
        // Gemini 4: AI Studio standard paid tier. Caching is implicit, with no
        // separate write charge, so cache writes cost plain input.
        // Argon routes to Carbon at Carbon rates after 2026-12-15.
        ("gemini-4-carbon", ModelPrice(input: 4, output: 20, cacheRead: 0.20, cacheWrite: 4)),
        ("gemini-4-argon", ModelPrice(input: 4, output: 20, cacheRead: 0.20, cacheWrite: 4)),
        ("gemini-4-neon", ModelPrice(input: 3, output: 15, cacheRead: 0.15, cacheWrite: 3)),
        ("gemini-4-hydrogen", ModelPrice(input: 1.5, output: 7.5, cacheRead: 0.075, cacheWrite: 1.5)),
        ("gemini-3.5-flash", ModelPrice(input: 0.3, output: 2.5, cacheRead: 0.03, cacheWrite: 0.45)),
        ("gemini-3-flash", ModelPrice(input: 0.3, output: 2.5, cacheRead: 0.03, cacheWrite: 0.45)),
        ("gemini-2.5-flash-lite", ModelPrice(input: 0.1, output: 0.4, cacheRead: 0.025, cacheWrite: 0.15)),
        ("gemini-2.5-flash", ModelPrice(input: 0.3, output: 2.5, cacheRead: 0.03, cacheWrite: 0.45)),
        ("gemini-2.5", ModelPrice(input: 1.25, output: 10, cacheRead: 0.0625, cacheWrite: 1.875)),
        ("gemini-2.0-flash", ModelPrice(input: 0.1, output: 0.4, cacheRead: 0.025, cacheWrite: 0.15)),
        ("gemini-2.0", ModelPrice(input: 1.25, output: 10, cacheRead: 0.0625, cacheWrite: 1.875)),
        ("gemini", ModelPrice(input: 1.25, output: 10, cacheRead: 0.0625, cacheWrite: 1.875)),
        ("grok-4-fast", ModelPrice(input: 0.2, output: 0.5, cacheRead: 0.05, cacheWrite: 0.2)),
        ("grok-code-fast", ModelPrice(input: 0.2, output: 1.5, cacheRead: 0.02, cacheWrite: 0.2)),
        ("grok-3-mini", ModelPrice(input: 0.3, output: 0.5, cacheRead: 0.075, cacheWrite: 0.3)),
        ("grok", ModelPrice(input: 3, output: 15, cacheRead: 0.75, cacheWrite: 3)),
        ("minimax-m1", ModelPrice(input: 0.4, output: 2.2, cacheRead: 0.04, cacheWrite: 0.4)),
        ("minimax", ModelPrice(input: 0.3, output: 1.2, cacheRead: 0.03, cacheWrite: 0.375)),
        ("mimo", ModelPrice(input: 0.1, output: 0.3, cacheRead: 0.01, cacheWrite: 0.1)),
        ("codex-mini", ModelPrice(input: 1.5, output: 6, cacheRead: 0.375, cacheWrite: 1.5)),
        ("qwen3", ModelPrice(input: 0.5, output: 2, cacheRead: 0.05, cacheWrite: 0.75)),
        ("qwen", ModelPrice(input: 0.5, output: 2, cacheRead: 0.05, cacheWrite: 0.75)),
        ("kimi", ModelPrice(input: 0.6, output: 2.5, cacheRead: 0.06, cacheWrite: 0.9)),
        ("glm-4", ModelPrice(input: 0.1, output: 0.1, cacheRead: 0.01, cacheWrite: 0.05)),
        ("glm", ModelPrice(input: 0.1, output: 0.1, cacheRead: 0.01, cacheWrite: 0.05)),
        ("o4-mini", ModelPrice(input: 1.1, output: 4.4, cacheRead: 0.275, cacheWrite: 1.65)),
        ("o3-mini", ModelPrice(input: 1.1, output: 4.4, cacheRead: 0.55, cacheWrite: 1.65)),
        ("o1-mini", ModelPrice(input: 1.1, output: 4.4, cacheRead: 0.55, cacheWrite: 1.65)),
        ("o1-pro", ModelPrice(input: 150, output: 600, cacheRead: 0, cacheWrite: 0)),
        ("o1", ModelPrice(input: 15, output: 60, cacheRead: 7.5, cacheWrite: 15)),
        ("o3", ModelPrice(input: 2, output: 8, cacheRead: 0.5, cacheWrite: 3)),
        ("o4", ModelPrice(input: 2, output: 8, cacheRead: 0.5, cacheWrite: 3)),
    ]

    private static func longContext(_ price: ModelPrice) -> ModelPrice {
        var price = price
        price.longPromptThreshold = longContextThreshold
        price.longPromptMultiplier = 2
        price.longPromptOutputMultiplier = 1.5
        return price
    }

    /// Returns estimated cost in USD for a turn, or nil when the model is unknown.
    /// `cacheWrite` is the five-minute cache-write bucket. `cacheWrite1h` is
    /// priced at twice the input rate, which is the one-hour write price.
    /// `longPrompt` is for tokens summed over many requests, whose total says
    /// nothing about any one prompt; a single turn leaves it nil.
    static func estimate(model: String?, input: Int64, output: Int64, cacheRead: Int64, cacheWrite: Int64,
                         inputIncludesCache: Bool = false, cacheWrite1h: Int64 = 0,
                         longPrompt: Bool? = nil) -> Double? {
        guard let model = model?.lowercased(), !model.isEmpty else { return nil }
        guard let price = price(for: model) else { return nil }
        let safeInput = max(input, 0)
        let safeOutput = max(output, 0)
        let safeCacheRead = max(cacheRead, 0)
        let safeCacheWrite = max(cacheWrite, 0)
        let safeCacheWrite1h = max(cacheWrite1h, 0)
        let billableInput = inputIncludesCache ? max(safeInput - safeCacheRead, 0) : safeInput
        let isLong = longPrompt ?? (price.longPromptThreshold.map { threshold in
            let prompt = Double(billableInput) + Double(safeCacheRead) + Double(safeCacheWrite) + Double(safeCacheWrite1h)
            return prompt > Double(threshold)
        } ?? false)
        let multiplier = isLong ? price.longPromptMultiplier : 1
        let outputMultiplier = isLong ? price.longPromptOutputMultiplier ?? multiplier : 1
        return (Double(billableInput) / 1e6 * price.input
            + Double(safeCacheRead) / 1e6 * price.cacheRead
            + Double(safeCacheWrite) / 1e6 * price.cacheWrite
            + Double(safeCacheWrite1h) / 1e6 * price.input * 2) * multiplier
            + Double(safeOutput) / 1e6 * price.output * outputMultiplier
    }

    /// Longest matching pattern. Claude keeps its dated-snapshot rule so
    /// `claude-sonnet-4-9` does not inherit `claude-sonnet-4`. Every other
    /// family matches a prefix only at a `-` or `.` boundary, never as a
    /// substring (`gpt-5` must not price `gpt-5-mini`).
    static func price(for model: String) -> ModelPrice? {
        let lowered = model.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLeaf = lowered.split(separator: "/").last.map(String.init) ?? lowered
        let leaf = stripRouterSuffix(rawLeaf)
        var best: (pattern: String, length: Int, price: ModelPrice)?
        for entry in table {
            let candidate = entry.pattern.hasPrefix("claude-")
                ? leaf.replacingOccurrences(of: ".", with: "-")
                : leaf
            guard matches(candidate, pattern: entry.pattern) else { continue }
            if best == nil || entry.pattern.count > best!.length {
                best = (entry.pattern, entry.pattern.count, entry.price)
            }
        }
        // Any newer Gemini Flash variant falls back to the Flash tier rather than Pro.
        if best?.pattern == "gemini", leaf.contains("-flash") {
            return table.first { $0.pattern == "gemini-2.5-flash" }?.price ?? best?.price
        }
        return best?.price
    }

    private static func matches(_ model: String, pattern: String) -> Bool {
        guard model == pattern || model.hasPrefix(pattern) else { return false }
        if model == pattern { return true }
        let suffix = String(model.dropFirst(pattern.count))
        if pattern.hasPrefix("claude-") {
            return suffix == "-latest"
                || suffix.range(of: "^-[0-9]{8}$", options: .regularExpression) != nil
        }
        guard let boundary = suffix.first else { return true }
        return "-._:@".contains(boundary)
    }

    private static func stripRouterSuffix(_ model: String) -> String {
        var s = model
        if let dot = s.range(of: "anthropic."),
           dot.lowerBound == s.startIndex || s[s.index(before: dot.lowerBound)] == "." {
            s.removeSubrange(s.startIndex..<dot.upperBound)
        }
        if let paren = s.range(of: #"\s*\((low|medium|high|xhigh|minimal|thinking|tiered|[0-9]+[mk])\)$"#,
                               options: .regularExpression) {
            s.removeSubrange(paren)
        }
        if s.hasPrefix("claude ") {
            s = s.replacingOccurrences(of: " ", with: "-")
        }
        if let bracket = s.range(of: #"\[[0-9]+[mk]\]$"#, options: .regularExpression) {
            s.removeSubrange(bracket)
        }
        if let bedrock = s.range(of: #"-v[0-9]+:[0-9]+$"#, options: .regularExpression) {
            s.removeSubrange(bedrock)
        } else if let colon = s.range(of: #":[a-z0-9._-]+$"#, options: .regularExpression) {
            s.removeSubrange(colon)
        }
        if let vertex = s.range(of: #"@([0-9]{8}|default)$"#, options: .regularExpression) {
            s.removeSubrange(vertex)
        }
        while let modifier = s.range(of: #"-(low|medium|high|xhigh|minimal|thinking|tiered|[0-9]+[mk])$"#,
                                     options: .regularExpression) {
            s.removeSubrange(modifier)
        }
        return s
    }
}
