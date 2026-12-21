import Foundation

/// Computes per-reset-cycle token/cost breakdowns and calibrated capacity
/// estimates for subscription quota windows (5h, Weekly, etc.).
///
/// Design principles:
/// - A quota pool is shared across models; exact per-model token usage comes
///   from local `turns` inside `[resetAt - windowSeconds, resetAt)`.
/// - Underlying quota burn tracks weighted API-equivalent USD far more closely
///   than raw tokens. Pool capacity is therefore calibrated in USD per 1%
///   quota point from historical adjacent sample intervals, then converted
///   into blended tokens (at the cycle's actual mix) and per-model equivalent
///   tokens.
enum QuotaCycleEstimator {
    struct Sample: Equatable, Sendable {
        let source: String
        let windowKey: String
        let ts: Int64
        let usedPct: Double
        let resetAt: Int64?
        let windowSeconds: Int64?
    }

    struct RawModelUsage: Equatable, Sendable {
        let rawModel: String
        let tokens: Int64
        let apiCost: Double
        /// Token kinds, for pricing a shared mix. Zero when unknown.
        var input: Int64 = 0
        var output: Int64 = 0
        var cacheRead: Int64 = 0
        var cacheWrite: Int64 = 0
    }

    struct IntervalLocal: Equatable, Sendable {
        let tokens: Int64
        let apiCost: Double
    }

    struct ModelEntry: Equatable, Identifiable, Sendable {
        var id: String { displayName }
        let displayName: String
        let provider: String
        let tokens: Int64
        let apiCost: Double
        /// The raw model with the most tokens under this name; prices it.
        var priceModel: String = ""
    }

    struct ModelCapacity: Equatable, Identifiable, Sendable {
        var id: String { displayName }
        let displayName: String
        let provider: String
        let shortName: String
        let totalTokens: Int64
        let remainingTokens: Int64
    }

    struct CycleSummary: Equatable, Sendable {
        let source: String
        let windowKey: String
        let windowStart: Int64
        let windowEnd: Int64
        let usedPercent: Double
        let localTokens: Int64
        let localCost: Double
        let models: [ModelEntry]
        let estimatedPoolCost: Double?
        let estimatedTotalTokens: Int64?
        let estimatedRemainingTokens: Int64?
        let nonLocalPct: Int?
        let modelCapacities: [ModelCapacity]
        let isCalibrated: Bool

        // Reject conflicting projections for nested windows without inventing a
        // fixed ratio. The recorded usage and service percentages stand.
        func checkedAgainstShortWindow(_ short: CycleSummary?) -> CycleSummary {
            guard source == "codex", windowKey == "Weekly",
                  let short, short.source == source, short.windowKey == "5h",
                  windowStart <= short.windowStart, windowEnd >= short.windowEnd,
                  let weeklyTotal = estimatedTotalTokens, let shortTotal = short.estimatedTotalTokens,
                  weeklyTotal < shortTotal else { return self }
            return CycleSummary(source: source, windowKey: windowKey, windowStart: windowStart,
                                windowEnd: windowEnd, usedPercent: usedPercent, localTokens: localTokens,
                                localCost: localCost, models: models, estimatedPoolCost: nil,
                                estimatedTotalTokens: nil, estimatedRemainingTokens: nil, nonLocalPct: nil,
                                modelCapacities: [], isCalibrated: false)
        }

        var isRoughProjection: Bool {
            !isCalibrated && estimatedTotalTokens != nil && usedPercent < minFallbackUsedPercent
        }
    }

