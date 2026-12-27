import AppKit
import SwiftUI

struct PanelScrollPosition: Equatable {
    /// Clip at the leading edge of the strip; nil means the very beginning.
    var anchor: UUID?
    /// Viewport leading edge minus the anchor card's leading edge, in points.
    /// Positive when the anchor card is cut off on the left.
    var offset: CGFloat = 0
}

@Observable
final class PanelState {
    let suggestionsEnabled: Bool

    init(suggestionsEnabled: Bool = false) {
        self.suggestionsEnabled = suggestionsEnabled
    }

    // Keep only recent IDs in memory. Never log the destination text or screen contents.
    @ObservationIgnored private var recentPastes: [(app: String, id: UUID)] = []
    func recordPaste(_ clips: [Clip], into app: String?) {
        guard suggestionsEnabled, let app else { return }
        recentPastes.append(contentsOf: clips.suffix(256).map { (app, $0.id) })
        if recentPastes.count > 256 { recentPastes.removeFirst(recentPastes.count - 256) }
    }

    var destination: NSRunningApplication?
    private(set) var suggestionRequest: UUID?
    private(set) var suggestedIDs: [UUID]?
    private(set) var suggestionMessage: String?
    var suggesting: Bool { suggestionRequest != nil }
    var preparingSuggestions: Bool { suggesting && suggestedIDs == nil && suggestionMessage == nil }

    func endSuggestions() {
        guard suggesting else { return }
        suggestionRequest = nil
        suggestedIDs = nil
        suggestionMessage = nil
        select(nil)
    }

    func toggleSuggestions() {
        guard suggestionsEnabled else { return }
        if suggesting { endSuggestions(); return }
        query = ""
        searchExpanded = false
        board = nil
        select(nil)
        suggestionRequest = UUID()
    }

    @MainActor
    func suggest(_ token: UUID, store: ClipStore,
                 classify: @MainActor (NSRunningApplication) async throws -> SuggestionContext
                    = IntelligentSuggestions.context(for:)) async {
        guard isVisible, token == suggestionRequest, !Task.isCancelled else { return }
        do {
            guard let destination else { throw IntelligentSuggestions.Failure.window }
            var context = try await classify(destination)
            for event in recentPastes where event.app == context.app {
                context.pasteCounts[event.id, default: 0] += 1
            }
            guard token == suggestionRequest, isVisible else { return }
            let ids = try await store.suggestions(for: context)
            guard token == suggestionRequest, isVisible, !Task.isCancelled else { return }
            suggestedIDs = ids
            select(visibleClips(store).first?.id)
        } catch {
            guard token == suggestionRequest, isVisible, !Task.isCancelled else { return }
            suggestionMessage = (error as? IntelligentSuggestions.Failure)?.errorDescription
                ?? "Не удалось подобрать карточки. Попробуй ещё раз."
        }
    }

    var query = "" {
        didSet {
            guard query != oldValue else { return }
            if !query.isEmpty { searchExpanded = true }
            tabbedToCards = false
            select(nil)
        }
    }
    private(set) var cursor: UUID?
    private var anchor: UUID?
    private var selection: Set<UUID> = []
    var deletionSelection: UUID?
    var tabbedToCards = false
    var cursorScrollRequest = 0

    /// Position in the strip to return to on the next opening.
    private(set) var scrollPosition = PanelScrollPosition()

    /// Scrolls the strip to the active card even when its identity didn't change, e.g. pressing
    /// ← on the first card while the strip is scrolled far down the history.
    func revealCursor() {
        cursorScrollRequest &+= 1
    }

    func keepScrollPosition(_ position: PanelScrollPosition) {
        scrollPosition = position
    }

