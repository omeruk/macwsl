import AppKit
import SwiftUI

/// One terminal window. AppKit owns the window and its title bar; SwiftUI draws everything
/// inside it, including the tab strip in the title bar area.
///
/// The window has an empty toolbar with the unified compact style, so that AppKit sizes the
/// title bar and centers the traffic lights without the app moving them. The content view
/// extends under the title bar (`fullSizeContentView`), and the SwiftUI tab strip is drawn in
/// that area, starting after the traffic lights.
@MainActor
final class TerminalWindowController: NSWindowController, NSWindowDelegate {
    let model: WindowModel
    /// Called when the window has closed, so that the app can release it.
    var onClose: ((TerminalWindowController) -> Void)?
    var onNewWindow: (() -> Void)?

    init(settingsStore: SettingsStore, distributions: any DistributionProvider) {
        model = WindowModel(
            settingsStore: settingsStore, distributions: distributions, mac: MacReach())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.minSize = NSSize(width: 480, height: 280)
        let toolbar = NSToolbar(identifier: "maw.window")
        toolbar.showsBaselineSeparator = false
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        super.init(window: window)

        model.host = self
        window.delegate = self
        window.contentView = NSHostingView(rootView: WindowRootView(model: model))
        window.setFrameAutosaveName("maw.terminal")
        updateTitleBarMetrics()
        applyChrome()
        model.start()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Reads the title bar's height and the traffic lights' extent from AppKit.
    func updateTitleBarMetrics() {
        guard let window else { return }
        let height = window.frame.height - window.contentLayoutRect.height
        if height > 0 {
            model.titleBarHeight = height
        }
        if window.styleMask.contains(.fullScreen) {
            model.trafficLightsWidth = 0
        } else if let zoom = window.standardWindowButton(.zoomButton) {
            model.trafficLightsWidth = zoom.frame.maxX + 12
        }
    }

    /// Applies the chrome colors that AppKit draws: the window background and its translucency.
    /// Called when the settings or the previewed theme change.
    func applyChrome() {
        guard let window else { return }
        let translucent = model.settings.backgroundOpacity < 1
        window.isOpaque = !translucent
        window.backgroundColor = translucent ? .clear : model.chrome.background.nsColor
    }

    // MARK: NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        updateTitleBarMetrics()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        updateTitleBarMetrics()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        updateTitleBarMetrics()
    }

    /// The distributions screen counts as visible only while its window is on screen, so that
    /// a minimized or covered window, or a hidden app, reads no figures.
    func updateVisibility() {
        guard let window else { return }
        model.isWindowVisible = Self.isVisible(
            window.occlusionState, miniaturized: window.isMiniaturized)
    }

    static func isVisible(_ occlusion: NSWindow.OcclusionState, miniaturized: Bool) -> Bool {
        occlusion.contains(.visible) && !miniaturized
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        updateVisibility()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        updateVisibility()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        updateVisibility()
    }

    /// The window closes once its sessions have said what runs in them, after a question if
    /// a program runs (`WindowModel.requestCloseWindow()`).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        model.requestCloseWindow()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        model.shutDown()
        onClose?(self)
    }

    // MARK: Commands from the menu bar

    @objc func performMenuCommand(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? CommandBox else { return }
        model.perform(box.id)
    }
}

extension TerminalWindowController: WindowHost {
    func confirm(_ confirmation: Confirmation) async -> Bool {
        guard let window else { return false }
        let alert = Self.alert(for: confirmation)
        if window.attachedSheet != nil {
            return alert.runModal() == .alertFirstButtonReturn
        }
        let response = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response)
            }
        }
        return response == .alertFirstButtonReturn
    }

    static func alert(for confirmation: Confirmation) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = confirmation.message
        alert.informativeText = confirmation.detail
        alert.accessoryView = confirmation.text.map(scrollingText)
        alert.addButton(withTitle: confirmation.confirmTitle)
        alert.addButton(withTitle: "Cancel")
        return alert
    }

    /// `text` in a box of a fixed size, which scrolls, so that the buttons stay on the screen.
    private static func scrollingText(_ text: String) -> NSScrollView {
        let box = NSTextView.scrollableTextView()
        box.frame = NSRect(x: 0, y: 0, width: 380, height: 90)
        box.borderType = .bezelBorder
        box.scrollerStyle = .legacy  // Always visible: there can be more to read.
        if let view = box.documentView as? NSTextView {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byCharWrapping
            view.textStorage?.setAttributedString(
                NSAttributedString(
                    string: text,
                    attributes: [
                        .paragraphStyle: style, .foregroundColor: NSColor.textColor,
                        .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                    ]))
            view.isEditable = false
        }
        return box
    }

    func report(failure message: String, detail: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = detail
        alert.beginSheetModal(for: window)
    }

    func closeWindow() {
        window?.delegate = nil
        model.shutDown()
        window?.close()
        onClose?(self)
    }

    func focusTerminal(_ view: NSView) {
        guard let window, view.window === window, window.firstResponder !== view else { return }
        window.makeFirstResponder(view)
    }

    func openNewWindow() {
        onNewWindow?()
    }

    func chromeDidChange() {
        applyChrome()
    }

    func setWindowTitle(_ title: String) {
        if window?.title != title {
            window?.title = title
        }
    }
}

/// A terminal window as the app opens it, with its model, for the measurement harness of
/// phase 11c (`Tests/FiguresHarness`).
@MainActor
package func makeTerminalWindow(
    settingsStore: SettingsStore, distributions: any DistributionProvider
) -> (controller: NSWindowController, model: WindowModel) {
    let controller = TerminalWindowController(
        settingsStore: settingsStore, distributions: distributions)
    return (controller, controller.model)
}

/// Wraps a command identifier for `NSMenuItem.representedObject`.
final class CommandBox: NSObject {
    let id: CommandID

    init(_ id: CommandID) {
        self.id = id
    }
}
