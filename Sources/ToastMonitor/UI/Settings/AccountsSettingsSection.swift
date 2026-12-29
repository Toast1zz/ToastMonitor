
import SwiftUI
@MainActor
final class CodexBillingModeCoordinator {
    static let shared = CodexBillingModeCoordinator()
    private let database: Database
    private let queries: UsageQueryService
    private let queue: DispatchQueue
    private let onCommitted: @MainActor () -> Void
    private var generation: UInt64 = 0
    private var latestSelection: String?

    init(database: Database = .shared, queries: UsageQueryService = .shared,
         queue: DispatchQueue = DispatchQueue(label: "toastmonitor.codex-billing-setting", qos: .userInitiated),
         onCommitted: @escaping @MainActor () -> Void = { AppState.shared.refresh() }) {
        self.database = database
        self.queries = queries
        self.queue = queue
        self.onCommitted = onCommitted
    }

    func reloadFromDatabase() {
        generation &+= 1
        latestSelection = database.setting("codex_billing_mode") ?? "api"
    }

    @discardableResult
    func set(_ value: String, restoreSelection: @escaping @MainActor @Sendable (String) -> Void,
             completion: @escaping @MainActor @Sendable () -> Void = {}) -> Bool {
        let previousSelection = latestSelection ?? (database.setting("codex_billing_mode") ?? "api")
        guard value != previousSelection else { return false }
        latestSelection = value
        generation &+= 1
        let requestGeneration = generation
        let database = self.database
        queue.async { [weak self] in
            let saved = database.setSetting("codex_billing_mode", value)
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard saved else {
                    if self.generation == requestGeneration {
                        let persisted = database.setting("codex_billing_mode") ?? "api"
                        self.latestSelection = persisted
                        restoreSelection(persisted)
                    }
                    completion()
                    return
                }
                self.queries.invalidateBillingModeCaches {
                    self.onCommitted()
                    completion()
                }
            }
        }
        return true
    }
}

/// The trailing text of an account's row; red when it needs attention.
private struct AccountStatus {
    let text: String
    let failed: Bool

    init(_ text: String, failed: Bool = false) {
        self.text = text
        self.failed = failed
    }

    static let error = AccountStatus("Error", failed: true)
}

/// Which quota/balance accounts show a row in the popover. One store behind
/// both Settings › Appearance and Settings › Accounts, so the two
/// lists always agree.
enum PopoverAccountRows {
    static let accounts: [(key: String, title: String)] = [
        ("claude", "Claude"), ("go", "OpenCode Go"), ("codex", "Codex"),
        ("cc", "Command Code"), ("grok", "Grok"), ("antigravity", "Antigravity"),
        ("vercel", "Vercel Token Pass"), ("router", "OpenRouter"), ("deepseek", "DeepSeek"),
    ]

    static var keys: [String] { accounts.map(\.key) }

    static func isVisible(_ key: String) -> Bool {
        Database.shared.setting("hide_quota_row_\(key)") != "1"
    }

    /// Persists off the main thread, then tells the resident popover.
    static func setVisible(_ key: String, _ visible: Bool) {
        let value = visible ? nil : "1"
        SettingsWriteQueue.shared.async {
            _ = Database.shared.setSetting("hide_quota_row_\(key)", value)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: AccountsSettingsSection.quotaRowsChanged, object: nil)
            }
        }
    }
}

/// Settings › Accounts: every quota/balance account in one list.
/// A collapsed row names the account and its connection state; expanding it
/// shows that account's credentials and options, including whether its row
/// appears in the popover.
struct AccountsSettingsSection: View {
    /// Posted when an account row is shown or hidden, so the resident
    /// popover picks it up without waiting for its next appearance.
    static let quotaRowsChanged = Notification.Name("tmQuotaRowsChanged")

    private enum CredentialTarget: Equatable {
        case openCodeGo, openRouter, commandCode, vercel
    }

