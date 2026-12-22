import AppKit
import Combine
import SwiftUI

/// Owns the dashboard window (single instance, close = hide).
@MainActor
final class WindowManager {
    static let shared = WindowManager()
    private var window: NSWindow?
    private var toolbarController: DashboardToolbarController?
    private var pageController: DashboardPageController?
    private nonisolated(unsafe) var closeObserver: NSObjectProtocol?
    private nonisolated(unsafe) var appVisibilityObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var windowVisibilityObservers: [NSObjectProtocol] = []
    private var lastTab: DashboardView.Tab = .overview
    var activatesAppOnShow = true

    var isVisible: Bool { window?.isVisible ?? false }

    private init() {
        let hideObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didHideNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.window != nil else { return }
                NotificationCenter.default.post(name: Self.visibilityNotification, object: false)
            }
        }
        let unhideObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didUnhideNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let w = self.window, w.isVisible, !w.isMiniaturized else { return }
                NotificationCenter.default.post(name: Self.visibilityNotification, object: true)
            }
        }
        appVisibilityObservers = [hideObs, unhideObs]
    }

    nonisolated static let visibilityNotification = TMNotifications.dashboardVisibility

    /// Setting key: "1" (default) shows a Dock icon while the dashboard is
    /// open; "0" keeps the app a pure menu-bar accessory even then.
    static let dockIconSetting = "dock_icon_on_dashboard"

    static var dockIconEnabled: Bool {
        Database.shared.setting(dockIconSetting) ?? "1" == "1"
    }

    /// The dashboard is a visible app window, so opening it promotes the app
    /// to a regular (Dock) application; closing or hiding demotes back to a
    /// menu-bar accessory. Guarding on the current policy makes repeated
    /// show/hide cheap and avoids AppKit policy churn.
    private func setDockPresence(_ visible: Bool, excluding closingWindow: NSWindow? = nil) {
        applyPolicy(showDock: visible && Self.dockIconEnabled, excluding: closingWindow)
    }

    /// Applies the Dock policy for the current window visibility and the
    /// given Dock-icon preference (the setting itself is persisted by the
    /// caller, so this never blocks on a database read).
    func applyDockIconSetting(_ enabled: Bool) {
        applyPolicy(showDock: (window?.isVisible ?? false) && enabled)
    }

    private func applyPolicy(showDock: Bool, excluding closingWindow: NSWindow? = nil) {
        // The main menu is built once and keeps Cmd+W/Cmd+Q/Edit working even
        // when the Dock icon is disabled (accessory apps get no menu bar, but
        // the menu's key equivalents still route through the app).
        ensureMainMenu()
        let target: NSApplication.ActivationPolicy = showDock ? .regular : .accessory
        guard NSApp.activationPolicy() != target else { return }
        if target == .regular {
            NSApp.setActivationPolicy(.regular)
        } else {
            NSApp.setActivationPolicy(.accessory)
            // Only hide when no other visible regular window (such as Settings)
            // is open, otherwise closing the Dashboard would unexpectedly hide it.
            let hasOtherVisibleWindow = NSApp.windows.contains {
                $0 !== window && $0 !== closingWindow && $0.isVisible && !($0 is NSPanel) && $0.className != "NSStatusBarWindow"
            }
            if !hasOtherVisibleWindow {
                // NSApp.hide closes the popover panel without a visibility notification.
                // Post `false` first, or AppState/CollectorEngine keep running in
                // foreground mode (1s timer, every quota client polling).
                if PanelController.isPanelVisible {
                    NotificationCenter.default.post(name: TMNotifications.popoverVisibility, object: false)
                }
                NSApp.hide(nil)
            }
        }
    }

    /// Builds the standard application menu once. Built at launch (not only
    /// when the dashboard opens) so its key equivalents — Cmd+V/C/X in the
    /// popover's secure fields, Cmd+W, Cmd+Q — resolve even in accessory
    /// mode where the menu bar itself is hidden.
    func ensureMainMenu() {
        let application = NSApplication.shared
        guard application.mainMenu == nil else { return }
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "About ToastMonitor",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(withTitle: "Settings…",
                                           action: #selector(SettingsWindowController.showSettings(_:)),
                                           keyEquivalent: ",")
        settingsItem.target = SettingsWindowController.shared
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide ToastMonitor",
                        action: #selector(NSApplication.hide(_:)),
                        keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit ToastMonitor",
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")

        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileItem.submenu = fileMenu
        fileMenu.addItem(withTitle: "Close Window",
                         action: #selector(NSWindow.performClose(_:)),
                         keyEquivalent: "w")

        // Cmd+C/V/X/A and Undo/Redo resolve through the responder chain; the
        // dashboard's SwiftUI text fields need these menu items to exist.
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "Minimize",
                           action: #selector(NSWindow.performMiniaturize(_:)),
                           keyEquivalent: "m")

        application.mainMenu = mainMenu
    }

    func toggle() {
        if let window, window.isVisible {
            window.orderOut(nil)
            releaseWindow(window)
            if activatesAppOnShow { setDockPresence(false) }
            NotificationCenter.default.post(name: Self.visibilityNotification, object: false)
        } else {
            show()
        }
    }

    private static let defaultContentSize = NSSize(width: 1040, height: 780)
    /// Minimum usable dashboard width/height; keeps the original ~1.28:1
    /// landscape proportion while preserving card readability and full bottom
    /// margin on Performance and Analysis.
    private static let minimumContentSize = NSSize(width: 960, height: 750)
    private static let titlebarAllowance: CGFloat = 32

    func show(tab: DashboardView.Tab? = nil) {
        if activatesAppOnShow { setDockPresence(true) }
        if let window {
            if activatesAppOnShow {
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            } else {
                window.orderFront(nil)
            }
            NotificationCenter.default.post(name: Self.visibilityNotification, object: true)
            if let tab {
                pageController?.select(tab)
                toolbarController?.select(tab)
            }
            return
        }

        let initialTab = tab ?? lastTab
        lastTab = initialTab
        let pageController = DashboardPageController(initialTab: initialTab)
        let window = NSWindow(contentViewController: pageController)
        window.title = "ToastMonitor"
        // The page tabs are the centered toolbar identity. Repeating the app
        // name immediately beside them makes the native group look offset.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // The regular unified toolbar lets macOS 26/27 supply its native
        // floating Liquid Glass geometry and current control height.
        window.toolbarStyle = .unified
        // Wide enough for four metric tiles and two side-by-side cards, and
        // short enough to sit comfortably on a laptop screen; the pages
        // scroll. Never taller than the screen.
        let visibleFrame = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        window.setContentSize(NSSize(
            width: min(Self.defaultContentSize.width, visibleFrame.width),
            height: min(Self.defaultContentSize.height, visibleFrame.height - Self.titlebarAllowance)))
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.contentMinSize = Self.minimumContentSize
        window.center()
        // v3: the default shrank, and a remembered v2 frame would keep
        // reopening at the old large size, so the size memory starts over
        // once at the new default.
        if activatesAppOnShow {
            window.setFrameAutosaveName("ToastMonitorDashboard.v3")
        }
        // A frame remembered from when the minimum was lower.
        let restored = window.contentRect(forFrameRect: window.frame).size
        if restored.width < Self.minimumContentSize.width || restored.height < Self.minimumContentSize.height {
            window.setContentSize(NSSize(width: max(restored.width, Self.minimumContentSize.width),
                                         height: max(restored.height, Self.minimumContentSize.height)))
        }
        // Build and lay out every page before the window appears. This
        // moves each SwiftUI page's one-time construction cost out of toolbar
        // clicks, so the native tab island never shares a frame with Charts,
        // forms or the annual activity grid being initialized.
        pageController.prepareAllPages()
        let toolbarController = DashboardToolbarController(initialTab: initialTab) {
            [weak pageController] tab in
            pageController?.select(tab)
        }
        pageController.selectionDidChange = { [weak toolbarController] tab in
            toolbarController?.select(tab)
        }
        window.toolbar = toolbarController.toolbar
        self.toolbarController = toolbarController
        self.pageController = pageController
        self.window = window
        // The close button (or Cmd-W) closes the window without going through
        // toggle(); release the cached SwiftUI trees on either path.
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window else { return }
                self.releaseWindow(window)
                if self.activatesAppOnShow {
                    self.setDockPresence(false, excluding: window)
                }
                NotificationCenter.default.post(name: Self.visibilityNotification, object: false)
            }
        }
        let miniObs = NotificationCenter.default.addObserver(
            forName: NSWindow.didMiniaturizeNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, self.window === window else { return }
                NotificationCenter.default.post(name: Self.visibilityNotification, object: false)
            }
        }
        let deminiObs = NotificationCenter.default.addObserver(
            forName: NSWindow.didDeminiaturizeNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, self.window === window, !NSApp.isHidden else { return }
                NotificationCenter.default.post(name: Self.visibilityNotification, object: true)
            }
        }
        windowVisibilityObservers = [miniObs, deminiObs]
        if activatesAppOnShow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            window.orderFront(nil)
        }
        NotificationCenter.default.post(name: Self.visibilityNotification, object: true)
    }

    private func releaseWindow(_ closingWindow: NSWindow) {
        guard window === closingWindow else { return }
        if let selectedTab = pageController?.selectedTab {
            lastTab = selectedTab
        }
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
        for obs in windowVisibilityObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        windowVisibilityObservers.removeAll()
        pageController?.releaseHosts()
        closingWindow.contentViewController = nil
        closingWindow.toolbar = nil
        window = nil
        pageController = nil
        toolbarController = nil
    }

    /// Test-only command-line capture used by the UI verification hook. The
    /// theme frame includes the titlebar and toolbar, unlike the existing
    /// off-screen DashboardView renderer.
    @discardableResult
    func captureWindow(to path: String) -> Bool {
        guard let window,
              let frameView = window.contentView?.superview else { return false }
        frameView.layoutSubtreeIfNeeded()
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else {
            return false
        }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            return false
        }
        do {
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Hermetic performance hook: drive the same notification path as the
    /// toolbar, then force AppKit/SwiftUI to finish layout and drawing. This
    /// measures the main-thread work that can block the native tab animation.
    func benchmarkSwitch(to tab: DashboardView.Tab) -> TimeInterval? {
        guard let window, let contentView = window.contentView,
              let pageController else { return nil }
        let start = CFAbsoluteTimeGetCurrent()
        pageController.select(tab)
        contentView.layoutSubtreeIfNeeded()
        contentView.displayIfNeeded()
        return CFAbsoluteTimeGetCurrent() - start
    }

    deinit {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        for obs in appVisibilityObservers { NotificationCenter.default.removeObserver(obs) }
        for obs in windowVisibilityObservers { NotificationCenter.default.removeObserver(obs) }
    }

}

