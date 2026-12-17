import XCTest
import AppKit
@testable import ToastMonitor

@MainActor
final class SettingsWindowTests: XCTestCase {
    /// Opening Settings measures every pane before the window appears; that
    /// pass must not decide which pane opens (it ended on Updates).
    func testFirstOpenRestoresTheLastViewedPane() {
        let controller = SettingsWindowController.shared
        let suiteName = "tm-settings-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        controller.defaults = defaults
        controller.activatesAppOnShow = false
        defer {
            NSApp.windows.first { $0.toolbar?.identifier == "ToastMonitor.Settings" }?.close()
            controller.defaults = .standard
            controller.activatesAppOnShow = true
            defaults.removePersistentDomain(forName: suiteName)
        }

        defaults.set(SettingsPane.sources.rawValue, forKey: "settingsLastPane")
        controller.show()
        let window = NSApp.windows.first { $0.toolbar?.identifier == "ToastMonitor.Settings" }
        XCTAssertEqual(window?.title, SettingsPane.sources.title)
        XCTAssertEqual(defaults.string(forKey: "settingsLastPane"), SettingsPane.sources.rawValue)
        XCTAssertEqual(window?.contentView?.subviews.isEmpty, false)
        window?.close()

        controller.show()
        let reopenedWindow = NSApp.windows.first { $0.toolbar?.identifier == "ToastMonitor.Settings" }
        XCTAssertTrue(reopenedWindow?.isVisible == true)
        XCTAssertEqual(reopenedWindow?.title, SettingsPane.sources.title)
        XCTAssertEqual(reopenedWindow?.contentView?.subviews.isEmpty, false)
        reopenedWindow?.close()
    }
}

import SwiftUI

extension SettingsWindowTests {
    func testShortSourcesPaneScrollsAndAcceptsKeyboardFocus() throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: SettingsPaneView(pane: .sources, viewportHeight: 260))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        func descend(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(descend) }
        let scroll = try XCTUnwrap(descend(host).compactMap { $0 as? NSScrollView }.first {
            ($0.documentView?.bounds.height ?? 0) > $0.contentSize.height
        })
        let doc = try XCTUnwrap(scroll.documentView)
        let start = scroll.contentView.bounds.origin.y
        scroll.contentView.scroll(to: NSPoint(x: 0, y: doc.isFlipped ? doc.bounds.height - scroll.contentSize.height : 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertNotEqual(scroll.contentView.bounds.origin.y, start)
        let fields = descend(host).compactMap { $0 as? NSTextField }.filter { $0.isEditable }
        let field = try XCTUnwrap(fields.last)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertNotNil(field.currentEditor())
        window.makeFirstResponder(nil)
    }
}