    @ObservedObject private var app = AppState.shared
    @ObservedObject private var claudeQuota = ClaudeQuotaClient.shared
    @ObservedObject private var goClient = OpenCodeGoClient.shared
    @ObservedObject private var orClient = OpenRouterClient.shared
    @ObservedObject private var ccQuota = CommandCodeQuotaClient.shared
    @ObservedObject private var codexQuota = CodexQuotaClient.shared
    @ObservedObject private var grokQuota = GrokQuotaClient.shared
    @ObservedObject private var vercelPass = VercelTokenPassClient.shared
    @ObservedObject private var antigravity = AntigravityQuotaClient.shared
    @ObservedObject private var deepseek = DeepSeekBillingClient.shared
    @AppStorage(CodexPlanName.customNameKey) private var codexName = ""

    @State private var expanded: Set<String> = []
    @State private var rowVisible: [String: Bool] = [:]
    @State private var codexBilling = "api"

    @State private var showGoForm = false
    @State private var showORForm = false
    @State private var showCCForm = false
    @State private var showVercelForm = false
    @State private var goWS = ""
    @State private var goKey = ""
    @State private var orKey = ""
    @State private var orAppend = false
    @State private var ccCookie = ""
    @State private var vercelKey = ""
    @State private var pendingClear: CredentialTarget?
    /// Last save/clear outcome per account, shown inside that account only.
    @State private var message: [String: (text: String, failed: Bool)] = [:]
    @State private var busyKeys: Set<String> = []

