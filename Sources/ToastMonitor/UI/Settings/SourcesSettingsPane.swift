import SwiftUI

/// Settings › Sources: where each tool's usage comes from (this Mac or the
/// remote feed) and collector status. Quota/balance accounts and fixed
/// subscriptions have their own Accounts pane.
struct AccountsSettingsPane: View {
    var body: some View {
        AccountsSettingsSection()
        SubscriptionSettingsSection()
    }
}

struct SourcesSettingsPane: View {
    /// Observed so the feed status row updates when a poll completes.
    @ObservedObject private var remote = HermesRemoteClient.shared
    @State private var feedURL = ""
    @State private var sources: [ToolKind: Bool] = [:] // tool -> isRemote (draft)
    /// Effective sources, loaded on appear and updated on change. Reading
    /// tool.sourceIsRemote in body would hit the DB per tool per render.
    @State private var effectiveSources: [ToolKind: Bool] = [:]
    @State private var saved = false
    @State private var feedError: String?
    @State private var feedDisabled = false
    @State private var savingFeed = false
    /// Per-tool feedback slots: each tool owns its own "Saved ✓"/"Save
    /// failed" message, so one tool's save never clears another's feedback.
    @State private var sourceSaved: [ToolKind: Bool] = [:]
    @State private var sourceFailed: [ToolKind: Bool] = [:]
    /// Per-tool write generation: only the latest write for a tool may touch
    /// the saved/failed feedback, so rapid toggles cannot interleave.
    @State private var sourceGeneration: [ToolKind: Int] = [:]

    private let tools = ToolKind.allCases.filter { $0 != .openrouter }

    var body: some View {
        dataSourcesSection
            .onAppear {
                reloadFromDatabase()
            }
            .onReceive(NotificationCenter.default.publisher(for: TMNotifications.databaseReplaced)) { _ in
                reloadFromDatabase()
            }

        remoteFeedSection
            .onChange(of: feedURL) { _ in
                saved = false
                feedError = nil
                feedDisabled = false
            }

        DevicesSection()

        CollectorStatusSection(remoteSources: effectiveSources)
    }

    private var dataSourcesSection: some View {
        Section("Data Sources") {
            ForEach(tools) { tool in
                if tool.supportsRemoteSource {
                    LabeledContent {
                        Picker("\(tool.displayName) source", selection: sourceBinding(for: tool)) {
                            Text("Local").tag(false)
                            Text("Remote").tag(true)
                        }
                        .pickerStyle(.radioGroup)
                        .horizontalRadioGroupLayout()
                        .labelsHidden()
                    } label: {
                        sourceLabel(tool)
                    }
                } else {
                    LabeledContent {
                        Text(tool == .antigravity ? "Local + optional SSH" : "Local only")
                    } label: {
                        sourceLabel(tool)
                    }
                }
            }
        }
    }

    /// Tool icon and name, followed by the per-tool save feedback.
    private func sourceLabel(_ tool: ToolKind) -> some View {
        HStack(spacing: 8) {
            Image(systemName: tool.symbol)
                .foregroundStyle(tool.color)
                .frame(width: 18)
            Text(tool.displayName)
            if sourceSaved[tool] == true {
                Image(systemName: "checkmark")
                    .foregroundStyle(TMDesign.accent)
                    .accessibilityLabel("Saved")
            } else if sourceFailed[tool] == true {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(TMDesign.danger)
                    .accessibilityLabel("Save failed")
            }
        }
    }