/// A system toolbar item group. On macOS 27 the `.tabs` role is what gives
/// Activity Monitor its continuous outer glass capsule and morphing selected
/// glass island; putting an `NSSegmentedControl` in an arbitrary toolbar item
/// only produces the legacy divided bezel.
@MainActor
private final class DashboardToolbarController: NSObject, NSToolbarDelegate {
    private static let tabsIdentifier = NSToolbarItem.Identifier("ToastMonitor.DashboardTabs")
    private static let refreshIdentifier = NSToolbarItem.Identifier("ToastMonitor.Refresh")

    private var selectionGeneration = 0
    private let selectionHandler: (DashboardView.Tab) -> Void
    private var refreshItem: NSToolbarItem?
    private var refreshCancellable: AnyCancellable?

    /// The centered group is the macOS 14+ identity (Liquid Glass on 26/27).
    /// macOS 13 crashes inside `NSToolbarView _centeredItemViewers` when a
    /// grouped item is centered (NSCalendarDate decode during layout), so
    /// Ventura gets a plain item hosting an NSSegmentedControl instead.
    private(set) lazy var tabsGroup: NSToolbarItemGroup = {
        let titles = DashboardView.Tab.allCases.map(\.rawValue)
        let group = NSToolbarItemGroup(
            itemIdentifier: Self.tabsIdentifier,
            titles: titles,
            selectionMode: .selectOne,
            labels: titles,
            target: self,
            action: #selector(selectionChanged(_:))
        )
        group.label = "Dashboard Page"
        group.paletteLabel = "Dashboard Page"
        group.isNavigational = true
        group.controlRepresentation = .expanded
        group.selectedIndex = initialTabIndex
        if #available(macOS 27.0, *) {
            group.role = .tabs
        }
        return group
    }()

    /// macOS 13 fallback: an ungrouped item whose view is an
    /// NSSegmentedControl. The 14+ path keeps `tabsGroup`; this exists only
    /// on Ventura where centered groups crash.
    private(set) lazy var tabsItem: NSToolbarItem = {
        let item = NSToolbarItem(itemIdentifier: Self.tabsIdentifier)
        let control = NSSegmentedControl(
            labels: DashboardView.Tab.allCases.map(\.rawValue),
            trackingMode: .selectOne,
            target: self,
            action: #selector(legacySelectionChanged(_:))
        )
        control.selectedSegment = initialTabIndex
        item.view = control
        item.label = "Dashboard Page"
        item.paletteLabel = "Dashboard Page"
        return item
    }()

    private(set) lazy var toolbar: NSToolbar = {
        let toolbar = NSToolbar(identifier: "ToastMonitor.DashboardToolbar")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconOnly
        if #available(macOS 14.0, *) {
            toolbar.centeredItemIdentifiers = [Self.tabsIdentifier]
        }
        return toolbar
    }()

    private let initialTab: DashboardView.Tab
    private var initialTabIndex: Int {
        DashboardView.Tab.allCases.firstIndex(of: initialTab) ?? 0
    }

    init(initialTab: DashboardView.Tab,
         selectionHandler: @escaping (DashboardView.Tab) -> Void) {
        self.initialTab = initialTab
        self.selectionHandler = selectionHandler
        super.init()
        self.refreshCancellable = AppState.shared.$manualRefreshing
            .receive(on: DispatchQueue.main)
            .sink { [weak self] refreshing in
                self?.refreshItem?.isEnabled = !refreshing
                self?.refreshItem?.toolTip = refreshing ? "Refreshing data…" : "Refresh data (⌘R)"
            }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.tabsIdentifier, Self.refreshIdentifier]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.tabsIdentifier, Self.refreshIdentifier]
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch itemIdentifier {
        case Self.tabsIdentifier:
            if #available(macOS 14.0, *) {
                return tabsGroup
            } else {
                return tabsItem
            }
        case Self.refreshIdentifier:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "Refresh"
            item.paletteLabel = "Refresh"
            item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh data")
            item.target = self
            item.action = #selector(refreshData(_:))
            item.autovalidates = false
            item.isEnabled = !AppState.shared.manualRefreshing
            item.toolTip = AppState.shared.manualRefreshing ? "Refreshing data…" : "Refresh data (⌘R)"
            refreshItem = item
            return item
        default:
            return nil
        }
    }

    @objc private func selectionChanged(_ sender: NSToolbarItemGroup) {
        let tabs = DashboardView.Tab.allCases
        guard tabs.indices.contains(sender.selectedIndex) else { return }
        let selected = tabs[sender.selectedIndex]
        selectionGeneration += 1
        let generation = selectionGeneration

        // Let AppKit commit the native tab island's selection transaction
        // before SwiftUI tears down and builds a whole dashboard page. Doing
        // both inside the toolbar action blocked the first frames of the
        // Liquid Glass animation even on fast Apple silicon.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.selectionGeneration == generation else { return }
            self.selectionHandler(selected)
        }
    }

    @objc private func legacySelectionChanged(_ sender: NSSegmentedControl) {
        let tabs = DashboardView.Tab.allCases
        guard tabs.indices.contains(sender.selectedSegment) else { return }
        selectionHandler(tabs[sender.selectedSegment])
    }

    @objc private func refreshData(_ sender: Any?) {
        AppState.shared.refreshAllSources()
    }

    /// Cmd+1…5 change the page without going through the
    /// toolbar action, so the highlight has to follow. It must move on the
    /// control that is actually in the toolbar: touching `tabsGroup` on
    /// Ventura would only instantiate the unused 14+ item.
    func select(_ tab: DashboardView.Tab) {
        selectionGeneration &+= 1
        guard let index = DashboardView.Tab.allCases.firstIndex(of: tab) else { return }
        if #available(macOS 14.0, *) {
            guard tabsGroup.selectedIndex != index else { return }
            tabsGroup.selectedIndex = index
        } else {
            guard let control = tabsItem.view as? NSSegmentedControl,
                  control.selectedSegment != index else { return }
            control.selectedSegment = index
        }
    }
}