    /// History cards move to the front when pasted, shifting the rows around the old viewport.
    /// Keep the same anchor card and shift its offset so the reopened strip lands at the same x.
    func scrollPosition(
        afterPasting pasted: [Clip], rows: [Clip], from current: PanelScrollPosition
    ) -> PanelScrollPosition {
        guard board == nil, let anchor = current.anchor,
            let index = rows.firstIndex(where: { $0.id == anchor })
        else { return current }
        let pastedIDs = Set(pasted.map(\.id))
        let movedCountBefore = rows[..<index].count { pastedIDs.contains($0.id) }
        // Pasted history cards form the new front block in selection order; other rows follow in order.
        let newIndex =
            pasted.firstIndex { $0.id == anchor }
            ?? pasted.count + index - movedCountBefore
        return PanelScrollPosition(
            anchor: anchor,
            offset: current.offset - CGFloat(newIndex - index) * PanelMetrics.cardStep)
    }

    func select(_ id: UUID?) {
        cursor = id
        anchor = nil
        selection = id.map { [$0] } ?? []
    }

    func selectedIDs(in clips: [Clip]) -> Set<UUID> {
        if cursor != nil { return selection }
        return clips.first.map { [$0.id] } ?? []
    }

    func cursorIndex(in clips: [Clip]) -> Int? {
        guard let cursor else { return clips.indices.first }
        return clips.firstIndex { $0.id == cursor }
    }

    func extendSelection(to index: Int, in clips: [Clip]) {
        guard clips.indices.contains(index) else { return }
        let start =
            anchor.flatMap { id in clips.firstIndex { $0.id == id } }
            ?? cursorIndex(in: clips) ?? index
        anchor = clips[start].id
        cursor = clips[index].id
        selection = Set(clips[min(start, index)...max(start, index)].map(\.id))
    }

    func selectAll(in clips: [Clip]) {
        cursor = clips.first?.id
        anchor = clips.last?.id
        selection = Set(clips.map(\.id))
    }
    var shownAt = Date()
    var isVisible = false
    var board: UUID? {  // nil = history
        didSet {
            if board != oldValue {
                endSuggestions()
                scrollPosition = PanelScrollPosition()
                select(nil)
            }
        }
    }
    var searchExpanded = false {
        didSet {
            if searchExpanded { endSuggestions() }
            tabbedToCards = false
        }
    }
    var searchFieldVisible: Bool { searchExpanded && !tabbedToCards }

    func collapseEmptySearch() {
        guard searchFieldVisible, query.isEmpty else { return }
        searchExpanded = false
    }

    func switchSearchFocus(firstClipID: UUID?) {
        if tabbedToCards {
            searchExpanded = true
        } else {
            select(firstClipID)
            tabbedToCards = true
        }
    }
    var searchFocusRequest = Date()  // bumped by ⌘F to move keyboard focus into the search field
    var renamingClip: UUID?  // card whose title is being edited inline
    var boardEditor: BoardEditor?  // inline name field for a new or renamed pinboard
    var dragging: Clip?  // card being dragged onto a pinboard tab

    enum BoardEditor: Equatable {
        case new
        case rename(UUID)
    }

    struct SearchRequest: Hashable {
        let query: String
        let board: UUID?
        let revision: Int
    }

    private(set) var searchResult: (request: SearchRequest, rows: [Clip])?
    private(set) var searchFailed = false

    func request(_ store: ClipStore) -> SearchRequest {
        SearchRequest(query: query, board: board, revision: store.contentRevision)
    }

    @MainActor
    func updateSearch(_ request: SearchRequest, store: ClipStore) async {
        guard !request.query.isEmpty else {
            searchResult = nil
            searchFailed = false
            return
        }
        do {
            try await Task.sleep(for: .milliseconds(90))
            let rows = try await store.search(request.query, board: request.board)
            guard !Task.isCancelled, request == self.request(store) else { return }
            searchFailed = false
            searchResult = (request, rows)
        } catch {
            guard !Task.isCancelled, request == self.request(store) else { return }
            searchFailed = true
            searchResult = (request, [])
        }
    }

    // While typing, display the last complete page for this board. Only commands use
    // visibleClips to resolve a pending query immediately.
    func displayedClips(_ store: ClipStore) -> (rows: [Clip], query: String) {
        guard !query.isEmpty else { return (visibleClips(store), "") }
        if let result = searchResult, result.request.board == board {
            return (result.rows, result.request.query)
        }
        return (store.filtered("", board: board), "")
    }