    var body: some View {
        Section("Accounts") {
            account("claude", "Claude", symbol: ToolKind.claude.symbol, color: ToolKind.claude.color,
                    status: claudeStatus) {
                QuotaToggle(title: "Read quota from Claude Code", writer: claudeQuota.preferenceWriter,
                            enabled: claudeQuota.enabled, change: { claudeQuota.setEnabled($0) })
                Text("Uses an undocumented Anthropic endpoint with your Claude Code login. "
                     + "Anthropic's Consumer Terms restrict these OAuth tokens to Claude Code and claude.ai.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            account("go", "OpenCode Go", symbol: "g.circle.fill", color: ToolKind.opencode.color,
                    status: goStatus) {
                // The OpenCode login on this Mac needs nothing set up here.
                if !goClient.usesLocalLogin {
                    credentials(configured: goClient.configured,
                                canClear: AccountConnection.openCodeGo,
                                label: "Workspace",
                                change: { showGoForm = true }, clear: { pendingClear = .openCodeGo })
                }
            }
            account("codex", "Codex", symbol: ToolKind.codex.symbol, color: ToolKind.codex.color,
                    status: codexStatus) {
                QuotaToggle(title: "Read Codex quota", writer: codexQuota.preferenceWriter,
                            enabled: codexQuota.enabled, change: { codexQuota.setEnabled($0) })
                LabeledContent("Billing") {
                    Picker("Billing", selection: $codexBilling) {
                        Text("Subscription").tag("subscription")
                        Text("API").tag("api")
                    }
                    .pickerStyle(.radioGroup)
                    .horizontalRadioGroupLayout()
                    .labelsHidden()
                }
                LabeledContent("Name") {
                    TextField("Name", text: $codexName, prompt: Text(codexAutoName))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.leading)
                        .frame(width: 200)
                }
            }
            account("cc", "Command Code", symbol: "c.circle.fill", color: TMDesign.commandCode,
                    status: ccStatus) {
                credentials(configured: ccQuota.state.configured,
                            canClear: AccountConnection.commandCode,
                            label: "Session",
                            change: { showCCForm = true }, clear: { pendingClear = .commandCode })
            }
            account("grok", "Grok", symbol: "x.circle.fill", color: TMDesign.grok,
                    status: grokStatus) {
                QuotaToggle(title: "Read Grok quota", writer: grokQuota.preferenceWriter,
                            enabled: grokQuota.enabled, change: { grokQuota.setEnabled($0) })
                LabeledContent("Login") {
                    if grokQuota.state.configured {
                        Text("Grok CLI")
                    } else {
                        Text("Run `grok login` in Terminal")
                    }
                }
            }
            account("antigravity", "Antigravity", symbol: "a.circle.fill", color: TMDesign.antigravity,
                    status: antigravityStatus) {
                QuotaToggle(title: "Read Antigravity quota", writer: antigravity.preferenceWriter,
                            enabled: antigravity.enabled, change: { antigravity.setEnabled($0) })
                if !antigravity.state.configured {
                    LabeledContent("Login") {
                        Text("Open Antigravity or run `agy`, and sign in")
                    }
                }
            }
            account("vercel", "Vercel Token Pass", symbol: "triangle.fill", color: TMDesign.vercel,
                    status: vercelStatus) {
                credentials(configured: vercelPass.state.configured,
                            canClear: AccountConnection.vercel,
                            label: "API key",
                            change: { showVercelForm = true }, clear: { pendingClear = .vercel })
            }
            account("router", "OpenRouter", symbol: ToolKind.openrouter.symbol, color: ToolKind.openrouter.color,
                    status: routerStatus) {
                credentials(configured: orClient.hasKey,
                            canClear: AccountConnection.openRouter || orClient.state.error != nil,
                            label: "API keys",
                            change: { showORForm = true }, clear: { pendingClear = .openRouter })
            }
            account("deepseek", "DeepSeek", symbol: "d.circle.fill", color: ToolKind.dsh.color,
                    status: deepseekStatus) {
                DeepSeekAccountSettings()
            }
        }
        .onAppear {
            for key in PopoverAccountRows.keys {
                rowVisible[key] = PopoverAccountRows.isVisible(key)
            }
            codexBilling = Database.shared.setting("codex_billing_mode") ?? "api"
            if let key = SettingsWindowController.shared.consumePendingExpandAccount() {
                expanded.insert(key)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: TMNotifications.expandAccount)) { note in
            if let key = note.object as? String {
                expanded.insert(key)
                _ = SettingsWindowController.shared.consumePendingExpandAccount()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: TMNotifications.databaseReplaced)) { _ in
            CodexBillingModeCoordinator.shared.reloadFromDatabase()
            for key in PopoverAccountRows.keys {
                rowVisible[key] = PopoverAccountRows.isVisible(key)
            }
            codexBilling = Database.shared.setting("codex_billing_mode") ?? "api"
        }
        .onChange(of: codexBilling) { value in
            CodexBillingModeCoordinator.shared.set(value, restoreSelection: { codexBilling = $0 })
        }
        .onChange(of: showGoForm) { open in
            if open {
                if message["go"]?.failed == true { message["go"] = nil }
            } else {
                goWS = ""; goKey = ""
            }
        }
        .onChange(of: showORForm) { open in
            if open {
                if message["router"]?.failed == true { message["router"] = nil }
            } else {
                orKey = ""; orAppend = false
            }
        }
        .onChange(of: showCCForm) { open in
            if open {
                if message["cc"]?.failed == true { message["cc"] = nil }
            } else {
                ccCookie = ""
            }
        }
        .onChange(of: showVercelForm) { open in
            if open {
                if message["vercel"]?.failed == true { message["vercel"] = nil }
            } else {
                vercelKey = ""
            }
        }
        .sheet(isPresented: $showGoForm) { goSheet }
        .sheet(isPresented: $showORForm) { openRouterSheet }
        .sheet(isPresented: $showCCForm) { commandCodeSheet }
        .sheet(isPresented: $showVercelForm) { vercelSheet }
        .confirmationDialog("Clear saved credentials?", isPresented: Binding(
            get: { pendingClear != nil },
            set: { if !$0 { pendingClear = nil } })) {
                Button("Cancel", role: .cancel) { pendingClear = nil }
                Button("Clear Credentials", role: .destructive) { clearPending() }
            } message: {
                Text(clearMessage)
            }
    }

    // MARK: - Rows

    private func account<Content: View>(_ key: String, _ title: String, symbol: String, color: Color,
                                        status: AccountStatus,
                                        @ViewBuilder content: () -> Content) -> some View {
        let content = content()
        return DisclosureGroup(isExpanded: Binding(
            get: { expanded.contains(key) },
            set: { open in
                if open { expanded.insert(key) } else { expanded.remove(key) }
            })) {
            content
            if let note = message[key] {
                Text(note.text)
                    .font(.callout)
                    .foregroundStyle(note.failed ? TMDesign.danger : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2)
            }
            Toggle("Show in popover", isOn: visibility(key))
        } label: {
            LabeledContent {
                Text(status.text)
                    .foregroundStyle(status.failed ? TMDesign.danger : .secondary)
            } label: {
                HStack(spacing: 8) {
                    // Decorative: the system would read its symbol name, such
                    // as "off" for Grok's mark.
                    Image(systemName: symbol)
                        .foregroundStyle(color)
                        .frame(width: 18)
                        .accessibilityHidden(true)
                    Text(title)
                }
            }
        }
        .accessibilityLabel(title)
        .accessibilityValue(status.text)
    }

