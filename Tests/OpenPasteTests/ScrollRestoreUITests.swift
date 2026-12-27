import AppKit
import SwiftUI
import XCTest

@testable import OpenPaste

@MainActor
final class ScrollRestoreUITests: XCTestCase {
    private func spin(_ seconds: TimeInterval = 0.3) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func fixture(count: Int = 200) throws -> ClipStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let rows = (0..<count).map { index in
            Clip(kind: .text, text: "Запись \(index)")
        }
        try ClipDatabase(dir: dir).save(clips: rows, pinboards: [], changed: [])
        return ClipStore(dir: dir)
    }

    private func makeController(
        for store: ClipStore, pasteboard: NSPasteboard = .general
    ) -> PanelController {
        let suite = "OpenPaste.ScrollRestoreUITests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let controller = PanelController(
            store: store, shortcuts: ShortcutStore(defaults: defaults), pasteboard: pasteboard)
        addTeardownBlock { @MainActor in controller.hide() }
        return controller
    }

    private func key(
        _ code: UInt16, flags: NSEvent.ModifierFlags = [], chars: String = ""
    ) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: chars,
            charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        var result: [NSScrollView] = []
        if let scroll = view as? NSScrollView { result.append(scroll) }
        for subview in view.subviews { result.append(contentsOf: scrollViews(in: subview)) }
        return result
    }

    private func visiblePanel() throws -> NSWindow {
        try XCTUnwrap(NSApp.windows.first { $0.level == .popUpMenu && $0.isVisible })
    }

    private func strip(in panel: NSWindow) throws -> NSScrollView {
        let scrolls = scrollViews(in: try XCTUnwrap(panel.contentView))
        return try XCTUnwrap(scrolls.first {
            ($0.documentView?.frame.height ?? 0) >= PanelMetrics.cardSize
        })
    }

    private func scrollStrip(_ panel: NSWindow, to x: CGFloat) throws {
        let scroll = try strip(in: panel)
        scroll.contentView.scroll(to: NSPoint(x: x, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        spin(0.15)
    }

    private func stripOffset(_ panel: NSWindow) throws -> CGFloat {
        try strip(in: panel).contentView.bounds.origin.x
    }

    func testScrollRestoresExactlyAfterReopen() throws {
        _ = NSApplication.shared
        let store = try fixture()
        let controller = makeController(for: store)
        let clips = controller.state.visibleClips(store)

        controller.show()
        spin(0.8)
        // Leading card 100 is cut off on the left by 73 pt.
        let x = PanelMetrics.stripPadding + 100 * PanelMetrics.cardStep + 73
        try scrollStrip(try visiblePanel(), to: x)

        controller.hide()
        XCTAssertEqual(controller.state.scrollPosition.anchor, clips[100].id)
        XCTAssertEqual(controller.state.scrollPosition.offset, 73, accuracy: 0.5)

        controller.show()
        spin(0.8)
        XCTAssertEqual(try stripOffset(try visiblePanel()), x, accuracy: 1)
    }

    func testScrollRestoresDeepInLongHistory() throws {
        _ = NSApplication.shared
        let store = try fixture(count: 1000)
        let controller = makeController(for: store)
        let clips = controller.state.visibleClips(store)
        XCTAssertEqual(clips.count, 1000)

        controller.show()
        spin(0.8)
        let panel = try visiblePanel()
        let x = PanelMetrics.stripPadding + 900 * PanelMetrics.cardStep + 40
        try scrollStrip(panel, to: x)
        controller.hide()
        XCTAssertEqual(controller.state.scrollPosition.anchor, clips[900].id)
        XCTAssertEqual(controller.state.scrollPosition.offset, 40, accuracy: 0.5)

        controller.show()
        spin(1.2)
        let reopened = try visiblePanel()
        XCTAssertEqual(try stripOffset(reopened), x, accuracy: 1)
        XCTAssertEqual(controller.state.cursor, clips[0].id)

        // ← on the first card jumps from deep in history back to the start.
        XCTAssertTrue(controller.handle(key(123)))
        spin(0.8)
        XCTAssertEqual(try stripOffset(reopened), 0, accuracy: 1)
        XCTAssertEqual(controller.state.cursor, clips[0].id)
    }

    func testPasteKeepsHistorySpotAndFirstArrowReturnsToStart() throws {
        _ = NSApplication.shared
        let store = try fixture()
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let controller = makeController(for: store, pasteboard: pb)
        let original = controller.state.visibleClips(store)
        let pasted = original[100]

        let oldMode = UserDefaults.standard.object(forKey: PasteMode.preference)
        UserDefaults.standard.set(PasteMode.clipboard.rawValue, forKey: PasteMode.preference)
        addTeardownBlock {
            if let oldMode {
                UserDefaults.standard.set(oldMode, forKey: PasteMode.preference)
            } else {
                UserDefaults.standard.removeObject(forKey: PasteMode.preference)
            }
        }

        controller.show()
        spin(0.8)
        controller.state.select(pasted.id)
        spin(0.8)
        let panel = try visiblePanel()
        // Selecting a far card centers it, leaving the viewport inside one of the preceding cards.
        let x = try stripOffset(panel)
        let leadingIndex = Int(floor((x - PanelMetrics.stripPadding) / PanelMetrics.cardStep))
        let leadingOffset =
            x - (PanelMetrics.stripPadding + CGFloat(leadingIndex) * PanelMetrics.cardStep)
        XCTAssertTrue((50..<100).contains(leadingIndex))

        // Enter pastes the selected card and moves it to the front of history.
        XCTAssertTrue(controller.handle(key(36)))
        spin(0.2)
        XCTAssertFalse(controller.state.isVisible)
        XCTAssertEqual(store.clips.first?.id, pasted.id)
        XCTAssertEqual(controller.state.scrollPosition.anchor, original[leadingIndex].id)
        XCTAssertEqual(
            controller.state.scrollPosition.offset, leadingOffset - PanelMetrics.cardStep,
            accuracy: 0.5)

        controller.show()
        spin(0.8)
        let reopened = try visiblePanel()
        XCTAssertEqual(try stripOffset(reopened), x, accuracy: 1)
        // The active card stays at the first position while the strip remembers the spot.
        XCTAssertEqual(controller.state.cursor, pasted.id)

        // ← on the first card brings the strip back to the beginning without changing selection.
        XCTAssertTrue(controller.handle(key(123)))
        spin(0.6)
        XCTAssertEqual(controller.state.cursor, pasted.id)
        XCTAssertEqual(try stripOffset(reopened), 0, accuracy: 1)
    }

    func testClosingAfterScrollingAndSelectingKeepsViewportButResetsActiveCard() throws {
        _ = NSApplication.shared
        let store = try fixture()
        let controller = makeController(for: store)
        let clips = controller.state.visibleClips(store)

        controller.show()
        spin(0.8)
        let panel = try visiblePanel()
        let x = PanelMetrics.stripPadding + 100 * PanelMetrics.cardStep + 73
        try scrollStrip(panel, to: x)
        XCTAssertEqual(try stripOffset(panel), x, accuracy: 1)

        // Cursor moved from the first card while the strip stays where the user scrolled it.
        controller.state.select(clips[120].id)
        spin(0.5)
        XCTAssertEqual(controller.state.cursor, clips[120].id)
        let afterSelect = try stripOffset(panel)
        controller.hide()
        spin(0.3)

        controller.show()
        spin(0.8)
        XCTAssertEqual(controller.state.cursor, clips[0].id)
        XCTAssertEqual(try stripOffset(try visiblePanel()), afterSelect, accuracy: 1)
    }

    func testScrollPositionAfterPasteKeepsViewportX() {
        let state = PanelState()
        let rows = (0..<8).map { Clip(kind: .text, text: "Запись \($0)") }
        let step = PanelMetrics.cardStep
        let current = PanelScrollPosition(anchor: rows[3].id, offset: 12)

        // A pasted card after the anchor shifts the anchor one place right.
        var result = state.scrollPosition(afterPasting: [rows[5]], rows: rows, from: current)
        XCTAssertEqual(result.anchor, rows[3].id)
        XCTAssertEqual(result.offset, 12 - step)

        // A pasted card before the anchor is removed there and inserted at the front: net zero.
        result = state.scrollPosition(afterPasting: [rows[2]], rows: rows, from: current)
        XCTAssertEqual(result.anchor, rows[3].id)
        XCTAssertEqual(result.offset, 12)

        // Pasting the anchor itself moves it to the front; its offset grows to keep the viewport x.
        result = state.scrollPosition(afterPasting: [rows[3]], rows: rows, from: current)
        XCTAssertEqual(result.anchor, rows[3].id)
        XCTAssertEqual(result.offset, 12 + 3 * step)

        // Several pasted cards around the anchor, including the anchor.
        result = state.scrollPosition(
            afterPasting: [rows[2], rows[3], rows[4]], rows: rows, from: current)
        XCTAssertEqual(result.anchor, rows[3].id)
        XCTAssertEqual(result.offset, 12 + 2 * step)

        // Pasting the last cards keeps the same absolute position with the anchor at the front.
        let tail = PanelScrollPosition(anchor: rows[6].id, offset: 0)
        result = state.scrollPosition(afterPasting: [rows[6], rows[7]], rows: rows, from: tail)
        XCTAssertEqual(result.anchor, rows[6].id)
        XCTAssertEqual(result.offset, 6 * step)

        // Pasting every card leaves the order untouched.
        result = state.scrollPosition(afterPasting: rows, rows: rows, from: current)
        XCTAssertEqual(result, current)

        // A pinboard's cards keep their order when pasted into history.
        state.board = UUID()
        result = state.scrollPosition(afterPasting: [rows[5]], rows: rows, from: current)
        XCTAssertEqual(result, current)
    }

    func testCommandASelectsWholeSearchQuery() throws {
        _ = NSApplication.shared
        let store = try fixture(count: 5)
        let controller = makeController(for: store)

        controller.show()
        spin(0.8)
        let panel = try visiblePanel()
        controller.state.query = "ывФа"
        spin(0.3)
        let editor = try XCTUnwrap(panel.firstResponder as? NSTextView)
        XCTAssertEqual(editor.string, "ывФа")
        editor.setSelectedRange(NSRange(location: 4, length: 0))

        XCTAssertTrue(controller.handle(key(0, flags: .command, chars: "a")))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 4))
        XCTAssertEqual(controller.state.query, "ывФа")

        // With an empty search the same shortcut still selects all cards.
        controller.state.query = ""
        controller.state.select(store.clips[2].id)
        spin(0.2)
        XCTAssertTrue(controller.handle(key(0, flags: .command, chars: "a")))
        let clips = controller.state.visibleClips(store)
        XCTAssertEqual(controller.state.selectedIDs(in: clips), Set(clips.map(\.id)))
    }
}
