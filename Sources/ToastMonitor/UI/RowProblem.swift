import SwiftUI

/// Why a popover row could not refresh, and what to do about it. Rows show
/// only a "?" button; the explanation opens in a popover on click.
struct RowProblem: Equatable {
    let title: String
    let detail: String
    /// The fix lives in Settings › Accounts; the popover offers to open it.
    var opensSettings = false
    /// Account key inside Settings › Accounts to expand when opening Settings.
    var accountKey: String? = nil

    /// A plain explanation of a client's error. `service` is the row's name
    /// as the user sees it.
    static func from(service: String, error: ServiceError, accountKey: String? = nil) -> RowProblem {
        func problem(_ title: String, _ detail: String, opensSettings: Bool = false) -> RowProblem {
            RowProblem(title: title, detail: detail, opensSettings: opensSettings, accountKey: accountKey)
        }
        switch error.kind {
        case .offline:
            return problem("\(service) can’t connect",
                           "This Mac appears to be offline or the service can’t be reached. "
                               + "The numbers shown are from the last successful update, and ToastMonitor "
                               + "tries again on its own.")
        case .keychain:
            return problem("\(service) login can’t be read",
                           "Keychain did not let ToastMonitor read the saved login. Unlock the "
                               + "login keychain or allow access when macOS asks, then refresh.")
        case .claudeLoginExpired:
            return problem("Claude login expired",
                           "Open Terminal and run claude. It signs in again as it starts, and "
                               + "ToastMonitor picks up the new login on its next refresh.")
        case .claudeLoginMissing:
            return problem("Claude login not found",
                           "Open Terminal and run claude /login, then refresh ToastMonitor.")
        case .grokLoginExpired:
            return problem("Grok login expired",
                           "Open Terminal and run grok. It renews the login as it starts, or asks "
                               + "you to sign in again if it can’t.")
        case .rejected, .redirected:
            return problem("\(service) sign-in needs attention",
                           "The saved login or key was refused or expired. Sign in again or replace the credentials "
                               + "in Settings › Accounts.",
                           opensSettings: true)
        case .notConfigured, .needsAPIKey, .rateLimited, .server, .other:
            return problem("\(service) couldn’t refresh",
                           error.message.trimmingCharacters(in: .whitespacesAndNewlines)
                               + "\n\nToastMonitor tries again on its own.")
        }
    }
}

/// The quiet "?" beside a row's name. Clicking it opens the explanation in
/// a popover anchored to the button, inside the panel.
struct RowProblemButton: View {
    let problem: RowProblem
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 12))
                .foregroundStyle(TMDesign.quiet)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(problem.title)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text(problem.title)
                    .font(.headline)
                Text(problem.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if problem.opensSettings {
                    Button("Open Settings…") {
                        showing = false
                        SettingsWindowController.shared.show(pane: .accounts, expandAccount: problem.accountKey)
                        NotificationCenter.default.post(name: PanelController.hideNotification, object: nil)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(14)
            .frame(width: 260, alignment: .leading)
        }
    }
}