    private func credentials(configured: Bool,
                             canClear: Bool = false,
                             label: String,
                             change: @escaping () -> Void,
                             clear: @escaping () -> Void) -> some View {
        let active = configured || canClear
        return LabeledContent(label) {
            HStack {
                if active {
                    Button("Clear", role: .destructive, action: clear)
                }
                Button(active ? "Change…" : "Set Up…", action: change)
            }
            .padding(.vertical, 4)
        }
        .padding(.vertical, 2)
    }

    private func visibility(_ key: String) -> Binding<Bool> {
        Binding(
            get: { rowVisible[key] ?? true },
            set: { visible in
                rowVisible[key] = visible
                PopoverAccountRows.setVisible(key, visible)
            }
        )
    }

    private var claudeStatus: AccountStatus {
        guard claudeQuota.enabled else { return AccountStatus("Not connected") }
        if claudeQuota.state.error != nil { return .error }
        return AccountStatus(claudeQuota.state.configured || claudeQuota.state.lastSync > 0 ? "Connected" : "Not signed in")
    }

    private var goStatus: AccountStatus {
        let state = AccountConnection.openCodeGoState(configured: goClient.configured, error: goClient.state.error)
        return AccountStatus(AccountConnection.openCodeGoSettingsStatus(configured: goClient.configured,
                                                                        error: goClient.state.error),
                             failed: state == .failed || state == .keychainLocked)
    }

    private var codexStatus: AccountStatus {
        guard codexQuota.enabled else { return AccountStatus("Not connected") }
        if codexQuota.state.error != nil { return .error }
        return AccountStatus(codexQuota.state.lastSync > 0 ? "Connected" : "Not connected")
    }

    private var ccStatus: AccountStatus {
        if let error = ccQuota.state.error, error.kind != .notConfigured { return .error }
        guard ccQuota.state.configured else { return AccountStatus("Not connected") }
        return AccountStatus(ccQuota.state.planName ?? "Connected")
    }

    private var vercelStatus: AccountStatus {
        let state = vercelPass.state
        if state.error != nil { return .error }
        guard state.configured else { return AccountStatus("Not connected") }
        return AccountStatus(state.hasNoPlan ? "No active plan" : "Connected")
    }

    private var routerStatus: AccountStatus {
        guard orClient.hasKey else { return AccountStatus("Not connected") }
        if orClient.state.authInvalid || orClient.state.error != nil { return .error }
        return AccountStatus(keyCountText)
    }

    private var deepseekStatus: AccountStatus {
        guard let kind = deepseek.state.kind else { return AccountStatus("Not connected") }
        if deepseek.state.expired { return AccountStatus("Sign-in expired", failed: true) }
        if deepseek.state.balanceError != nil { return .error }
        return AccountStatus(kind == .platform ? "Platform account" : "API key")
    }

    private var grokStatus: AccountStatus {
        guard grokQuota.enabled else { return AccountStatus("Not connected") }
        let state = grokQuota.state
        if state.error != nil && state.configured { return .error }
        guard state.configured else { return AccountStatus("Not signed in") }
        return AccountStatus(GrokQuotaClient.plan(subscriptions: app.subscriptions, apiPlan: state.planName) ?? "Connected")
    }

    private var antigravityStatus: AccountStatus {
        guard antigravity.enabled else { return AccountStatus("Not connected") }
        let state = antigravity.state
        guard state.configured || state.lastSync > 0 else { return AccountStatus("Not connected") }
        return AccountStatus(AntigravityQuotaClient.plan(subscriptions: app.subscriptions, apiPlan: state.planName) ?? "Connected")
    }

    private var keyCountText: String {
        let n = orClient.state.keyCount
        return n == 1 ? "1 key" : "\(n) keys"
    }

    /// What the Codex row is called when no custom name is set.
    private var codexAutoName: String {
        CodexPlanName.resolve(custom: nil, apiPlan: codexQuota.state.planType,
                              subscription: SubscriptionMath.activeCodexSubscription(in: app.subscriptions))
    }

    // MARK: - Credential sheets

