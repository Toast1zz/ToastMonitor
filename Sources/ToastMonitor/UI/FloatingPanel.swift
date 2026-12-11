import AppKit
import SwiftUI

/// Borderless status-item panel. Unlike `NSPopover`, this has no arrow, while
/// still using AppKit's popover material, shadow and current rendering.
private final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// The physical panel surface, built the way Tusi's `PanelContainerView` is:
/// the popover-material visual-effect view IS the window's root content
/// view, and its silhouette comes from a `maskImage`, not a layer border.
///
/// No outline is drawn: a hairline reads as a bright rim in dark mode, and
/// the system shadow already separates the panel. The mask also shapes the material itself (a parent layer mask only
/// clips ordinary drawing), so AppKit derives the window shadow from the
/// same rounded silhouette.
private final class PanelSurfaceView: NSVisualEffectView {
    init(cornerRadius: CGFloat) {
        super.init(frame: .zero)
        material = .popover
        blendingMode = .behindWindow
        state = .active

        // Clip SwiftUI content (and hover fills) to the same corner.
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        let diameter = cornerRadius * 2 + 1
        let mask = NSImage(size: NSSize(width: diameter, height: diameter), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: cornerRadius, left: cornerRadius,
                                      bottom: cornerRadius, right: cornerRadius)
        mask.resizingMode = .stretch
        maskImage = mask
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unused") }
}

/// Whether the panel's content is taller than the screen allows, so the panel
/// is held at its maximum height and the body has to scroll. The body's
/// viewport alone can't tell: while the panel animates taller to fit new
/// content, the content briefly overflows the still-short viewport.
@MainActor
final class PopoverPanelFit: ObservableObject {
    static let shared = PopoverPanelFit()
    @Published private(set) var heightLimited = false

    func update(natural: CGFloat, available: CGFloat) {
        let limited = natural > available + 1
        if heightLimited != limited { heightLimited = limited }
    }
}

@MainActor
final class PanelController: NSObject, NSWindowDelegate {
    private static let panelWidth = TMLayout.popoverWidth
    private static let cornerRadius: CGFloat = 20

    private let panel: FloatingPanel
    private weak var statusItem: NSStatusItem?
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var keyMonitor: Any?
    private var naturalContentHeight: CGFloat
    private var desiredHeight: CGFloat

    /// The most recently created PanelController (the app makes one; weak).
    private static weak var livePanel: PanelController?

    /// Whether the panel is visible. WindowManager checks this before
    /// NSApp.hide, which closes the panel without a visibility notification.
    static var isPanelVisible: Bool {
        livePanel?.isVisible ?? false
    }

    static let hideNotification = Notification.Name("tmPopoverHide")
    static let visibilityNotification = TMNotifications.popoverVisibility

    /// Settings key controlling whether the panel auto-closes when it loses
    /// focus (e.g. clicking another window or app). Default (unset) is
    /// "0" — stay open until the status button, Esc or the in-panel close
    /// affordance dismisses it.
    static let dismissOnResignKey = "popover_dismiss_on_resign"

    /// `true` restores the classic transient behavior: resigning key closes
    /// the panel. Read per event so toggling the setting applies immediately.
    static var dismissOnResign: Bool {
        Database.shared.setting(dismissOnResignKey) == "1"
    }

    init<Content: View>(statusItem: NSStatusItem, content: Content, size: NSSize) {
        self.statusItem = statusItem
        self.naturalContentHeight = size.height
        self.desiredHeight = size.height
        self.panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0,
                                width: Self.panelWidth, height: size.height),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()
        Self.livePanel = self

        panel.delegate = self
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // Match Tusi's native floating-panel structure: the panel itself owns
        // the elevation and the rounded root content view owns the alpha mask.
        // With no rectangular wrapper behind it, AppKit's shadow follows the
        // actual rounded surface instead of producing the former corner block.
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .utilityWindow
        panel.isExcludedFromWindowsMenu = true

        let surface = PanelSurfaceView(cornerRadius: Self.cornerRadius)
        surface.frame = panel.contentRect(forFrameRect: panel.frame)
        surface.autoresizingMask = [.width, .height]

