import XCTest
@testable import ToastMonitor

final class ModelNameTests: XCTestCase {
    /// Every distinct model id seen in a real store, with what a reader should see.
    private let table: [(raw: String, shown: String)] = [
        ("claude-opus-5-5", "Claude Opus 5.5"),
        ("claude-opus-5", "Claude Opus 5"),
        ("claude-opus-4-8", "Claude Opus 4.8"),
        ("claude-sonnet-5-5", "Claude Sonnet 5.5"),
        ("claude-sonnet-5", "Claude Sonnet 5"),
        ("claude-sonnet-4-6", "Claude Sonnet 4.6"),
        ("claude-fable-5", "Claude Fable 5"),
        ("gpt-5.6-sol", "GPT-5.6 Sol"),
        ("gpt-5.6-luna", "GPT-5.6 Luna"),
        ("gpt-5.6-terra", "GPT-5.6 Terra"),
        ("gpt-6-sol", "GPT-6 Sol"),
        ("gpt-6-luna", "GPT-6 Luna"),
        ("gpt-6-astra", "GPT-6 Astra"),
        ("gpt-6.1-sol", "GPT-6.1 Sol"),
        ("codex-auto-review", "Codex Auto Review"),
        ("deepseek-v4-flash", "DeepSeek V4 Flash"),
        ("deepseek/deepseek-v4-flash", "DeepSeek V4 Flash"),
        ("deepseek/deepseek-v4.1-flash", "DeepSeek V4.1 Flash"),
        ("deepseek/deepseek-v4-flash-0731", "DeepSeek V4 Flash 0731"),
        ("deepseek-v4-flash-vision-exp", "DeepSeek V4 Flash Vision Exp"),
        ("deepseek-v4-pro", "DeepSeek V4 Pro"),
        ("deepseek-flash", "DeepSeek V4.1 Flash"),
        ("glm-5.3-flash", "GLM 5.3 Flash"),
        ("z-ai/glm-5.3-flash", "GLM 5.3 Flash"),
        ("local/Qwen4-35B-A3B-Unbound-IQ4_XS-00001-of-00002", "Qwen 4 35B A3B"),
        ("local/Qwen4-35B-A3B-Unbound-IQ3_XXS-00001-of-00002", "Qwen 4 35B A3B"),
        ("Qwen3.6-35B-A3B-ConfigI-MLX", "Qwen 3.6 35B A3B"),
        ("deepseek-r1-distill-qwen-1.5b", "DeepSeek R1 Distill Qwen 1.5B"),
        ("zai-org/GLM-5.3", "GLM 5.3"),
        ("grok-4.7", "Grok 4.7"),
        ("grok-4.6", "Grok 4.6"),
        ("mimo-v2.5", "MiMo V2.5"),
        ("xiaomi/mimo-v2.5", "MiMo V2.5"),
        ("minimax-m3", "MiniMax M3"),
        ("qwen3.7-plus", "Qwen 3.7 Plus"),
        ("qwen/qwen3.7-flash", "Qwen 3.7 Flash"),
        ("hermes-agent", "Hermes Agent"),
        ("ox-alpha-free", "Ox Alpha Free"),
        // Shapes the rules do not know stay as they were.
        ("hy3", "hy3"),
    ]

    func testEveryKnownModelReadsWell() {
        for (raw, shown) in table {
            XCTAssertEqual(ModelName.display(raw), shown, "raw id: \(raw)")
        }
    }

    func testDifferentSpellingsOfOneModelShareADisplayName() {
        XCTAssertEqual(ModelName.display("deepseek-v4-flash"), ModelName.display("deepseek/deepseek-v4-flash"))
        for alias in [
            "deepseek-flash",
            "deepseek/deepseek-flash",
            "deepseek_flash",
            "deepseek flash",
            "deepseek-v4.1-flash",
            "deepseek-v4-1-flash",
            "deepseek/deepseek-v4.1-flash",
            "deepseek-flash-thinking",
        ] {
            XCTAssertEqual(ModelName.display(alias), "DeepSeek V4.1 Flash", "alias: \(alias)")
        }
        XCTAssertEqual(ModelName.display("glm-5.3-flash"), ModelName.display("z-ai/glm-5.3-flash"))
        XCTAssertEqual(ModelName.display("mimo-v2.5"), ModelName.display("xiaomi/mimo-v2.5"))
    }

    func testDifferentModelsNeverShareOne() {
        let shown = [
            "claude-sonnet-5", "claude-sonnet-5-5", "gpt-5.6-sol", "gpt-6-sol", "gpt-6.1-sol",
            "deepseek-v4-flash", "deepseek-v4.1-flash", "deepseek-v4-flash-0731",
        ].map(ModelName.display)
        XCTAssertEqual(Set(shown).count, shown.count)
    }

    func testSnapshotDateIsDropped() {
        XCTAssertEqual(ModelName.display("claude-sonnet-4-5-20250929"), "Claude Sonnet 4.5")
    }