    // Commands issued during the debounce must operate on the current query, never stale results.
    func visibleClips(_ store: ClipStore) -> [Clip] {
        if suggesting {
            guard let suggestedIDs else { return [] }
            let wanted = Set(suggestedIDs)
            let current = store.filtered("").filter { wanted.contains($0.id) }
            let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
            return suggestedIDs.compactMap { byID[$0] }
        }
        if let result = searchResult, result.request == request(store) { return result.rows }
        return store.filtered(query, board: board)
    }
}

final class PastePanel: NSPanel {
    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .scrollWheel,
            !event.hasPreciseScrollingDeltas,
            event.scrollingDeltaX == 0,
            event.scrollingDeltaY != 0,
            let view = contentView,
            let hit = view.hitTest(
                view.superview?.convert(event.locationInWindow, from: nil)
                    ?? event.locationInWindow),
            let scrollView = (hit as? NSScrollView) ?? hit.enclosingScrollView,
            let document = scrollView.documentView,
            document.frame.width > scrollView.contentView.bounds.width,
            document.frame.height <= scrollView.contentView.bounds.height
        {
            let clipView = scrollView.contentView
            var bounds = clipView.bounds
            // A detented wheel reports lines, while the clip view scrolls in points.
            bounds.origin.x -= event.scrollingDeltaY * scrollView.horizontalLineScroll
            clipView.scroll(to: clipView.constrainBoundsRect(bounds).origin)
            scrollView.reflectScrolledClipView(clipView)
            return
        }
        super.sendEvent(event)
    }
}

/// Bottom-of-screen panel. Non-activating, so the app you were typing in stays frontmost and receives ⌘V.
@MainActor
final class PanelController {
    let store: ClipStore
    let shortcuts: ShortcutStore
    let state = PanelState()
    private let panel: PastePanel
    private let pasteboard: NSPasteboard
    private var monitor: Any?
    private var hideAnimationID: UUID?
    private var clipEditor: ClipEditorWindow?
    var onSettings: () -> Void = {}