    private var goSheet: some View {
        credentialSheet(title: "OpenCode Go Credentials",
                        note: "Stored in your macOS Keychain and used only to query quota.",
                        key: "go", saveTitle: "Save & Query",
                        canSave: !goWS.trimmed.isEmpty && !goKey.trimmed.isEmpty,
                        cancel: { showGoForm = false }, save: saveGo) {
            LabeledContent("Workspace ID") {
                TextField("Workspace ID", text: $goWS, prompt: Text("wrk_..."))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .font(.system(size: TMType.body, design: .monospaced))
                    .frame(width: 240)
            }
            LabeledContent("API key") {
                SecureField("API key", text: $goKey, prompt: Text("sk-..."))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .font(.system(size: TMType.body, design: .monospaced))
                    .frame(width: 240)
            }
        }
    }

    private var openRouterSheet: some View {
        credentialSheet(title: "OpenRouter API Key",
                        note: "Stored in your macOS Keychain and never displayed after saving.",
                        key: "router", saveTitle: "Save",
                        canSave: !orKey.trimmed.isEmpty,
                        cancel: { showORForm = false }, save: saveOpenRouter) {
            LabeledContent("API key") {
                SecureField("API key", text: $orKey, prompt: Text("sk-or-..."))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .font(.system(size: TMType.body, design: .monospaced))
                    .frame(width: 240)
            }
            if orClient.hasKey {
                Toggle("Keep existing keys", isOn: $orAppend)
            }
        }
    }

