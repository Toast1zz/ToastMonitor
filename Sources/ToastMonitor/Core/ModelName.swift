import Foundation

/// Reader-friendly model names for display ("claude-opus-5-5" → "Claude Opus 5.5").
///
/// Display only: the raw id stays in the database, where pricing and
/// aggregation depend on it. Different raw ids that read the same ("deepseek-v4-flash"
/// and "deepseek/deepseek-v4-flash") share one display name, so a screen that
/// groups by `display` shows them as one row.
///
/// Names that do not fit the rules come back as they were (minus a provider
/// prefix). A wrong version number would mislead more than an unpolished id.
enum ModelName {
    /// Known brands: lowercase id word → display word. A brand may be glued
    /// to its version ("qwen3.7"); `hyphenated` brands join it with a dash
    /// ("GPT-5.6").
    private static let brands: [String: (display: String, hyphenated: Bool)] = [
        "gpt": ("GPT", true),
        "glm": ("GLM", false),
        "qwen": ("Qwen", false),
        "grok": ("Grok", false),
        "gemini": ("Gemini", false),
        "mimo": ("MiMo", false),
        "minimax": ("MiniMax", false),
        "deepseek": ("DeepSeek", false),
    ]
    /// Chemical elements, the codenames Gemini models go by since Gemini 4.
    private static let geminiElements: Set<String> = [
        "hydrogen", "helium", "lithium", "beryllium", "boron", "carbon", "nitrogen", "oxygen",
        "fluorine", "neon", "sodium", "magnesium", "aluminum", "aluminium", "silicon", "phosphorus",
        "sulfur", "chlorine", "argon", "potassium", "calcium", "titanium", "iron", "cobalt",
        "nickel", "copper", "zinc", "krypton", "xenon", "silver", "gold", "platinum",
    ]
    private static let claudeFamilies: Set<String> = ["opus", "sonnet", "haiku", "fable", "mythos"]
    /// Reasoning effort, tier, and context-window modifiers appended by some
    /// tools ("claude-opus-5-5-medium", "gemini-4-hydrogen-tiered-high",
    /// "gpt-6-luna-900k") that refer to the same underlying model. `"max"` is
    /// deliberately excluded because it names distinct model tiers ("Qwen Max").
    private static let trailingModifiers: Set<String> = [
        "low", "medium", "high", "xhigh", "minimal", "thinking", "tiered",
    ]
    /// Unversioned provider aliases that currently point to a specific release.
    /// Merging here unifies every screen that groups by `display` (Popover,
    /// Overview, Analysis, Performance, QuotaCycleEstimator) while keeping the
    /// raw model id untouched in SQLite and CSV exports.
    private static let aliases: [String: String] = [
        "DeepSeek Flash": "DeepSeek V4.1 Flash",
    ]

    static func display(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // "deepseek/deepseek-v4-flash", "z-ai/glm-5.3-flash": the part after
        // the last slash is the model.
        var id = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
        guard !id.isEmpty else { return trimmed }

        if let dot = id.range(of: "anthropic.", options: [.caseInsensitive]),
           dot.lowerBound == id.startIndex || id[id.index(before: dot.lowerBound)] == "." {
            id.removeSubrange(id.startIndex..<dot.upperBound)
        }
        if let bracket = id.range(of: #"\[[0-9]+[mk]\]$"#, options: [.regularExpression, .caseInsensitive]) {
            id.removeSubrange(bracket)
        }
        if let bedrock = id.range(of: #"-v[0-9]+:[0-9]+$"#, options: .regularExpression) {
            id.removeSubrange(bedrock)
        }
        if let vertex = id.range(of: #"@([0-9]{8}|default)$"#, options: [.regularExpression, .caseInsensitive]) {
            id.removeSubrange(vertex)
        }

        let base = stripParenthesizedModifier(id)
        var tokens = base.lowercased()
            .split(whereSeparator: { "-_: ".contains($0) })
            .map(String.init)
        // A trailing snapshot date ("-20250929") says nothing a reader needs.
        if let last = tokens.last, tokens.count > 1, last.count == 8, last.allSatisfy(\.isNumber) {
            tokens.removeLast()
        }
        // Strip trailing reasoning/tier/context-window modifiers so identical
        // models across sources merge under one display name.
        while tokens.count > 1, let last = tokens.last,
              trailingModifiers.contains(last) || isContextWindow(last) {
            tokens.removeLast()
        }
        guard !tokens.isEmpty else { return id }
        // Local weights ("Qwen4-35B-A3B-Unbound-IQ4_XS-00001-of-00002"): the
        // parameter count ends the official name; fine-tune, quantization and
        // shard words after it are not part of the model's name.
        if let first = tokens.indices.dropFirst().first(where: { isParameterCount(tokens[$0]) }) {
            var end = first
            while end + 1 < tokens.count, isParameterCount(tokens[end + 1]) { end += 1 }
            tokens.removeSubrange((end + 1)...)
        }

        // "qwen3.7-plus": split the glued version off a known brand.
        if let glued = splitBrand(tokens[0]) {
            tokens.replaceSubrange(0...0, with: glued)
        }

        if tokens[0] == "claude", let name = claude(Array(tokens.dropFirst())) { return name }

        var words: [String] = []
        var versionRun = ""          // "5" then "5" → "5.5"
        func flushVersion() {
            if !versionRun.isEmpty { words.append(versionRun); versionRun = "" }
        }
        for token in tokens {
            if isVersion(token) {
                if token.first?.isNumber == true, versionRun.hasSuffix(where: \.isNumber) {
                    // Consecutive plain numbers are one dotted version.
                    if token.contains(".") || versionRun.contains(".") {
                        flushVersion(); versionRun = token
                    } else {
                        versionRun += "." + token
                    }
                } else {
                    flushVersion()
                    versionRun = token.first?.isLetter == true ? token.prefix(1).uppercased() + token.dropFirst() : token
                }
            } else if isParameterCount(token) {
                flushVersion()
                words.append(token.uppercased())
            } else if token.allSatisfy(\.isLetter) {
                flushVersion()
                words.append(brands[token]?.display ?? token.prefix(1).uppercased() + token.dropFirst())
            } else {
                return id   // shape we do not know: keep it as it was
            }
        }
        flushVersion()

        // "GPT-5.6 Sol": a hyphenated brand sits against its version.
        if let brand = brands[tokens[0]], brand.hyphenated, words.count > 1, words[1].first?.isNumber == true {
            words.replaceSubrange(0...1, with: [words[0] + "-" + words[1]])
        }
        // Google names element models without the generation ("Gemini
        // Helium", not "Gemini 4 Helium"), though the API id keeps it.
        if words.count > 2, words[0] == "Gemini", words[1].first?.isNumber == true,
           geminiElements.contains(words[2].lowercased()) {
            words.remove(at: 1)
        }
        let formatted = words.joined(separator: " ")
        return aliases[formatted] ?? formatted
    }

