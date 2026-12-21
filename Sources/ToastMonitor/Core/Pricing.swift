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
    /// Higher rates when one request's prompt is over a size.
    var longPrompt: Pricing.LongPromptTier? = nil
}

enum Pricing {
    /// Labels the table that priced a row. Bumping it does not touch stored
    /// costs: a price change applies to new usage, and history keeps what it
    /// was priced at. Only `corrections` below are ever repriced.
    static let version = "2026-12-22"
    /// Models whose table entry was wrong, not merely repriced by the vendor,
    /// and the version that fixed it. Rows priced before that version hold an
    /// error rather than history and are priced again once.
    static let corrections: [(pattern: String, fixedIn: String)] =
        ["%sonnet-5-5%", "%sonnet-5.5%", "%haiku-5-5%", "%haiku-5.5%",
         "%gpt-5.6%", "%gpt-5.5%", "%gpt-5.4-mini%", "%gpt-5.4-nano%",
         "%gpt-5.4-pro%", "%gpt-5.2%", "%gpt-5-pro%", "%gpt-5.3-codex%",
         "%gpt-4.1-mini%", "%gemini-4-%"].map { ($0, "2026-12-11") }
        // Priced as a generic or older relative.
        + ["%gemini%helium%", "%gemini-3%", "%gemini-2.5-pro%", "%gemini-2.5-flash-lite%",
           "%grok-4.%", "%glm-%", "%deepseek-v4-pro%"].map { ($0, "2026-12-22") }
    static let correctionRevision = corrections.map(\.fixedIn).max() ?? version