    private var commandCodeSheet: some View {
        credentialSheet(title: "Command Code Session",
                        note: "Paste the Cookie header from a signed-in commandcode.ai browser session, "
                            + "or just the session token. Stored in your macOS Keychain.",
                        key: "cc", saveTitle: "Save",
                        canSave: !ccCookie.trimmed.isEmpty,
                        cancel: { showCCForm = false }, save: saveCommandCode) {
            LabeledContent("Cookie header or session token") {
                SecureField("Cookie header or session token", text: $ccCookie,
                            prompt: Text("__Secure-commandcode_prod_.session_token=…"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .font(.system(size: TMType.body, design: .monospaced))
                    .frame(width: 240)
            }
        }
    }

    private var vercelSheet: some View {
        credentialSheet(title: "Vercel AI Gateway API Key",
                        note: "Stored in your macOS Keychain and used only to query quota.",
                        key: "vercel", saveTitle: "Save",
                        canSave: !vercelKey.trimmed.isEmpty,
                        cancel: { showVercelForm = false }, save: saveVercel) {
            LabeledContent("API key") {
                SecureField("API key", text: $vercelKey, prompt: Text("vck_..."))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .font(.system(size: TMType.body, design: .monospaced))
                    .frame(width: 240)
            }
        }
    }

    private func credentialSheet<Fields: View>(title: String, note: String, key: String,
                                               saveTitle: String, canSave: Bool,
                                               cancel: @escaping () -> Void,
                                               save: @escaping () -> Void,
                                               @ViewBuilder fields: () -> Fields) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(title)
                .font(.title2.weight(.semibold))
            Text(note)
                .foregroundStyle(.secondary)
            Form { fields() }
                .formStyle(.grouped)
            if let note = message[key], note.failed {
                Text(note.text)
                    .foregroundStyle(TMDesign.danger)
            }
            let busy = busyKeys.contains(key)
            HStack {
                if busy {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Button(saveTitle, action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave || busy)
            }
        }
        .padding(24)
        .frame(width: 520)
    }

    private func saveGo() {
        let ws = goWS.trimmed
        let key = goKey.trimmed
        guard !busyKeys.contains("go") else { return }
        guard OpenCodeGoClient.normalizedWorkspaceID(ws) != nil,
              OpenCodeGoClient.normalizedAPIKey(key) != nil else {
            message["go"] = ("Invalid workspace ID or API key", true)
            return
        }
        busyKeys.insert("go")
        Task { @MainActor in
            defer { busyKeys.remove("go") }
            if await goClient.provisionAsync(workspaceId: ws, apiKey: key) {
                goClient.refresh(force: true)
                showGoForm = false
                message["go"] = ("Credentials saved", false)
            } else {
                message["go"] = (goClient.state.error?.message ?? "Save failed (Keychain unavailable)", true)
            }
        }
    }

    private func saveOpenRouter() {
        let key = orKey.trimmed
        let append = orAppend
        guard !busyKeys.contains("router") else { return }
        busyKeys.insert("router")
        Task { @MainActor in
            defer { busyKeys.remove("router") }
            let ok = append ? await orClient.addKeyAsync(key) : await orClient.setKeyAsync(key)
            if ok {
                showORForm = false
                message["router"] = ("Key saved", false)
            } else {
                message["router"] = (orClient.state.error?.message ?? "Save failed (Keychain unavailable)", true)
            }
        }
    }

    private func saveCommandCode() {
        let cookie = ccCookie.trimmed
        guard !busyKeys.contains("cc") else { return }
        busyKeys.insert("cc")
        Task { @MainActor in
            defer { busyKeys.remove("cc") }
            if await ccQuota.provisionAsync(cookie: cookie) {
                ccQuota.refresh(force: true)
                showCCForm = false
                message["cc"] = ("Session saved", false)
            } else {
                message["cc"] = (ccQuota.state.error?.message ?? "Save failed (Keychain unavailable)", true)
            }
        }
    }

    private func saveVercel() {
        let key = vercelKey.trimmed
        guard !busyKeys.contains("vercel") else { return }
        busyKeys.insert("vercel")
        Task { @MainActor in
            defer { busyKeys.remove("vercel") }
            if await vercelPass.provision(apiKey: key) {
                showVercelForm = false
                message["vercel"] = ("Key saved", false)
            } else {
                message["vercel"] = (vercelPass.state.error?.message ?? "Save failed (Keychain unavailable)", true)
            }
        }
    }

    private var clearMessage: String {
        switch pendingClear {
        case .openCodeGo:
            return "ToastMonitor will stop showing OpenCode Go quota until credentials are set up again."
        case .commandCode:
            return "ToastMonitor will remove the saved Command Code session from Keychain and stop showing its quota."
        case .vercel:
            return "ToastMonitor will remove the saved Vercel API key from Keychain and stop showing Token Pass quota."
        case .openRouter, nil:
            return "ToastMonitor will remove the saved OpenRouter keys from Keychain and stop showing the balance."
        }
    }

    private func clearPending() {
        let target = pendingClear
        pendingClear = nil
        guard let target else { return }
        Task { @MainActor in
            switch target {
            case .openCodeGo:
                guard !busyKeys.contains("go") else { return }
                busyKeys.insert("go")
                defer { busyKeys.remove("go") }
                if await goClient.clearAsync() {
                    message["go"] = ("Credentials cleared", false)
                } else {
                    message["go"] = (goClient.state.error?.message ?? "Keychain delete failed", true)
                }
            case .openRouter:
                guard !busyKeys.contains("router") else { return }
                busyKeys.insert("router")
                defer { busyKeys.remove("router") }
                if await orClient.setKeyAsync(nil) {
                    message["router"] = ("Keys cleared", false)
                } else {
                    message["router"] = (orClient.state.error?.message ?? "Keychain delete failed", true)
                }
            case .commandCode:
                guard !busyKeys.contains("cc") else { return }
                busyKeys.insert("cc")
                defer { busyKeys.remove("cc") }
                if await ccQuota.clearAsync() {
                    message["cc"] = ("Session cleared", false)
                } else {
                    message["cc"] = (ccQuota.state.error?.message ?? "Keychain delete failed", true)
                }
            case .vercel:
                guard !busyKeys.contains("vercel") else { return }
                busyKeys.insert("vercel")
                defer { busyKeys.remove("vercel") }
                if await vercelPass.clear() {
                    message["vercel"] = ("Key cleared", false)
                } else {
                    message["vercel"] = (vercelPass.state.error?.message ?? "Keychain delete failed", true)
                }
            }
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

private struct QuotaToggle: View {
    let title: String
    @ObservedObject var writer: QuotaPreferenceWriter
    let enabled: Bool
    let change: @MainActor @Sendable (Bool) -> Void

    var body: some View {
        Toggle(title, isOn: Binding(get: { enabled }, set: change))
            .disabled(writer.saving)
        if let error = writer.error {
            Text(error).foregroundStyle(TMDesign.danger)
            Button("Retry Save") { change(writer.requested) }
        }
    }
}