    /// Minimum local tokens for a sample interval to participate in calibration
    /// (filters out idle intervals where only non-local / web usage moved quota).
    static let minCalibrationTokens: Int64 = 5_000
    /// Minimum quota percentage rise in an interval to avoid 1-point integer
    /// rounding noise.
    static let minCalibrationDeltaPct: Double = 2.0
    /// Minimum total percentage points across calibration intervals before
    /// trusting historical calibration. Quotas report whole percents, so each
    /// interval can be off by up to a point; over 10 points that is 10% at worst.
    static let minTotalCalibrationPoints: Double = 10.0
    /// Without history, the total is extrapolated from the current percent, and
    /// a whole percent hides up to half a point: at 1% the true use is anywhere
    /// in 0.5–1.5%, so the total could be off by half. At 10% the error is at
    /// most 5%. Earlier weekly projections must be identified as rough.
    static let minFallbackUsedPercent: Double = 10.0
    /// Two reset timestamps within this distance belong to the same cycle.
    static let sameWindowTolerance: Int64 = 3_600
    /// Lookback for historical calibration samples.
    static let calibrationLookbackSeconds: Int64 = 30 * 86_400

    static func estimate(
        source: String,
        windowKey: String,
        usedPercent: Double,
        resetAt: Int64,
        windowSeconds: Int64,
        rawModels: [RawModelUsage],
        recentModels: [RawModelUsage] = [],
        samples: [Sample],
        intervalLocals: [IntervalLocal],
        inputIncludesCache: Bool = false
    ) -> CycleSummary {
        let clampedUsed = min(max(usedPercent, 0), 100)
        let windowStart = resetAt - windowSeconds
        let windowEnd = resetAt

        let models = mergeModels(rawModels)
        let capacitySourceModels = recentModels.isEmpty ? models : mergeModels(recentModels)

        let localTokens = models.reduce(Int64(0)) { $0 + $1.tokens }
        let localCost = models.reduce(0.0) { $0 + $1.apiCost }

        // 1. Historical cost-per-point calibration.
        // A partial cost (e.g. an older, priced model plus an unpriced
        // new model) cannot represent the cost of the current Codex mix.
        let missingPrices = source == "codex" && rawModels.contains { $0.tokens > 0 && $0.apiCost <= 0 }
        let calibrated = missingPrices ? nil : calibratePool(
            samples: samples, intervalLocals: intervalLocals, windowSeconds: windowSeconds)
        let isCalibrated = calibrated != nil

        // 2. Pool cost capacity: prefer historical calibration; fall back to
        //    current cycle when its cost and percentage are usable.
        //    The service percentage covers this cycle's local spend plus any
        //    usage elsewhere, so the pool is at least local cost / used share.
        //    A calibration below that floor is wrong: services that report
        //    usage late (Antigravity) put the rise in a later interval than
        //    the tokens that caused it, which biases calibration low.
        let spendFloor: Double? = !missingPrices && clampedUsed >= minFallbackUsedPercent && localCost > 0
            ? localCost / (clampedUsed / 100.0) : nil
        let estimatedPoolCost: Double? = {
            if let calibrated { return max(calibrated.poolCost, spendFloor ?? 0) }
            return spendFloor
        }()

        // 3. Tokens per dollar. One basis for everything: each model's own
        //    rate over the lookback (which includes this cycle). The pool's
        //    rate is those rates weighted by where this cycle's dollars went,
        //    so the headline remaining always lies between the per-model ones.
        //    Mixing bases (this cycle's blended rate for the headline, 30 days
        //    for the models) let a cache-heavy week put the headline above
        //    every model.
        let remainingFraction = max(0, 100 - clampedUsed) / 100.0
        //    Each model's rate prices the pool's own token mix (how much is
        //    cache, input, output) at that model's list price, so rows differ
        //    only by price. A model's own history would mix in habits: one
        //    used with more cache reads looked cheaper than it is.
        let mixSource = recentModels.isEmpty ? rawModels : recentModels
        let mix = mixSource.reduce(into: (input: Int64(0), output: Int64(0), cacheRead: Int64(0), cacheWrite: Int64(0))) {
            $0.input += max(0, $1.input); $0.output += max(0, $1.output)
            $0.cacheRead += max(0, $1.cacheRead); $0.cacheWrite += max(0, $1.cacheWrite)
        }
        let mixTokens = mix.input + mix.output + (inputIncludesCache ? 0 : mix.cacheRead)
        var modelRates: [(model: ModelEntry, tokensPerDollar: Double)] = []
        for model in capacitySourceModels where model.apiCost > 0 && model.tokens > 0 {
            var tpd = Double(model.tokens) / model.apiCost
            if mixTokens > 0,
               let mixCost = Pricing.estimate(model: model.priceModel, input: mix.input, output: mix.output,
                                              cacheRead: mix.cacheRead, cacheWrite: mix.cacheWrite,
                                              inputIncludesCache: inputIncludesCache, longPrompt: false),
               mixCost > 0 {
                tpd = Double(mixTokens) / mixCost
            }
            if tpd.isFinite, tpd > 0 { modelRates.append((model, tpd)) }
        }
        let poolTokensPerDollar: Double? = {
            let cycleCost = Dictionary(uniqueKeysWithValues: models.map { ($0.displayName, $0.apiCost) })
            var weighted = 0.0, weight = 0.0
            for (model, tpd) in modelRates {
                let w = cycleCost[model.displayName] ?? 0
                weighted += w * tpd; weight += w
            }
            if weight == 0 {
                // Nothing priced yet this cycle: weight by the lookback's spend.
                for (model, tpd) in modelRates {
                    weighted += model.apiCost * tpd; weight += model.apiCost
                }
            }
            if weight > 0 { return weighted / weight }
            if localCost > 0, localTokens > 0 { return Double(localTokens) / localCost }
            return calibrated?.tokensPerDollar
        }()

        var estimatedTotalTokens: Int64?
        var estimatedRemainingTokens: Int64?

        // Weekly percentages can stay small for days. Give an explicitly
        // rough projection at the observed mix from two points, never a
        // dollar price or an inferred multiplier of the five-hour limit.
        let earlyWeekly = source == "codex" && windowSeconds == 7 * 86400
            && clampedUsed >= minCalibrationDeltaPct && localTokens >= minCalibrationTokens
        if let poolCost = estimatedPoolCost, poolCost > 0 {
            if let tpd = poolTokensPerDollar, tpd.isFinite, tpd > 0,
               let remTokens = safeTokenCount(poolCost * remainingFraction * tpd),
               let totalTokens = localTokens > 0
                   ? safeAdd(localTokens, remTokens)
                   : safeTokenCount(poolCost * tpd) {
                estimatedRemainingTokens = remTokens
                estimatedTotalTokens = totalTokens
            }
        } else if localTokens > 0, clampedUsed >= minFallbackUsedPercent || earlyWeekly {
            // Use observed tokens per point, independent of API prices.
            if let total = safeTokenCount(Double(localTokens) / (clampedUsed / 100.0)) {
                estimatedTotalTokens = max(localTokens, total)
                estimatedRemainingTokens = max(0, total - localTokens)
            }
        }

        // 4. Non-local share detection (only when historically calibrated).
        var nonLocalPct: Int?
        if let calibrated, calibrated.poolCost > 0 {
            let expectedLocalPct = (localCost / calibrated.poolCost) * 100.0
            let excess = clampedUsed - expectedLocalPct
            if excess >= 5.0 {
                nonLocalPct = Int(excess.rounded())
            }
        }

        // 5. Per-model capacity: what is left if the rest of the pool goes to
        //    that model alone, and the cycle's total in that case (tokens
        //    already used plus that remainder), matching the headline's
        //    "used / total". Up to 6 most-used models, most expensive first.
        var capacities: [ModelCapacity] = []
        if let poolCost = estimatedPoolCost, poolCost > 0 {
            for (model, tpd) in modelRates.prefix(6) {
                guard let rem = safeTokenCount(poolCost * remainingFraction * tpd),
                      let total = localTokens > 0
                          ? safeAdd(localTokens, rem)
                          : safeTokenCount(poolCost * tpd) else { continue }
                capacities.append(ModelCapacity(
                    displayName: model.displayName,
                    provider: model.provider,
                    shortName: compactModelLabel(model.displayName),
                    totalTokens: total,
                    remainingTokens: rem
                ))
            }
            capacities.sort { lhs, rhs in
                if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens < rhs.totalTokens }
                return lhs.displayName < rhs.displayName
            }
        }