    func testOlderClaudeOrderPutsVersionFirst() {
        XCTAssertEqual(ModelName.display("claude-3-5-sonnet-20241022"), "Claude Sonnet 3.5")
    }

    func testEmptyAndOddInputDoNotCrash() {
        XCTAssertEqual(ModelName.display(""), "")
        XCTAssertEqual(ModelName.display("  "), "")
        XCTAssertEqual(ModelName.display("/"), "/")
        XCTAssertEqual(ModelName.display("-"), "-")
    }

    func testEffortTierAndContextSuffixesMergeIntoSameModel() {
        for spelling in [
            "claude-opus-5-5",
            "claude-opus-5-5-medium",
            "claude-opus-5-5-low",
            "claude-opus-5-5-high",
            "claude-opus-5-5-thinking",
            "Claude Opus 5.5 (Medium)",
        ] {
            XCTAssertEqual(ModelName.display(spelling), "Claude Opus 5.5", "spelling: \(spelling)")
        }
        XCTAssertEqual(ModelName.display("gemini-4-hydrogen"), "Gemini Hydrogen")
        XCTAssertEqual(ModelName.display("gemini-4-hydrogen-tiered-high"), "Gemini Hydrogen")
        // Since Helium (Dec 2026) Google names element models without the
        // generation; older tier names keep their version.
        XCTAssertEqual(ModelName.display("gemini-4-helium"), "Gemini Helium")
        XCTAssertEqual(ModelName.display("gemini-4-neon"), "Gemini Neon")
        XCTAssertEqual(ModelName.display("gemini-4-argon-trial"), "Gemini Argon Trial")
        XCTAssertEqual(ModelName.display("gemini-2.5-pro"), "Gemini 2.5 Pro")
        XCTAssertEqual(ModelName.display("gemini-3-flash"), "Gemini 3 Flash")
        XCTAssertEqual(ModelName.display("gpt-6-luna"), "GPT-6 Luna")
        XCTAssertEqual(ModelName.display("gpt-6-luna-900k"), "GPT-6 Luna")
        // "max" is a model tier name and must stay distinct.
        XCTAssertEqual(ModelName.display("qwen3.7-max"), "Qwen 3.7 Max")
    }
}

final class AnalysisCSVTests: XCTestCase {
    func testCSVKeepsEveryRawIdWhileTheScreenMergesThem() {
        let aggs: [(day: Int64, model: String, input: Int64, output: Int64, cacheRead: Int64, cost: Double, count: Int64, totalTokens: Int64, cacheWrite: Int64)] = [
            (1, "deepseek-v4-flash", 100, 50, 850, 0.5, 4, 1000, 0),
            (2, "deepseek-v4-flash", 10, 5, 85, 0.05, 1, 100, 0),
            (1, "deepseek/deepseek-v4-flash", 20, 10, 170, 0.1, 2, 200, 0),
            (1, "claude-opus-5-5", 300, 100, 600, 3, 6, 1000, 0),
        ]
        let rows = AnalysisCSVRow.perModelID(aggs)
        // Three ids, three rows; the two deepseek spellings are not merged.
        XCTAssertEqual(rows.map(\.name), ["deepseek-v4-flash", "claude-opus-5-5", "deepseek/deepseek-v4-flash"])
        XCTAssertEqual(rows.map(\.tokens), [1100, 1000, 200])
        XCTAssertEqual(rows[0].calls, 5)
        XCTAssertEqual(rows[0].cost, 0.55, accuracy: 1e-9)
        XCTAssertEqual(rows.map(\.ratio).reduce(0, +), 1, accuracy: 1e-9)
    }

    func testEmptyInputGivesNoRows() {
        XCTAssertEqual(AnalysisCSVRow.perModelID([]), [])
    }
    @MainActor
    func testCSVTextNeutralizesFormulaPrefixesAndPreservesEscaping() {
        XCTAssertEqual(UsageAnalysisView.csvField("=1+1"), "'=1+1")
        XCTAssertEqual(UsageAnalysisView.csvField("-gpt"), "'-gpt")
        XCTAssertEqual(UsageAnalysisView.csvField("  +formula"), "'  +formula")
        XCTAssertEqual(UsageAnalysisView.csvField("@SUM(A1)"), "'@SUM(A1)")
        XCTAssertEqual(UsageAnalysisView.csvField("\tlabel"), "'\tlabel")
        XCTAssertEqual(UsageAnalysisView.csvField("\rlabel"), "\"'\rlabel\"")
        XCTAssertEqual(UsageAnalysisView.csvField("claude-sonnet"), "claude-sonnet")
        XCTAssertEqual(UsageAnalysisView.csvField("a,\"b\""), "\"a,\"\"b\"\"\"")
        XCTAssertEqual(UsageAnalysisView.csvField("-1.250000", text: false), "-1.250000")
    }

}