    private var remoteFeedSection: some View {
        Section {
            HStack {
                TextField("Feed URL", text: $feedURL, prompt: Text("HTTPS or private range"))
                Button("Save") {
                    let raw = feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    saved = false
                    // Validate locally first so the failure reason can
                    // be specific instead of a single generic message.
                    if let problem = Self.feedURLProblem(raw) {
                        feedError = problem
                        return
                    }
                    savingFeed = true
                    SettingsWriteQueue.shared.async {
                        let ok = HermesRemoteClient.shared.provision(url: raw.isEmpty ? nil : raw)
                        DispatchQueue.main.async {
                            savingFeed = false
                            if ok {
                                if raw.isEmpty { reloadFromDatabase() }
                                remote.reloadConfiguration()
                                CollectorEngine.shared.scheduleScan(force: true)
                            }
                            saved = ok
                            feedError = ok ? nil : "Save failed (database unavailable)"
                            feedDisabled = ok && raw.isEmpty
                        }
                    }
                }
                Button {
                    HermesRemoteClient.shared.poll()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Pull now")
                .accessibilityLabel("Pull now")
            }
            .disabled(savingFeed)
        } header: {
            Text("Remote Feed")
        } footer: {
            remoteFeedStatus
        }
    }

    @ViewBuilder
    private var remoteFeedStatus: some View {
        let st = remote.status
        if st.lastSync > 0 || st.error != nil || feedDisabled || saved || feedError != nil {
            HStack {
                if st.lastSync > 0 {
                    Text(st.lastRows > 0
                         ? "Synced \(Format.dateTime(st.lastSync)) · \(st.lastRows) new"
                         : "Synced \(Format.dateTime(st.lastSync)) · up to date")
                }
                if let err = st.error {
                    Text(err).foregroundStyle(TMDesign.danger)
                }
                if feedDisabled {
                    Text("Remote feed disabled. Sources switched to Local.").foregroundStyle(TMDesign.accent)
                } else if saved {
                    Text("Saved").foregroundStyle(TMDesign.accent)
                }
                if let err = feedError {
                    Text(err).foregroundStyle(TMDesign.danger)
                }
            }
        }
    }

    private func reloadFromDatabase() {
        feedURL = remote.feedURL
        for t in tools {
            sources[t] = t.sourceIsRemote
            effectiveSources[t] = t.sourceIsRemote
        }
    }

    private func sourceBinding(for tool: ToolKind) -> Binding<Bool> {
        Binding(
            get: { sources[tool] ?? (tool.defaultSource == "remote") },
            set: { newValue in
                let generation = (sourceGeneration[tool] ?? 0) + 1
                sourceGeneration[tool] = generation
                SettingsWriteQueue.shared.async {
                    let ok = tool.setSource(remote: newValue)
                    DispatchQueue.main.async {
                        guard sourceGeneration[tool] == generation else { return }
                        if ok {
                            remote.reloadConfiguration()
                            CollectorEngine.shared.scheduleScan(force: true)
                            sources[tool] = newValue
                            effectiveSources[tool] = newValue
                            sourceSaved[tool] = true
                            sourceFailed[tool] = nil
                        } else {
                            let persisted = tool.sourceIsRemote
                            sources[tool] = persisted
                            effectiveSources[tool] = persisted
                            sourceFailed[tool] = true
                            sourceSaved[tool] = nil
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            guard sourceGeneration[tool] == generation else { return }
                            sourceSaved[tool] = nil
                            sourceFailed[tool] = nil
                        }
                    }
                }
            }
        )
    }

    /// Local validation mirroring HermesRemoteClient.provision, so the Save
    /// button can report the specific reason instead of a generic failure.
    private static func feedURLProblem(_ raw: String) -> String? {
        if raw.isEmpty { return nil }
        if raw.count > HermesRemoteClient.maxFeedURLLength {
            return "URL too long (max \(HermesRemoteClient.maxFeedURLLength) chars)"
        }
        if raw.rangeOfCharacter(from: .controlCharacters) != nil {
            return "URL contains control characters"
        }
        guard let url = URL(string: raw) else {
            return "Not a valid URL"
        }
        guard HermesRemoteClient.isAllowedFeedURL(url) else {
            return "URL rejected — HTTPS or private range only"
        }
        return nil
    }
}

/// Settings › Data: export, local rebuild, and the automatic backups.
struct DataSettingsPane: View {
    @ObservedObject private var app = AppState.shared
    @State private var preview: Database.LocalRebuildPreview?
    @State private var receipt: DataRepairReceipt?
    @State private var message: String?
    @State private var isWorking = false
    @State private var confirmsRepair = false
    @State private var confirmsRestore = false
    /// Every managed snapshot (weekly automatic + pre-rebuild + pre-clear +
    /// manual export leftovers do NOT show here — export goes to a
    /// user-chosen path outside the managed directory). Newest first, same
    /// ordering DataMaintenance.pruneBackups uses to decide what survives.
    @State private var backups: [URL] = []
    @State private var pendingRestoreBackup: URL?
    @State private var routineBackupFailed = false

    var body: some View {
        Section {
            LabeledContent("Export private usage data") {
                Button("Export…") { exportDatabase() }
                    .disabled(isWorking)
            }
        } header: {
            Text("Export")
        }
        .onAppear {
            loadBackups()
            loadRoutineBackupStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: DataMaintenance.routineBackupStatusDidChangeNotification)) { _ in
            loadRoutineBackupStatus()
            loadBackups()
        }
        .onReceive(NotificationCenter.default.publisher(for: TMNotifications.databaseReplaced)) { _ in
            loadRoutineBackupStatus()
            loadBackups()
        }