        // With exactly one observed model the mix projection applies
        // to that model alone. Never attribute a mixed pool to each row.
        if source == "codex", capacities.isEmpty, models.count == 1, let model = models.first,
           let total = estimatedTotalTokens, let remaining = estimatedRemainingTokens {
            capacities = [.init(displayName: model.displayName, provider: model.provider,
                                shortName: compactModelLabel(model.displayName),
                                totalTokens: total, remainingTokens: remaining)]
        }

        return CycleSummary(
            source: source,
            windowKey: windowKey,
            windowStart: windowStart,
            windowEnd: windowEnd,
            usedPercent: clampedUsed,
            localTokens: localTokens,
            localCost: localCost,
            models: models,
            estimatedPoolCost: estimatedPoolCost,
            estimatedTotalTokens: estimatedTotalTokens,
            estimatedRemainingTokens: estimatedRemainingTokens,
            nonLocalPct: nonLocalPct,
            modelCapacities: capacities,
            isCalibrated: isCalibrated
        )
    }

    private static func safeTokenCount(_ value: Double) -> Int64? {
        guard value.isFinite, value >= 0 else { return nil }
        return Int64(exactly: value.rounded())
    }

    private static func safeAdd(_ lhs: Int64, _ rhs: Int64) -> Int64? {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : sum
    }

    private static func mergeModels(_ rawModels: [RawModelUsage]) -> [ModelEntry] {
        var tokensByDisplay: [String: Int64] = [:]
        var costByDisplay: [String: Double] = [:]
        var providerByDisplay: [String: String] = [:]
        var priceModelByDisplay: [String: (model: String, tokens: Int64)] = [:]
        for row in rawModels where row.tokens > 0 || row.apiCost > 0 {
            let display = ModelName.display(row.rawModel)
            if (priceModelByDisplay[display]?.tokens ?? -1) < row.tokens {
                priceModelByDisplay[display] = (row.rawModel, row.tokens)
            }
            tokensByDisplay[display, default: 0] += max(0, row.tokens)
            costByDisplay[display, default: 0] += max(0, row.apiCost)
            let provider = ModelProvider.name(for: row.rawModel)
            if providerByDisplay[display] == nil || providerByDisplay[display] == ModelProvider.other {
                providerByDisplay[display] = provider
            }
        }
        return tokensByDisplay.keys.map { display in
            ModelEntry(
                displayName: display,
                provider: providerByDisplay[display] ?? ModelProvider.other,
                tokens: tokensByDisplay[display] ?? 0,
                apiCost: costByDisplay[display] ?? 0,
                priceModel: priceModelByDisplay[display]?.model ?? display
            )
        }.sorted { lhs, rhs in
            if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
            if lhs.apiCost != rhs.apiCost { return lhs.apiCost > rhs.apiCost }
            return lhs.displayName < rhs.displayName
        }
    }

    private struct CalibrationResult {
        let poolCost: Double
        let tokensPerDollar: Double?
    }

    private static func calibratePool(
        samples: [Sample],
        intervalLocals: [IntervalLocal],
        windowSeconds: Int64
    ) -> CalibrationResult? {
        guard samples.count > 1, intervalLocals.count == samples.count - 1 else { return nil }
        var costPerPointSamples: [Double] = []
        var totalDeltaPct: Double = 0
        var totalCalibTokens: Int64 = 0
        var totalCalibCost: Double = 0

        for i in 0..<(samples.count - 1) {
            let s0 = samples[i]
            let s1 = samples[i + 1]
            guard s1.ts > s0.ts else { continue }
            guard sameCycle(s0, s1, windowSeconds: windowSeconds) else { continue }
            let deltaPct = s1.usedPct - s0.usedPct
            guard deltaPct >= minCalibrationDeltaPct else { continue }
            let local = intervalLocals[i]
            guard local.tokens >= minCalibrationTokens, local.apiCost > 0 else { continue }

            let cpp = local.apiCost / deltaPct
            guard cpp.isFinite, cpp > 0 else { continue }
            costPerPointSamples.append(cpp)
            totalDeltaPct += deltaPct
            totalCalibTokens += local.tokens
            totalCalibCost += local.apiCost
        }

        guard !costPerPointSamples.isEmpty, totalDeltaPct >= minTotalCalibrationPoints else {
            return nil
        }
        costPerPointSamples.sort()
        let mid = costPerPointSamples.count / 2
        let medianCPP = costPerPointSamples.count % 2 == 0
            ? (costPerPointSamples[mid - 1] + costPerPointSamples[mid]) / 2.0
            : costPerPointSamples[mid]
        let tpd = totalCalibCost > 0 && totalCalibTokens > 0
            ? Double(totalCalibTokens) / totalCalibCost
            : nil
        return CalibrationResult(poolCost: medianCPP * 100.0, tokensPerDollar: tpd)
    }

    private static func sameCycle(_ a: Sample, _ b: Sample, windowSeconds: Int64) -> Bool {
        if let ra = a.resetAt, let rb = b.resetAt {
            return abs(ra - rb) <= sameWindowTolerance
        }
        return b.ts - a.ts <= windowSeconds && b.usedPct >= a.usedPct
    }

    /// Short label for the inline capacity footer ("Claude Opus 5.5" → "Opus 5.5",
    /// "Gemini 4 Neon" → "Gemini 4 Neon").
    static func compactModelLabel(_ displayName: String) -> String {
        if displayName.hasPrefix("Claude ") {
            return String(displayName.dropFirst("Claude ".count))
        }
        return displayName
    }

    /// Matches a raw model name against optional family filters (used for
    /// Antigravity model groups and Claude Opus-only windows).
    static func matchesModelFilter(_ rawModel: String, filter: [String]?) -> Bool {
        guard let filter, !filter.isEmpty else { return true }
        let lower = rawModel.lowercased()
        let displayLower = ModelName.display(rawModel).lowercased()
        let modelWords = words(lower).union(words(displayLower))
        return filter.contains { needle in
            let n = needle.lowercased()
            if lower.contains(n) || displayLower.contains(n) { return true }
            // Antigravity names pools without the version ("Gemini Helium")
            // while calls record it ("gemini-4-helium"): match by words.
            let needleWords = words(n)
            return !needleWords.isEmpty && needleWords.isSubset(of: modelWords)
        }
    }

    private static func words(_ text: String) -> Set<Substring> {
        Set(text.split { !$0.isLetter && !$0.isNumber })
    }
}

/// Which calls count toward a quota: one tool's (Claude, Codex,
/// Antigravity), or one provider's across every tool (OpenCode Go is used
/// from Hermes, OpenCode and DeepSeek Harness alike).
enum QuotaUsageScope: Equatable, Sendable {
    case tool(String)
    case provider([String])

    /// A `turns` filter with exactly one placeholder, bound to `bindValue`.
    var predicate: String {
        switch self {
        case .tool: return "tool = ?"
        case .provider: return "instr(?, '|' || lower(trim(COALESCE(provider, ''))) || '|') > 0"
        }
    }

    var bindValue: String {
        switch self {
        case .tool(let tool): return tool
        case .provider(let names): return "|" + names.map { $0.lowercased() }.joined(separator: "|") + "|"
        }
    }
}