/// The dashboard canvas is a Core Animation layer, so assigning a dynamic
/// NSColor before the view belongs to a window can freeze the wrong
/// appearance.  That is what produced the mixed state of a light toolbar over
/// a dark canvas.  Re-resolve the semantic color after AppKit has attached the
/// view and whenever the window appearance changes.
private final class DashboardRootView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshBackgroundColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBackgroundColor()
    }

    func refreshBackgroundColor() {
        guard wantsLayer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        }
    }
}

/// Which page is showing. Pages read it when something happens and are told
/// when they are switched to, but it is deliberately not observable state:
/// as an environment value it re-evaluated all five pages, hidden charts
/// included, on every tab click, and that stalled the tab animation.
@MainActor
final class DashboardTabs {
    fileprivate(set) var active: DashboardView.Tab
    fileprivate let activated = PassthroughSubject<DashboardView.Tab, Never>()
    fileprivate init(_ active: DashboardView.Tab) { self.active = active }
}

private struct DashboardTabsKey: EnvironmentKey {
    static let defaultValue: DashboardTabs? = nil
}

extension EnvironmentValues {
    /// Nil outside the dashboard window, where the only page is always active.
    var dashboardTabs: DashboardTabs? {
        get { self[DashboardTabsKey.self] }
        set { self[DashboardTabsKey.self] = newValue }
    }
}