        let measuredContent = content.environment(\.popoverNaturalHeightChange) {
            [weak self] height in
            Task { @MainActor [weak self] in
                self?.applyMeasuredContentSize(naturalHeight: height)
            }
        }
        let hosting = NSHostingView(rootView: measuredContent)
        hosting.frame = surface.bounds
        hosting.autoresizingMask = [.width, .height]
        surface.addSubview(hosting)
        // The rounded surface must be the window's root content view. An
        // outer rectangular shadow host participates in WindowServer's
        // compositing and brings square corners back at the window edge.
        panel.contentView = surface

        observers.append(NotificationCenter.default.addObserver(
            forName: Self.hideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.dismiss() }
        })

        // Opt-in focus-loss dismissal (settings: "Close when clicking
        // elsewhere"). Observe both panel/child key resign and app deactivation
        // so opening a child `?` popover never strands the panel open when the
        // user later clicks another app or desktop window.
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let resignedWindowID = (note.object as? NSWindow).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, self.panel.isVisible,
                      Self.dismissOnResign else { return }
                let isOwnWindow = resignedWindowID == ObjectIdentifier(self.panel)
                    || self.panel.childWindows?.contains(where: { ObjectIdentifier($0) == resignedWindowID }) == true
                guard isOwnWindow else { return }
                // Let the status button's action own the toggle; closing here
                // first would turn the same click into an immediate reopen.
                if let buttonWindow = self.statusItem?.button?.window,
                   buttonWindow.frame.contains(NSEvent.mouseLocation) {
                    return
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.panel.isVisible else { return }
                    if self.panel.isKeyWindow || (self.panel.childWindows?.contains(where: { $0.isKeyWindow }) == true) {
                        return
                    }
                    self.dismiss()
                }
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.panel.isVisible, Self.dismissOnResign else { return }
                self.dismiss()
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didHideNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dismiss()
            }
        })

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, let self, self.panel.isKeyWindow else {
                return event
            }
            self.dismiss()
            return nil
        }
    }

    var isVisible: Bool { panel.isVisible }
    var panelContent: NSView? { panel.contentView }

    func toggle() {
        panel.isVisible ? dismiss() : show()
    }

    private func show() {
        guard !panel.isVisible else { return }
        position()
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.alphaValue = 1
        } else {
            panel.animator().alphaValue = 1
        }
        NotificationCenter.default.post(name: Self.visibilityNotification, object: true)
    }

    private func dismiss() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        NotificationCenter.default.post(name: Self.visibilityNotification, object: false)
    }

    private func position() {
        let screen = statusItem?.button?.window?.screen
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
        guard let screen else { return }
        let visible = screen.visibleFrame
        var x = visible.midX - Self.panelWidth / 2
        if let buttonWindow = statusItem?.button?.window,
           buttonWindow.screen == screen,
           screen.frame.intersects(buttonWindow.frame) {
            x = buttonWindow.frame.midX - Self.panelWidth / 2
        }
        x = min(max(x, visible.minX + 8), visible.maxX - Self.panelWidth - 8)
        let height = Self.clampedHeight(
            natural: naturalContentHeight,
            available: visible.height - 12
        )
        PopoverPanelFit.shared.update(natural: naturalContentHeight, available: visible.height - 12)
        desiredHeight = height
        panel.setFrame(
            NSRect(x: x, y: visible.maxY - 6 - height,
                   width: Self.panelWidth, height: height),
            display: false
        )
    }

    private func applyMeasuredContentSize(naturalHeight: CGFloat) {
        naturalContentHeight = naturalHeight
        let screen = statusItem?.button?.window?.screen ?? panel.screen ?? NSScreen.main
        let available = (screen?.visibleFrame.height ?? 800) - 12
        let target = Self.clampedHeight(natural: naturalHeight, available: available)
        PopoverPanelFit.shared.update(natural: naturalHeight, available: available)
        guard abs(desiredHeight - target) > 1 else { return }
        desiredHeight = target
        guard panel.isVisible else { return }

        var frame = panel.frame
        let top = frame.maxY
        frame.size = NSSize(width: Self.panelWidth, height: target)
        frame.origin.y = top - target
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(frame, display: true)
        }
    }

    /// Short pages keep their natural height; only over-tall pages are
    /// constrained to the visible screen.
    nonisolated static func clampedHeight(natural: CGFloat,
                                          available: CGFloat) -> CGFloat {
        min(natural, max(1, available))
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }
}