    /// Prompt sizes above which a request pays a model's long rate, and the
    /// models that have one. The table below and the SQL that marks stored
    /// rows both read this, so a new model is added in one place.
    struct LongPromptTier {
        let threshold: Int64
        let input: Double
        let output: Double
        /// SQL LIKE patterns of model ids. `likePattern` lets any separator match.
        let models: [String]
        var except: [String] = []
    }
    /// A prompt counts input, cache reads and writes.
    static let haikuLongPrompt = LongPromptTier(threshold: 100_000, input: 5, output: 5,
                                                models: ["%haiku-5.5%"])
    static let gptLongContext = LongPromptTier(
        threshold: 272_000, input: 2, output: 1.5,
        models: ["%gpt-6.3-astra%", "%gpt-6.2-astra%", "%gpt-6.2-sol%", "%gpt-6.1-sol%", "%gpt-6.1-terra%",
                 "%gpt-6-astra%", "%gpt-6-sol%", "%gpt-6-luna%", "%gpt-5.6%", "%gpt-5.5%", "%gpt-5.4%"],
        except: ["%mini%", "%nano%", "%cyber%"])
    /// xAI charges from 200k tokens on, Google above 200k.
    static let grokLongPrompt = LongPromptTier(threshold: 199_999, input: 2, output: 2, models: ["%grok-4.%"])
    static func likePattern(_ pattern: String) -> String {
        String(pattern.map { "-. ".contains($0) ? "_" : $0 })
    }
    static let longPromptTiers = [haikuLongPrompt, gptLongContext, grokLongPrompt]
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
        ("claude-opus-5-6", ModelPrice(input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5)),
        ("claude-opus-5-5", ModelPrice(input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5)),
        ("claude-opus-5", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25)),
        ("claude-opus-4-8", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25)),
        ("claude-opus-4-7", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25)),
        ("claude-opus-4-6", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25)),
        ("claude-opus-4-5", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25)),
        ("claude-opus-4-1", ModelPrice(input: 15, output: 75, cacheRead: 1.5, cacheWrite: 18.75)),
        ("claude-opus-4", ModelPrice(input: 15, output: 75, cacheRead: 1.5, cacheWrite: 18.75)),
        ("claude-sonnet-5-6", ModelPrice(input: 2, output: 10, cacheRead: 0.1, cacheWrite: 2.5)),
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
                                        longPrompt: haikuLongPrompt)),
        ("claude-haiku-4-5", ModelPrice(input: 1, output: 5, cacheRead: 0.1, cacheWrite: 1.25)),
        // Short-context list prices. The cache-write column is the 30-minute
        // write; 12-hour writes are not modeled. Over 272k input tokens these
        // cost 2× input and cache, 1.5× output. OpenAI does not say whether the
        // whole request pays that, so charging all of it is an estimate.
        // https://developers.openai.com/api/docs/pricing
        ("gpt-6.3-astra", longContext(ModelPrice(input: 8, output: 40, cacheRead: 0.40, cacheWrite: 10))),
        ("gpt-6.2-astra", longContext(ModelPrice(input: 8, output: 40, cacheRead: 0.40, cacheWrite: 10))),
        ("gpt-6.2-sol", longContext(ModelPrice(input: 2, output: 10, cacheRead: 0.10, cacheWrite: 2.50))),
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
        // Back at list price: the $4/$20 promotion ran from August 21 to
        // November 21, 2026. Rows priced during it keep their cost.
        ("gpt-5.6-sol", longContext(ModelPrice(input: 5, output: 30, cacheRead: 0.50, cacheWrite: 6.25))),
        ("gpt-5.6-terra", longContext(ModelPrice(input: 2, output: 12, cacheRead: 0.20, cacheWrite: 2.50))),
        ("gpt-5.6-luna", longContext(ModelPrice(input: 0.20, output: 1.20, cacheRead: 0.02, cacheWrite: 0.25))),
        ("gpt-5.6", longContext(ModelPrice(input: 5, output: 30, cacheRead: 0.50, cacheWrite: 6.25))),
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
        // `deepseek-flash` and the retired `deepseek-v4-flash` are both served
        // and billed as V4.1 Flash.
        // shortcut: off-peak rates; peak hours (UTC 01-04 and 06-10 on Chinese
        // workdays) cost twice as much and would need the call time here.
        // https://api-docs.deepseek.com/quick_start/pricing
        ("deepseek-v4.1-flash", ModelPrice(input: 0.15, output: 0.60, cacheRead: 0.003, cacheWrite: 0.15)),
        ("deepseek-v4-flash", ModelPrice(input: 0.15, output: 0.60, cacheRead: 0.003, cacheWrite: 0.15)),
        ("deepseek-flash", ModelPrice(input: 0.15, output: 0.60, cacheRead: 0.003, cacheWrite: 0.15)),
        ("deepseek-v4-pro", ModelPrice(input: 0.66, output: 1.98, cacheRead: 0.022, cacheWrite: 0.66)),
        ("deepseek-v4", ModelPrice(input: 0.28, output: 0.42, cacheRead: 0.028, cacheWrite: 0.28)),
        ("deepseek-chat", ModelPrice(input: 0.28, output: 0.42, cacheRead: 0.028, cacheWrite: 0.28)),
        ("deepseek-r1", ModelPrice(input: 0.55, output: 2.19, cacheRead: 0.055, cacheWrite: 0.55)),
        ("deepseek-reasoner", ModelPrice(input: 0.56, output: 1.68, cacheRead: 0.056, cacheWrite: 0.56)),
        ("deepseek", ModelPrice(input: 0.28, output: 0.42, cacheRead: 0.028, cacheWrite: 0.28)),
        // Others
        // Gemini: AI Studio standard paid tier. There is no separate write
        // charge, so cache writes cost plain input. No generic "gemini" entry:
        // a guessed rate is stored as history, while an unknown model is
        // priced as soon as the table learns it.
        // https://ai.google.dev/gemini-api/docs/pricing
        // Argon routes to Carbon at Carbon rates after 2026-12-15.
        ("gemini-4-carbon", ModelPrice(input: 4, output: 20, cacheRead: 0.20, cacheWrite: 4)),
        ("gemini-4-argon", ModelPrice(input: 4, output: 20, cacheRead: 0.20, cacheWrite: 4)),
        ("gemini-4-neon", ModelPrice(input: 3, output: 15, cacheRead: 0.15, cacheWrite: 3)),
        ("gemini-4-hydrogen", ModelPrice(input: 1.5, output: 7.5, cacheRead: 0.075, cacheWrite: 1.5)),
        // The API id has no generation; Antigravity records one.
        ("gemini-helium", ModelPrice(input: 1.5, output: 7.5, cacheRead: 0.075, cacheWrite: 1.5)),
        ("gemini-4-helium", ModelPrice(input: 1.5, output: 7.5, cacheRead: 0.075, cacheWrite: 1.5)),
        // List price; half of it until December 31, 2026.
        ("gemini-3.8-flash", ModelPrice(input: 1.5, output: 7.5, cacheRead: 0.15, cacheWrite: 1.5)),
        ("gemini-3.7-flash", ModelPrice(input: 1.5, output: 7.5, cacheRead: 0.15, cacheWrite: 1.5)),
        ("gemini-3.6-flash", ModelPrice(input: 1.5, output: 7.5, cacheRead: 0.15, cacheWrite: 1.5)),
        ("gemini-3.5-flash-lite", ModelPrice(input: 0.3, output: 2.5, cacheRead: 0.03, cacheWrite: 0.3)),
        ("gemini-3.5-flash", ModelPrice(input: 1.5, output: 9, cacheRead: 0.15, cacheWrite: 1.5)),
        ("gemini-3.1-flash-lite", ModelPrice(input: 0.25, output: 1.5, cacheRead: 0.025, cacheWrite: 0.25)),
        ("gemini-3.1-pro", ModelPrice(input: 2, output: 12, cacheRead: 0.20, cacheWrite: 2)),
        ("gemini-3-pro", ModelPrice(input: 2, output: 12, cacheRead: 0.20, cacheWrite: 2)),
        ("gemini-3-flash", ModelPrice(input: 0.5, output: 3, cacheRead: 0.05, cacheWrite: 0.5)),
        ("gemini-2.5-flash-lite", ModelPrice(input: 0.1, output: 0.4, cacheRead: 0.01, cacheWrite: 0.1)),
        ("gemini-2.5-flash", ModelPrice(input: 0.3, output: 2.5, cacheRead: 0.03, cacheWrite: 0.3)),
        ("gemini-2.5-pro", ModelPrice(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite: 1.25)),
        ("gemini-2.0-flash", ModelPrice(input: 0.1, output: 0.4, cacheRead: 0.025, cacheWrite: 0.1)),
        // https://docs.x.ai/docs/models
        ("grok-4.7", grok(input: 2, output: 6, cacheRead: 0.50)),
        ("grok-4.6", grok(input: 2, output: 6, cacheRead: 0.50)),
        ("grok-4.5", grok(input: 2, output: 6, cacheRead: 0.30)),
        ("grok-4.3", grok(input: 1.25, output: 2.5, cacheRead: 0.20)),
        ("grok-4.20", grok(input: 1.25, output: 2.5, cacheRead: 0.20)),
        ("grok-4-fast", ModelPrice(input: 0.2, output: 0.5, cacheRead: 0.05, cacheWrite: 0.2)),
        ("grok-code-fast", ModelPrice(input: 0.2, output: 1.5, cacheRead: 0.02, cacheWrite: 0.2)),
        ("grok-3-mini", ModelPrice(input: 0.3, output: 0.5, cacheRead: 0.075, cacheWrite: 0.3)),
        ("grok-3", ModelPrice(input: 3, output: 15, cacheRead: 0.75, cacheWrite: 3)),
        // https://platform.minimax.io/docs/guides/pricing-paygo
        ("minimax-m4", ModelPrice(input: 0.8, output: 3.1, cacheRead: 0.05, cacheWrite: 0.8)),
        ("minimax-m3.1-flash", ModelPrice(input: 0.15, output: 0.6, cacheRead: 0.015, cacheWrite: 0.15)),
        ("minimax-m3", ModelPrice(input: 0.3, output: 1.2, cacheRead: 0.06, cacheWrite: 0.3)),
        ("minimax-m1", ModelPrice(input: 0.4, output: 2.2, cacheRead: 0.04, cacheWrite: 0.4)),
        ("minimax", ModelPrice(input: 0.3, output: 1.2, cacheRead: 0.03, cacheWrite: 0.375)),
        ("mimo", ModelPrice(input: 0.1, output: 0.3, cacheRead: 0.01, cacheWrite: 0.1)),
        ("codex-mini", ModelPrice(input: 1.5, output: 6, cacheRead: 0.375, cacheWrite: 1.5)),
        ("qwen3", ModelPrice(input: 0.5, output: 2, cacheRead: 0.05, cacheWrite: 0.75)),
        ("qwen", ModelPrice(input: 0.5, output: 2, cacheRead: 0.05, cacheWrite: 0.75)),
        ("kimi", ModelPrice(input: 0.6, output: 2.5, cacheRead: 0.06, cacheWrite: 0.9)),
        // Cache storage is free for now, so a write costs plain input.
        // https://docs.z.ai/guides/overview/pricing
        ("glm-5.4", ModelPrice(input: 1.4, output: 4.4, cacheRead: 0.26, cacheWrite: 1.4)),
        ("glm-5.3-flashx", ModelPrice(input: 0.37, output: 1.25, cacheRead: 0.075, cacheWrite: 0.37)),
        ("glm-5.3-flash", ModelPrice(input: 0.15, output: 0.5, cacheRead: 0.03, cacheWrite: 0.15)),
        ("glm-5.3", ModelPrice(input: 1.4, output: 4.4, cacheRead: 0.26, cacheWrite: 1.4)),
        ("glm-5.2", ModelPrice(input: 1.4, output: 4.4, cacheRead: 0.26, cacheWrite: 1.4)),
        ("glm-5.1", ModelPrice(input: 1.4, output: 4.4, cacheRead: 0.26, cacheWrite: 1.4)),
        ("glm-5", ModelPrice(input: 1, output: 3.2, cacheRead: 0.2, cacheWrite: 1)),
        ("glm-4.7", ModelPrice(input: 0.6, output: 2.2, cacheRead: 0.11, cacheWrite: 0.6)),
        ("glm-4.6", ModelPrice(input: 0.6, output: 2.2, cacheRead: 0.11, cacheWrite: 0.6)),
        ("glm-4.5-air", ModelPrice(input: 0.2, output: 1.1, cacheRead: 0.03, cacheWrite: 0.2)),
        ("glm-4.5", ModelPrice(input: 0.6, output: 2.2, cacheRead: 0.11, cacheWrite: 0.6)),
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
        price.longPrompt = gptLongContext
        return price
    }

    private static func grok(input: Double, output: Double, cacheRead: Double) -> ModelPrice {
        ModelPrice(input: input, output: output, cacheRead: cacheRead, cacheWrite: input, longPrompt: grokLongPrompt)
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
        let prompt = Double(billableInput) + Double(safeCacheRead) + Double(safeCacheWrite) + Double(safeCacheWrite1h)
        let long = price.longPrompt.flatMap { longPrompt ?? (prompt > Double($0.threshold)) ? $0 : nil }
        let multiplier = long?.input ?? 1
        let outputMultiplier = long?.output ?? 1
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
        let candidate = dashed(leaf)
        for entry in dashedTable {
            guard matches(candidate, pattern: entry.pattern) else { continue }
            if best == nil || entry.pattern.count > best!.length {
                best = (entry.pattern, entry.pattern.count, entry.price)
            }
        }
        return best?.price
    }

    /// Tools write the same id as `glm-4.6`, `glm_4.6` or `glm-4-6`.
    private static func dashed(_ id: String) -> String {
        id.replacingOccurrences(of: ".", with: "-").replacingOccurrences(of: "_", with: "-")
    }
    private static let dashedTable = table.map { (pattern: dashed($0.pattern), price: $0.price) }

    private static func matches(_ model: String, pattern: String) -> Bool {
        guard model == pattern || model.hasPrefix(pattern) else { return false }
        if model == pattern { return true }
        let suffix = String(model.dropFirst(pattern.count))
        if pattern.hasPrefix("claude-") {
            return suffix == "-latest"
                || suffix.range(of: "^-[0-9]{8}$", options: .regularExpression) != nil
        }
        guard let boundary = suffix.first else { return true }
        return "-:@".contains(boundary)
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