extension View {
    /// Runs `action` once the user has switched to `tab` and the tab
    /// animation is over, so reloading a chart never competes with it.
    /// Skipped when the user has already moved on.
    func onSettled(on tab: DashboardView.Tab, in tabs: DashboardTabs?,
                   perform action: @escaping @MainActor () -> Void) -> some View {
        onReceive(tabs?.activated.filter { $0 == tab }.eraseToAnyPublisher()
                  ?? Empty().eraseToAnyPublisher()) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                if tabs?.active == tab { action() }
            }
        }
    }
}

/// Keeps one mounted hosting controller per page. Switching changes
/// visibility only; it never reconstructs or reattaches a large SwiftUI tree
/// inside the toolbar's click event.
///
/// Internal (not private): the --render-dashboard screenshot hook in
/// ToastMonitorApp.swift builds one off-screen so it renders through the
/// exact same page-hosting machinery the real window uses, rather than a
/// separate SwiftUI reimplementation that could visually drift from it.
@MainActor
final class DashboardPageController: NSViewController {
    private(set) var analysisReadyForCapture = false
    private let initialTab: DashboardView.Tab
    private(set) var selectedTab: DashboardView.Tab
    private let tabs: DashboardTabs
    private var hosts: [DashboardView.Tab: NSViewController] = [:]
    private weak var visibleHost: NSViewController?
    private nonisolated(unsafe) var keyMonitor: Any?
    var selectionDidChange: ((DashboardView.Tab) -> Void)?