    init(store: ClipStore, shortcuts: ShortcutStore, pasteboard: NSPasteboard = .general) {
        self.store = store
        self.shortcuts = shortcuts
        self.pasteboard = pasteboard
        panel = PastePanel(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        // isFloatingPanel resets the window level; set it afterward to stay above the Dock.
        panel.level = .popUpMenu
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false  // the glass draws its own rim and shadow; the window shadow added a second, mismatched border
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let host = NSHostingView(
            rootView: PanelView(
                store: store, shortcuts: shortcuts, state: state,
                onPaste: { [unowned self] in paste([$0]) },
                onDelete: { [unowned self] in delete($0) },
                onEdit: { [unowned self] in edit($0) },
                onSwitchBoard: { [unowned self] in switchBoard(to: $0) },
                onPin: { [unowned self] in pin($0, to: $1) },
                onSettings: { [unowned self] in onSettings() }))
        host.sizingOptions = []  // show() owns the frame; the empty hidden view must not shrink the window
        panel.contentView = host

        NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.state.isVisible else { return }
                self.hide(animated: true)
            }
        }
    }

    // Uses state, not panel.isVisible: during the slide-out the window is still on screen.
    func toggle() { state.isVisible ? hide(animated: true) : show() }

    func show() {
        if let clipEditor {
            clipEditor.makeKeyAndOrderFront(nil)
            return
        }
        if state.isVisible {
            panel.makeKeyAndOrderFront(nil)
            return
        }

        hideAnimationID = nil
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main!
        let f = screen.frame
        // The window spans the screen bottom; PanelView insets the glass inside it so the glass shadow
        // has transparent room instead of being cut off at the window's square corners.
        let frame = NSRect(x: f.minX, y: f.minY, width: f.width, height: PanelView.windowHeight)
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }

        state.destination = state.suggestionsEnabled ? NSWorkspace.shared.frontmostApplication : nil
        store.pruneExpired()
        state.query = ""
        state.boardEditor = nil
        state.renamingClip = nil
        state.searchExpanded = false
        state.dragging = nil
        if let b = state.board, !store.pinboards.contains(where: { $0.id == b }) {
            state.board = nil
        }
        state.select(state.visibleClips(store).first?.id)
        state.shownAt = Date()
        panel.makeKeyAndOrderFront(nil)
        withAnimation(.easeOut(duration: 0.12)) { state.isVisible = true }
        restoreScrollPositionWhenReady()

        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.window === panel else { return e }
            return handle(e) ? nil : e
        }
    }

    /// Pasting hides immediately so the target app gets keyboard focus before the synthetic ⌘V.
    func hide(animated: Bool = false) {
        guard panel.isVisible else { return }
        state.keepScrollPosition(captureScrollPosition(in: state.visibleClips(store)))
        dismiss(animated: animated)
    }

    private func dismiss(animated: Bool = false) {
        guard panel.isVisible else { return }
        state.destination = nil
        state.endSuggestions()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard animated else {
            hideAnimationID = nil
            panel.orderOut(nil)
            state.isVisible = false
            return
        }
        let animationID = UUID()
        hideAnimationID = animationID
        withAnimation(.easeOut(duration: 0.12)) {
            state.isVisible = false
        } completion: { [weak self] in
            guard let self, hideAnimationID == animationID else { return }
            hideAnimationID = nil
            panel.orderOut(nil)
        }
    }

    /// Assigned panel commands are handled before the search field; other keys go to search.
    func handle(_ e: NSEvent) -> Bool {
        // A shortcut inside the SwiftUI pop-up menu isn't reliably registered until it opens.
        // Handle the standard settings command here, including while an inline editor has focus.
        if !shortcuts.isRecording, AppShortcut.openSettings.matches(e) {
            onSettings()
            return true
        }
        if state.boardEditor != nil || state.renamingClip != nil {  // a name field owns the keyboard
            if e.keyCode == 53 {
                state.boardEditor = nil
                state.renamingClip = nil
                return true
            }
            return false
        }
        // While editing the search text, select-all selects the whole query instead of all cards.
        if state.searchFieldVisible, !state.query.isEmpty,
            let editor = panel.firstResponder as? NSTextView,
            shortcuts.action(for: e, searchIsEmpty: false) == .selectAll
        {
            editor.selectAll(nil)
            return true
        }
        let number = shortcuts.pinboardNumber(for: e)
        let command = shortcuts.action(for: e, searchIsEmpty: !state.searchExpanded)
        guard number != nil || command != nil else { return false }
        let clips = state.visibleClips(store)
        let index = state.cursorIndex(in: clips)
        if let n = number {
            if store.pinboards.indices.contains(n - 1), let index {
                pin(clips[index], to: store.pinboards[n - 1])
            }
            return true
        }
        guard let action = command else {
            return false
        }
        switch action {
        case .previousBoard: moveBoard(-1)
        case .nextBoard: moveBoard(+1)
        case .previousClip:
            if !clips.isEmpty {
                let id = clips[max((index ?? 1) - 1, 0)].id
                let unchanged = state.cursor == id
                state.select(id)
                if unchanged { state.revealCursor() }
            }
        case .nextClip:
            if !clips.isEmpty {
                let id = clips[min((index ?? -1) + 1, clips.count - 1)].id
                let unchanged = state.cursor == id
                state.select(id)
                if unchanged { state.revealCursor() }
            }
        case .extendPrevious:
            state.extendSelection(to: max((index ?? 1) - 1, 0), in: clips)
        case .extendNext:
            state.extendSelection(to: min((index ?? -1) + 1, clips.count - 1), in: clips)
        case .tabToCards:
            state.switchSearchFocus(firstClipID: clips.first?.id)
        case .selectAll:
            state.selectAll(in: clips)
        case .paste:
            let ids = state.selectedIDs(in: clips)
            paste(clips.filter { ids.contains($0.id) })
        case .edit:
            if let index { edit(clips[index]) }
        case .close where !state.query.isEmpty || state.searchExpanded:
            // First Esc leaves search (clears and collapses it); the next one closes the panel.
            state.query = ""
            state.searchExpanded = false
            // Restore type-to-search even if an outside click previously blurred the field.
            state.searchFocusRequest = Date()
        case .close where state.suggesting: state.endSuggestions()
        case .close: hide(animated: true)
        case .search:
            state.searchExpanded = true
            state.searchFocusRequest = Date()  // refocus even if search is already open
        case .delete where !state.query.isEmpty:  // Clear the search before deleting cards, like a text field.
            state.query = ""
        case .delete, .deleteWithoutSearch:
            guard state.deletionSelection == nil else { return true }
            let ids = state.selectedIDs(in: clips)
            let selected = clips.filter { ids.contains($0.id) }
            if selected.count == 1, let clip = selected.first {
                delete(clip)
            } else if let first = clips.firstIndex(where: { ids.contains($0.id) }) {
                let replacement =
                    clips[first...].first { !ids.contains($0.id) }
                    ?? clips.prefix(first).last
                remove(selected, selecting: replacement?.id)
            }
        case .undoDelete:
            if let restored = store.undoDelete() {
                state.board = restored.pinboardID
                state.select(restored.id)
            }
        case .togglePanel: return false  // handled by Carbon, not the local event monitor
        }
        return true
    }

    private func pin(_ clip: Clip, to board: Pinboard) {
        guard clip.pinboardID != board.id else { return }
        store.pin(clip, to: board)
    }

    private func edit(_ clip: Clip) {
        guard clip.canEditContents else { return }
        if let clipEditor {
            clipEditor.makeKeyAndOrderFront(nil)
            return
        }
        do {
            let clip = try store.materialize(clip)
            let editor = ClipEditorWindow(
                text: try store.textForEditing(clip), richText: clip.richText,
                onSave: { [store] text, richText in
                    try store.editContents(of: clip.id, text: text, richText: richText)
                },
                onClose: { [weak self] in
                    guard let self else { return }
                    self.clipEditor = nil
                    self.show()
                    if self.state.visibleClips(self.store).contains(where: { $0.id == clip.id }) {
                        self.state.select(clip.id)
                    }
                }
            )
            clipEditor = editor
            hide()
            NSApp.activate()
            editor.center()
            editor.makeKeyAndOrderFront(nil)
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "Не удалось открыть содержимое карточки"
            alert.beginSheetModal(for: panel)
        }
    }

    private func paste(_ clips: [Clip]) {
        let target = state.destination?.bundleIdentifier
        let plainText = UserDefaults.standard.bool(forKey: PasteMode.plainTextKey)
        let rows = state.visibleClips(store)
        let current = captureScrollPosition(in: rows)
        let position = state.scrollPosition(afterPasting: clips, rows: rows, from: current)
        guard store.copy(clips, to: pasteboard, plainText: plainText) else { return }
        state.keepScrollPosition(position)
        dismiss()
        guard PasteMode.current() == .activeApplication else { return }
        // Without Accessibility the synthetic ⌘V is silently dropped; ask instead of failing invisibly.
        // The clip is already on the clipboard, so a manual ⌘V still works meanwhile.
        guard AXIsProcessTrusted() else {
            Paster.openAccessSettings()
            return
        }
        state.recordPaste(clips, into: target)
        // Give the target app a moment to become key again before the synthetic ⌘V.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { Paster.sendCmdV() }
    }

    private func delete(_ clip: Clip) {
        guard state.deletionSelection == nil else { return }
        let clips = state.visibleClips(store)
        if let index = clips.firstIndex(where: { $0.id == clip.id }),
            state.selectedIDs(in: clips).contains(clip.id), clips.count > 1
        {
            let replacement = clips[index + 1 < clips.count ? index + 1 : index - 1].id
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                remove([clip], selecting: replacement)
                return
            }
            state.deletionSelection = replacement
            // Render the replacement's outline at its old position before shifting the row.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
                self?.remove([clip], selecting: replacement)
            }
            return
        }
        remove([clip])
    }

    private func remove(_ selection: [Clip], selecting replacement: UUID? = nil) {
        let animation: Animation? =
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil : .easeOut(duration: 0.23)
        withAnimation(animation) {
            store.delete(selection)
            let clips = state.visibleClips(store)
            let remaining = Set(clips.map(\.id))
            state.select(
                [replacement, state.cursor].compactMap { $0 }.first { remaining.contains($0) })
            state.deletionSelection = nil
        }
    }

    // MARK: - Scroll position

    /// Horizontal card strip (the compact pinboard tabs strip is much shorter).
    private func stripScrollView() -> NSScrollView? {
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, let document = scroll.documentView,
                document.frame.height >= PanelMetrics.cardSize
            {
                return scroll
            }
            for subview in view.subviews {
                if let found = find(subview) { return found }
            }
            return nil
        }
        return panel.contentView.flatMap(find)
    }

    /// Reads the real clip-view offset, so wheel scrolling (which bypasses SwiftUI bindings) is kept too.
    private func captureScrollPosition(in rows: [Clip]) -> PanelScrollPosition {
        guard state.query.isEmpty, !state.suggesting else { return PanelScrollPosition() }
        guard !rows.isEmpty, let scrollView = stripScrollView(),
            let document = scrollView.documentView, document.frame.width > 0
        else { return state.scrollPosition }
        let x = scrollView.contentView.bounds.origin.x
        guard x > 0 else { return PanelScrollPosition() }
        let raw = (x - PanelMetrics.stripPadding) / PanelMetrics.cardStep
        let index = min(max(Int(floor(raw)), 0), rows.count - 1)
        let lead = PanelMetrics.stripPadding + CGFloat(index) * PanelMetrics.cardStep
        return PanelScrollPosition(anchor: rows[index].id, offset: x - lead)
    }

    private func restoreScrollPositionWhenReady(attempts: Int = 20) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.state.isVisible else { return }
            guard let scrollView = self.stripScrollView(), let document = scrollView.documentView else {
                self.retryRestoreScroll(attempts: attempts)
                return
            }
            let rows = self.state.visibleClips(self.store)
            guard !rows.isEmpty else { return }
            let position = self.state.scrollPosition
            if position.anchor != nil,
                document.frame.width <= scrollView.contentView.bounds.width,
                attempts > 0
            {
                // A lazy stack may not have reported its full width yet.
                self.retryRestoreScroll(attempts: attempts)
                return
            }
            self.applyScrollPosition(position, rows: rows, scrollView: scrollView)
        }
    }

    private func retryRestoreScroll(attempts: Int) {
        guard attempts > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            self?.restoreScrollPositionWhenReady(attempts: attempts - 1)
        }
    }

    private func applyScrollPosition(
        _ position: PanelScrollPosition, rows: [Clip], scrollView: NSScrollView
    ) {
        let offset: CGFloat
        if let anchor = position.anchor, let index = rows.firstIndex(where: { $0.id == anchor }) {
            offset = max(
                0,
                PanelMetrics.stripPadding + CGFloat(index) * PanelMetrics.cardStep + position.offset)
        } else {
            offset = 0
        }
        let clipView = scrollView.contentView
        var bounds = clipView.bounds
        bounds.origin.x = offset
        clipView.scroll(to: clipView.constrainBoundsRect(bounds).origin)
        scrollView.reflectScrolledClipView(clipView)
    }

    /// History tab, then pinboards in order; stops at the ends.
    private func moveBoard(_ delta: Int) {
        let tabs: [UUID?] = [nil] + store.pinboards.map(\.id)
        let i = tabs.firstIndex(of: state.board) ?? 0
        switchBoard(to: tabs[min(max(i + delta, 0), tabs.count - 1)])
    }

    private func switchBoard(to board: UUID?) {
        // No withAnimation here: it animated the whole card list too, making it flicker on every switch.
        state.endSuggestions()
        state.board = board
        state.select(state.visibleClips(store).first?.id)
    }
}
