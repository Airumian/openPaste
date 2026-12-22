import AppKit

final class SettingsWindow: NSWindow {
    func present() {
        if NSApp.isHidden { NSApp.unhide(nil) }
        if isMiniaturized { deminiaturize(nil) }
        NSApp.activate()
        makeKeyAndOrderFront(nil)
        // The app can still be inactive while activation is pending.
        orderFrontRegardless()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Settings are already visible. Consume the command so it never reaches
        // the responder's unhandled-key beep. Shortcut recording runs before this.
        if AppShortcut.openSettings.matches(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
}