    init(initialTab: DashboardView.Tab) {
        self.initialTab = initialTab
        self.selectedTab = initialTab
        self.tabs = DashboardTabs(initialTab)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unused") }

    override func loadView() {
        let root = DashboardRootView()
        root.wantsLayer = true
        root.refreshBackgroundColor()
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        attach(initialTab)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            guard let self,
                  event.window == self.view.window,
                  self.view.window?.attachedSheet == nil else { return event }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard modifiers == .command,
                  let raw = event.charactersIgnoringModifiers
            else { return event }
            // Cmd+1…5 switch pages; Cmd+R refreshes all sources; Cmd+W closes the window.
            // The menu-bar equivalent may not route when the Dock icon is disabled, so
            // handle Cmd+W here as a fallback.
            if let number = Int(raw),
               (1...DashboardView.Tab.allCases.count).contains(number) {
                let tab = DashboardView.Tab.allCases[number - 1]
                self.select(tab)
                return nil
            }
            if raw.lowercased() == "r" {
                AppState.shared.refreshAllSources()
                return nil
            }
            if raw.lowercased() == "w" {
                self.view.window?.performClose(nil)
                return nil
            }
            return event
        }
    }

    func select(_ tab: DashboardView.Tab) {
        guard tab != selectedTab else { return }
        selectedTab = tab
        tabs.active = tab
        show(tab)
        tabs.activated.send(tab)
        selectionDidChange?(tab)
    }