        Section {
            LabeledContent("Rebuild local usage data") {
                Button("Preview") { loadPreview() }
                    .disabled(isWorking)
            }
            if let preview {
                LabeledContent("Eligible for rebuild") {
                    Text(Self.scope(preview.turns, preview.sessions, preview.tokens))
                        .tmMonospacedDigit()
                }
                if preview.keptSessions > 0 {
                    LabeledContent("Kept outside rebuild") {
                        Text(Self.scope(preview.keptTurns, preview.keptSessions, preview.keptTokens))
                            .tmMonospacedDigit()
                    }
                }
                HStack {
                    Spacer()
                    if receipt != nil {
                        Button("Restore Pre-Rebuild Backup…") { confirmsRestore = true }
                            .disabled(isWorking)
                    }
                    Button("Back Up and Rebuild…", role: .destructive) { confirmsRepair = true }
                        .disabled(isWorking || preview.turns == 0)
                }
            }
            if isWorking || message != nil {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if isWorking { ProgressView().controlSize(.small) }
                    if let message {
                        Text(message)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        } header: {
            Text("Rebuild Claude Code and Codex")
        }
        .confirmationDialog("Rebuild Claude Code and Codex usage?", isPresented: $confirmsRepair) {
            Button("Back Up and Rebuild", role: .destructive) { repair() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A backup is created first. Sessions with a log on this Mac are read again; history whose log is gone is kept as it is.")
        }
        .confirmationDialog("Restore pre-rebuild backup?", isPresented: $confirmsRestore) {
            Button("Restore Backup", role: .destructive) { restore() }
            Button("Cancel", role: .cancel) {}
        }

        backupsSection
            .confirmationDialog("Restore this backup?", isPresented: Binding(
                get: { pendingRestoreBackup != nil },
                set: { if !$0 { pendingRestoreBackup = nil } })) {
                    Button("Restore Backup", role: .destructive) { restoreManaged() }
                    Button("Cancel", role: .cancel) { pendingRestoreBackup = nil }
                } message: {
                    Text("This replaces all current usage data, subscriptions and settings with the snapshot's contents.")
                }
    }

    private func exportDatabase() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "ToastMonitor-usage-\(Int64(Date().timeIntervalSince1970)).db"
        panel.canCreateDirectories = true
        panel.message = "Private usage export includes titles, projects, session IDs and subscriptions. Credentials, source settings and scan paths are excluded. Use Automatic Backups to restore."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        isWorking = true
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = DataMaintenance.exportDatabase(to: url.path)
            DispatchQueue.main.async {
                message = ok ? "Database exported: \(url.path)" : "Database export failed"
                isWorking = false
            }
        }
    }

    /// A backup is created automatically once a week (idle weeks included)
    /// plus before any repair/clear operation; DataMaintenance.retained
    /// decides which are kept, and any of them can be restored from here.
    private var backupsSection: some View {
        Section {
            if routineBackupFailed {
                Text("Automatic backup failed. Check disk space and permissions. Retrying in five minutes.")
                    .foregroundStyle(TMDesign.danger)
            }
            if backups.isEmpty {
                Text("No backups yet")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(backups, id: \.self) { url in
                    LabeledContent {
                        Button("Restore…") { pendingRestoreBackup = url }
                            .disabled(isWorking)
                    } label: {
                        Text(DataMaintenance.managedBackupLabel(for: url).capitalized)
                        Text(Self.dateAndSize(for: url))
                            .tmMonospacedDigit()
                    }
                }
            }
        } header: {
            Text("Automatic Backups")
        }
    }


    private static func scope(_ turns: Int, _ sessions: Int, _ tokens: Int64) -> String {
        "\(Format.count(Int64(turns))) \(turns == 1 ? "record" : "records") · \(sessions) \(sessions == 1 ? "session" : "sessions") · \(Format.count(tokens)) tokens"
    }

    private static func dateAndSize(for url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let date = values?.contentModificationDate
            .map { Format.dateTime(Int64($0.timeIntervalSince1970)) } ?? "—"
        let size = values?.fileSize.map { Format.bytes(Int64($0)) } ?? "—"
        return "\(date) · \(size)"
    }

    private func loadBackups() {
        DispatchQueue.global(qos: .utility).async {
            let urls = DataMaintenance.availableBackups()
            DispatchQueue.main.async { backups = urls }
        }
    }

    private func loadRoutineBackupStatus() {
        DispatchQueue.global(qos: .utility).async {
            let failed = Database.shared.setting("routine_backup_failed") != nil
            DispatchQueue.main.async {
                if routineBackupFailed != failed { routineBackupFailed = failed }
            }
        }
    }