    /// "Claude Opus 5.5" from the tokens after "claude" (family and version in any
    /// order: "opus-5-5", or the older "3-5-sonnet"). Nil when no family.
    private static func claude(_ tokens: [String]) -> String? {
        guard let family = tokens.first(where: { claudeFamilies.contains($0) }) else { return nil }
        var version = ""
        var extras: [String] = []
        for token in tokens where token != family {
            if token.first?.isNumber == true, token.last?.isNumber == true,
               token.allSatisfy({ $0.isNumber || $0 == "." }) {
                version += version.isEmpty ? token : "." + token
            } else if token.allSatisfy(\.isLetter) {
                extras.append(token.prefix(1).uppercased() + token.dropFirst())
            } else {
                return nil
            }
        }
        let name = family.prefix(1).uppercased() + family.dropFirst()
        return (["Claude", name] + (version.isEmpty ? [] : [version]) + extras).joined(separator: " ")
    }

    /// "qwen3.7" → ["qwen", "3.7"] for a known brand; nil otherwise.
    private static func splitBrand(_ token: String) -> [String]? {
        let letters = token.prefix(while: \.isLetter)
        let rest = token.dropFirst(letters.count)
        guard !rest.isEmpty, rest.first?.isNumber == true, brands[String(letters)] != nil else { return nil }
        return [String(letters), String(rest)]
    }

    /// "5.6", "6", "v4.1", "m3": digits with at most one letter in front.
    private static func isVersion(_ token: String) -> Bool {
        var body = Substring(token)
        if body.first?.isLetter == true { body = body.dropFirst() }
        guard let first = body.first, first.isNumber else { return false }
        return body.allSatisfy { $0.isNumber || $0 == "." } && !body.hasSuffix(".")
    }

    /// Strips a trailing `" (<modifier>)"` such as `"Claude Opus 5.5 (Medium)"`.
    private static func stripParenthesizedModifier(_ id: String) -> String {
        guard id.hasSuffix(")"), let open = id.lastIndex(of: "(") else { return id }
        let inner = id[id.index(after: open)..<id.index(before: id.endIndex)]
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        guard trailingModifiers.contains(inner) || isContextWindow(inner) else { return id }
        let prefix = id[..<open].trimmingCharacters(in: .whitespaces)
        return prefix.isEmpty ? id : prefix
    }

    /// Parameter counts such as `"35b"`, `"1.5b"` or the active-expert `"a3b"`.
    private static func isParameterCount(_ token: String) -> Bool {
        token.range(of: #"^a?[0-9]+(\.[0-9]+)?b$"#, options: .regularExpression) != nil
    }

    /// Context-window size suffixes such as `"900k"`, `"200k"`, or `"1m"`.
    private static func isContextWindow(_ token: String) -> Bool {
        guard token.count >= 2, let unit = token.last, unit == "k" || unit == "m" else { return false }
        return token.dropLast().allSatisfy { $0.isASCII && $0.isNumber }
    }
}

private extension String {
    func hasSuffix(where predicate: (Character) -> Bool) -> Bool {
        last.map(predicate) ?? false
    }
}