    private func attach(_ tab: DashboardView.Tab) {
        let next = host(for: tab)
        install(next)
        next.view.isHidden = false
        visibleHost = next
    }

    private func show(_ tab: DashboardView.Tab) {
        let next = host(for: tab)
        install(next)
        guard visibleHost !== next else { return }
        visibleHost?.view.isHidden = true
        next.view.isHidden = false
        visibleHost = next
    }

    private func install(_ controller: NSViewController) {
        guard controller.parent !== self else { return }
        addChild(controller)
        controller.view.frame = view.bounds
        controller.view.autoresizingMask = [.width, .height]
        controller.view.isHidden = true
        view.addSubview(controller.view)
    }

    private func host(for tab: DashboardView.Tab) -> NSViewController {
        if let existing = hosts[tab] { return existing }
        let page: AnyView
        switch tab {
        case .overview:
            page = AnyView(OverviewView())
        case .analysis:
            page = AnyView(UsageAnalysisView(readinessChanged: { [weak self] ready in
                self?.analysisReadyForCapture = ready
            }))
        case .performance:
            page = AnyView(PerformanceView())
        case .plans:
            page = AnyView(PlansView())
        case .sessions:
            page = AnyView(SessionsView())
        }
        let host = NSHostingController(rootView: page.environmentObject(AppState.shared)
            .environment(\.dashboardTabs, tabs))
        // The window owns its size; a page's ideal size must not resize it.
        host.sizingOptions = []
        hosts[tab] = host
        return host
    }

    func prepareAllPages() {
        view.layoutSubtreeIfNeeded()
        for tab in DashboardView.Tab.allCases {
            let controller = host(for: tab)
            install(controller)
            controller.view.frame = view.bounds
            controller.view.layoutSubtreeIfNeeded()
        }
        visibleHost?.view.isHidden = false
    }
    func releaseHosts() {
        for controller in hosts.values {
            controller.view.removeFromSuperview()
            controller.removeFromParent()
        }
        hosts.removeAll()
        visibleHost = nil
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }
}

/// Namespace for the dashboard's page enumeration. Page hosting and
/// switching live in DashboardPageController / DashboardToolbarController.
enum DashboardView {
    enum Tab: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case analysis = "Analysis"
        case performance = "Performance"
        case plans = "Plans"
        case sessions = "Sessions"

        var id: String { rawValue }
    }
}