    private func restoreManaged() {
        guard let target = pendingRestoreBackup else { return }
        pendingRestoreBackup = nil
        isWorking = true
        DispatchQueue.global(qos: .userInitiated).async {
            let snapshot = DataMaintenance.restoreWithReceipt(backupPath: target.path)
            let ok = snapshot != nil
            DispatchQueue.main.async {
                message = snapshot.map { "Restored · \(($0 as NSString).lastPathComponent)" }
                    ?? "Restore failed; original data retained"
                isWorking = false
                if ok {
                    app.databaseWasReplaced()
                    refreshPreviewQuietly()
                    loadBackups()
                }
            }
        }
    }

    private func loadPreview() {
        isWorking = true
        message = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let value = DataMaintenance.preview()
            DispatchQueue.main.async {
                preview = value
                isWorking = false
            }
        }
    }

    private func repair() {
        isWorking = true
        message = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let value = try DataMaintenance.repair()
                DispatchQueue.main.async {
                    receipt = value
                    message = "Rebuild complete. Backup: \(value.backupPath)"
                    isWorking = false
                    loadBackups()
                    app.refresh()
                    refreshPreviewQuietly()
                }
            } catch {
                DispatchQueue.main.async {
                    message = error.localizedDescription
                    isWorking = false
                }
            }
        }
    }

    /// Reloads the preview counts without touching `message` or `isWorking`
    /// — used after repair/restore so the outcome message just set by the
    /// caller stays visible instead of being cleared by loadPreview()'s reset.
    private func refreshPreviewQuietly() {
        DispatchQueue.global(qos: .userInitiated).async {
            let value = DataMaintenance.preview()
            DispatchQueue.main.async { preview = value }
        }
    }

    private func restore() {
        guard let receipt else { return }
        isWorking = true
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = DataMaintenance.restore(backupPath: receipt.backupPath)
            DispatchQueue.main.async {
                message = ok ? "Restored: \(receipt.backupPath)" : "Restore failed; backup retained"
                isWorking = false
                loadBackups()
                if ok {
                    app.databaseWasReplaced()
                    refreshPreviewQuietly()
                }
            }
        }
    }
}

/// Other computers whose AI tools count like this Mac's, pulled over SSH
/// with this Mac's own keys.
private struct DevicesSection: View {
    @ObservedObject private var sync = DeviceSync.shared
    @State private var newHost = ""
    @State private var problem: String?

    var body: some View {
        Section {
            ForEach(sync.devices) { device in
                DeviceRow(device: device, status: sync.statuses[device.id])
            }
            HStack {
                TextField("SSH host", text: $newHost, prompt: Text("user@host"))
                    .autocorrectionDisabled()
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(newHost.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        } header: {
            Text("Devices")
        } footer: {
            if let problem {
                Text(problem).foregroundStyle(TMDesign.danger)
            }
        }
        .onAppear { sync.reload() }
        .onReceive(NotificationCenter.default.publisher(for: TMNotifications.databaseReplaced)) { _ in
            sync.reload()
        }
        .onChange(of: newHost) { _ in problem = nil }
    }

    private func add() {
        problem = sync.add(host: newHost)
        if problem == nil { newHost = "" }
    }
}

private struct DeviceRow: View {
    let device: RemoteDevice
    let status: DeviceSync.Status?
    @State private var confirmingRemove = false

    private var accounts: [SharedAccount] {
        SharedAccount.allCases.filter { account in device.tools.contains { $0.accounts.contains(account) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.host)
                    statusLine
                        .font(.caption)
                }
                Spacer()
                Button {
                    DeviceSync.shared.sync(device.id)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(status?.syncing == true)
                .accessibilityLabel("Pull now")
                Button {
                    confirmingRemove = true
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove device")
            }
            ForEach(accounts, id: \.self) { account in
                Toggle("Same \(account.displayName) account as this Mac", isOn: Binding(
                    get: { device.sharesAccount(account) != nil },
                    set: { DeviceSync.shared.setSameAccount(device.id, account, $0) }
                ))
            }
        }
        .confirmationDialog("Remove \(device.host)?", isPresented: $confirmingRemove) {
            Button("Remove", role: .destructive) { DeviceSync.shared.remove(device.id) }
        } message: {
            Text("ToastMonitor stops pulling from this device. Usage already imported stays.")
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        let tools = device.tools.map(\.kind.displayName).joined(separator: " · ")
        if status?.syncing == true {
            Text("Pulling…").foregroundStyle(.secondary)
        } else if let error = status?.error {
            Text(error).foregroundStyle(TMDesign.danger)
        } else if let last = status?.lastSync, last > 0 {
            Text(tools.isEmpty ? "Synced \(Format.dateTime(last))" : "\(tools) · Synced \(Format.dateTime(last))")
                .foregroundStyle(.secondary)
        } else if !tools.isEmpty {
            Text(tools).foregroundStyle(.secondary)
        }
    }
}
