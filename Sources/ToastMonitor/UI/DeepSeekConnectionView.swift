import SwiftUI
import WebKit

/// Settings › Accounts › DeepSeek: connection and the manual
/// CNY/USD rate used for Spent.
struct DeepSeekAccountSettings: View {
    @ObservedObject private var client = DeepSeekBillingClient.shared
    @State private var showConnection = false
    @State private var showDisconnect = false
    @AppStorage(DeepSeekBilling.exchangeRateKey) private var cnyPerUSD = DeepSeekBilling.defaultCNYPerUSD
    @State private var exchangeRateDraft = ""

    var body: some View {
        LabeledContent("Account") {
            HStack {
                if client.state.kind != nil || client.state.balanceError != nil {
                    Button("Disconnect", role: .destructive) { showDisconnect = true }
                        .disabled(client.connecting)
                }
                Button(client.state.kind == nil ? "Connect…" : "Reconnect…") {
                    client.clearConnectionError()
                    showConnection = true
                }
                .disabled(client.connecting)
            }
        }
        if let error = client.connectionError {
            Text(error).foregroundStyle(TMDesign.danger)
        }
        LabeledContent("USD conversion") {
            HStack(spacing: 6) {
                Text("1 USD =")
                TextField("CNY per USD", text: $exchangeRateDraft, prompt: Text("7.00"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 64)
                Text("CNY")
            }
            .tmMonospacedDigit()
        }
        .onAppear {
            let rate = DeepSeekBilling.validExchangeRate(cnyPerUSD) ? cnyPerUSD : DeepSeekBilling.defaultCNYPerUSD
            exchangeRateDraft = String(rate)
        }
        .onChange(of: exchangeRateDraft) { text in
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                cnyPerUSD = DeepSeekBilling.defaultCNYPerUSD
            } else if let rate = Double(trimmed), DeepSeekBilling.validExchangeRate(rate) {
                cnyPerUSD = rate
            }
        }
        .sheet(isPresented: $showConnection) { DeepSeekConnectionView() }
        .confirmationDialog("Disconnect DeepSeek?", isPresented: $showDisconnect) {
            Button("Disconnect", role: .destructive) { client.disconnect() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The saved DeepSeek credential and displayed account data will be cleared.") }
        let trimmedDraft = exchangeRateDraft.trimmingCharacters(in: .whitespaces)
        if !trimmedDraft.isEmpty && (Double(trimmedDraft).map(DeepSeekBilling.validExchangeRate) != true) {
            Text("Enter a rate between 0.01 and 1000.")
                .foregroundStyle(TMDesign.danger)
        }
    }
}

struct DeepSeekConnectionView: View {
    private enum Mode: String, CaseIterable {
        case browser = "Browser", signIn = "In-App", session = "Platform Session", apiKey = "API Key"
    }
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var client = DeepSeekBillingClient.shared
    @State private var mode: Mode = .browser
    @State private var browser: DeepSeekBrowserSession.Browser = .chrome
    @State private var importing = false
    @State private var importTask: Task<Void, Never>?
    @State private var secret = ""
    @State private var webError: String?
    @State private var webToken: String?
    @State private var reloadID = UUID()
    @State private var browserConnected = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect DeepSeek").font(TMType.semibold(TMType.section))
            Picker("Connection", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(client.connecting || importing)
            if mode == .browser {
                Form {
                    Picker("Browser", selection: $browser) {
                        ForEach(DeepSeekBrowserSession.Browser.allCases) { browser in
                            Text(browser.rawValue).tag(browser)
                        }
                    }
                    .disabled(importing || client.connecting)
                    LabeledContent("Account", value: "DeepSeek Platform")
                    LabeledContent("Sign-in", value: "Google or email")
                    LabeledContent("Import scope", value: "Active DeepSeek tab only")
                    LabeledContent("Storage", value: "macOS Keychain")
                    HStack {
                        Button { openBrowser() } label: {
                            Label("Open DeepSeek in Browser", systemImage: "safari")
                        }
                        .disabled(importing || client.connecting)
                        Button("Connect from Browser") { importBrowserSession() }
                        .disabled(importing || client.connecting)
                    }
                }
                .formStyle(.grouped)
                Spacer()
            } else if mode == .signIn {
                DeepSeekLoginWebView(onToken: { token in
                    webToken = token
                    if !client.connecting { client.connect(token, kind: .platform) }
                }, onError: { webError = $0 }, onBrowserRequired: {
                    mode = .browser
                    openBrowser()
                })
                .id(reloadID)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .border(Color.secondary.opacity(0.2))
                .disabled(client.connecting)
            } else {
                Form {
                    LabeledContent(mode == .apiKey ? "DeepSeek API key" : "Platform userToken") {
                        SecureField(mode == .apiKey ? "DeepSeek API key" : "Platform userToken", text: $secret)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.leading)
                            .font(.system(size: TMType.body, design: .monospaced))
                            .frame(width: 240)
                    }
                    LabeledContent("Access", value: mode == .apiKey ? "Balance only" : "Account balance and billed usage")
                    LabeledContent("Storage", value: "macOS Keychain")
                }
                .formStyle(.grouped)
                Spacer()
            }
            if mode != .apiKey {
                Text("Experimental platform connection. Session expiry requires sign-in again.")
                    .font(TMType.regular(TMType.caption)).foregroundStyle(.secondary)
            }
            if let error = client.connectionError ?? webError {
                Text(error).font(TMType.regular(TMType.caption)).foregroundStyle(TMDesign.danger)
            }
            if browserConnected, client.state.kind != nil, !client.connecting, client.connectionError == nil {
                Text("Connected. Allow JavaScript from Apple Events can be turned off. An API key does not need it.")
                    .font(TMType.regular(TMType.caption)).foregroundStyle(.secondary)
            }
            HStack {
                if mode == .signIn {
                    Button {
                        webError = nil; webToken = nil; client.clearConnectionError(); reloadID = UUID()
                    } label: { Image(systemName: "arrow.clockwise") }
                    .help("Reload DeepSeek sign-in")
                    .accessibilityLabel("Reload DeepSeek sign-in")
                    .disabled(client.connecting)
                    if let webToken, client.connectionError != nil {
                        Button("Retry Connection") { client.connect(webToken, kind: .platform) }
                            .disabled(client.connecting)
                    }
                }
                if client.connecting || importing {
                    ProgressView().controlSize(.small)
                    Text(importing ? "Reading DeepSeek session..." : "Verifying account...").font(TMType.regular(TMType.caption))
                }
                Spacer()
                if browserConnected, client.state.kind != nil, !client.connecting, client.connectionError == nil {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
                Button("Cancel") { secret = ""; dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(client.connecting)
                if mode == .session || mode == .apiKey {
                    Button("Connect") {
                        client.connect(secret, kind: mode == .apiKey ? .apiKey : .platform)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(secret.isEmpty || client.connecting)
                }
            }
        }
        .padding(20)
        .frame(width: 700, height: 610)
        .interactiveDismissDisabled(client.connecting)
        .onAppear {
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.bundleID) == nil { browser = .safari }
        }
        .onChange(of: mode) { _ in
            secret = ""; webToken = nil; webError = nil; browserConnected = false
            client.clearConnectionError()
        }
        .onChange(of: client.connecting) { connecting in
            guard !connecting else { return }
            if client.connectionError != nil {
                browserConnected = false
            } else if client.state.kind != nil {
                secret = ""
                if !browserConnected { dismiss() }
            }
        }
        .onDisappear { secret = ""; webToken = nil; importTask?.cancel() }
    }

    private func openBrowser() {
        webError = nil
        client.clearConnectionError()
        let selected = browser
        Task {
            do { try await DeepSeekBrowserSession.open(selected) }
            catch { webError = (error as? DeepSeekBrowserSession.Failure ?? .failed).localizedDescription }
        }
    }

    private func importBrowserSession() {
        guard !importing, !client.connecting else { return }
        webError = nil
        client.clearConnectionError()
        importing = true
        let selected = browser
        importTask = Task {
            defer { importing = false }
            do {
                let credential = try await DeepSeekBrowserSession.read(selected)
                guard !Task.isCancelled else { return }
                browserConnected = true
                client.connect(credential.secret, kind: .platform)
            } catch {
                guard !Task.isCancelled else { return }
                webError = (error as? DeepSeekBrowserSession.Failure ?? .failed).localizedDescription
            }
        }
    }
}

/// A fresh, nonpersistent web session. Only userToken from the exact Platform
/// origin is read; no browser profile, password field, or third-party cookie is inspected.
struct DeepSeekLoginWebView: NSViewRepresentable {
    let onToken: (String) -> Void
    let onError: (String) -> Void
    let onBrowserRequired: () -> Void

    enum NavigationRoute: Equatable { case allow, browser, block }

    static func route(_ url: URL?, newWindow: Bool) -> NavigationRoute {
        if newWindow, url?.absoluteString == "about:blank" { return .browser }
        guard let url, url.scheme == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, let host = url.host else { return .block }
        if host == "accounts.google.com" { return .browser }
        guard host == "deepseek.com" || host.hasSuffix(".deepseek.com") else { return .block }
        return newWindow ? .browser : .allow
    }

    static func isPlatformOrigin(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == "https" && url.host == "platform.deepseek.com"
            && (url.port == nil || url.port == 443) && url.user == nil && url.password == nil
    }

    static func allowsSubframe(_ url: URL?) -> Bool {
        guard let url else { return false }
        // about: and blob: frames inherit the parent's origin, so they open nothing new.
        return ["https", "about", "blob"].contains(url.scheme?.lowercased() ?? "")
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onToken: onToken, onError: onError, onBrowserRequired: onBrowserRequired)
    }
    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        context.coordinator.webView = view
        view.load(URLRequest(url: URL(string: DeepSeekBilling.platformOrigin)!))
        context.coordinator.start()
        return view
    }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.timer?.invalidate()
        nsView.stopLoading()
        nsView.navigationDelegate = nil
        nsView.uiDelegate = nil
        coordinator.webView = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        weak var webView: WKWebView?
        var timer: Timer?
        private var lastToken: String?
        private var reading = false
        private var routedToBrowser = false
        let onToken: (String) -> Void
        let onError: (String) -> Void
        let onBrowserRequired: () -> Void
        init(onToken: @escaping (String) -> Void, onError: @escaping (String) -> Void,
             onBrowserRequired: @escaping () -> Void) {
            self.onToken = onToken; self.onError = onError; self.onBrowserRequired = onBrowserRequired
        }
        func start() {
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.readToken() }
            }
        }
        private func readToken() {
            guard !reading, let webView, DeepSeekLoginWebView.isPlatformOrigin(webView.url) else { return }
            reading = true
            webView.evaluateJavaScript("location.origin === 'https://platform.deepseek.com' ? localStorage.getItem('userToken') : null") { [weak self] value, _ in
                guard let self else { return }
                self.reading = false
                guard DeepSeekLoginWebView.isPlatformOrigin(self.webView?.url), let raw = value as? String,
                      let candidate = try? DeepSeekBilling.Credential.make(raw, kind: .platform),
                      candidate.secret != self.lastToken else { return }
                self.lastToken = candidate.secret
                self.onToken(candidate.secret)
            }
        }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            let url = navigationAction.request.url
            guard navigationAction.targetFrame?.isMainFrame != false else {
                decisionHandler(DeepSeekLoginWebView.allowsSubframe(url) ? .allow : .cancel)
                return
            }
            switch DeepSeekLoginWebView.route(url, newWindow: navigationAction.targetFrame == nil) {
            case .allow: decisionHandler(.allow)
            case .browser:
                decisionHandler(.cancel)
                useBrowser()
            case .block:
                onError("External navigation blocked. Use Browser sign-in.")
                decisionHandler(.cancel)
            }
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if DeepSeekLoginWebView.route(navigationAction.request.url, newWindow: true) == .browser { useBrowser() }
            return nil
        }
        private func useBrowser() {
            guard !routedToBrowser else { return }
            routedToBrowser = true
            // Start afresh on the Platform root in a real browser. Do not
            // forward an OAuth URL/state belonging to this ephemeral webview.
            DispatchQueue.main.async { [weak self] in self?.onBrowserRequired() }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { readToken() }
        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
            if navigationResponse.isForMainFrame, let response = navigationResponse.response as? HTTPURLResponse,
               response.statusCode >= 400 {
                onError("DeepSeek sign-in returned HTTP \(response.statusCode). Platform Session remains available.")
            }
            decisionHandler(.allow)
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { onError("DeepSeek sign-in page could not be loaded.") }
        }
    }
}
