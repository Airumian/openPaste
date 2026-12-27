import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Shared geometry of the horizontal card strip; scroll offsets are computed from it.
enum PanelMetrics {
    static let cardSize: CGFloat = 232
    static let cardSpacing: CGFloat = 24
    static let stripPadding: CGFloat = 24
    static let cardStep = cardSize + cardSpacing
}

struct PanelView: View {
    let store: ClipStore
    let shortcuts: ShortcutStore
    @Bindable var state: PanelState
    let onPaste: (Clip) -> Void
    let onDelete: (Clip) -> Void
    let onEdit: (Clip) -> Void
    let onSwitchBoard: (UUID?) -> Void
    let onPin: (Clip, Pinboard) -> Void
    let onSettings: () -> Void
    @FocusState private var focus: Field?
    @State private var orbMagnet = OrbMagnet()
    @State private var tabsWidth: CGFloat = 0
    @State private var boardName = ""
    @State private var dropTarget: UUID?
    @State private var clipTitleDraft = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    enum Field { case search, boardName }
    static let boardColors: [(name: String, color: Color)] = [
        ("Оранжевый", .orange), ("Зелёный", .green), ("Синий", .blue), ("Розовый", .pink),
        ("Фиолетовый", .purple), ("Жёлтый", .yellow), ("Красный", .red), ("Серый", .gray),
    ]
    /// Order of the swatch row in the menu; indices stay stable so saved pinboards keep their color.
    private static let paletteOrder = [6, 0, 5, 1, 2, 4, 3, 7]

    static func color(of board: Pinboard) -> Color {
        boardColors[board.color % boardColors.count].color
    }

    /// Transparent margin around the glass inside the panel window: keeps the 8 pt gap to the screen edges
    /// and leaves room for the glass shadow, which would otherwise be clipped into gray corner wedges.
    static let shadowRoom = EdgeInsets(top: 0, leading: 8, bottom: 8, trailing: 8)
    static let glassHeight: CGFloat = 324
    private static let stripStart = "strip-start"
    static let windowHeight = glassHeight + shadowRoom.top + shadowRoom.bottom  // 332 pt, as in Paste

    var body: some View {
        ZStack {
            if state.isVisible {
                panelContent
                    .padding(Self.shadowRoom)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom))
                    .onAppear {
                        DispatchQueue.main.async { focus = .search }
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: state.isVisible) { _, visible in
            if !visible {
                orbMagnet.track(nil)
                commitBoardName()
            }
        }
        .onChange(of: focus) { previous, current in
            if previous == .boardName, current != .boardName { commitBoardName() }
        }
    }

    private var panelContent: some View {
        let request = state.request(store)
        let pending = !request.query.isEmpty && state.searchResult?.request != request
        let (clips, displayedQuery) = state.displayedClips(store)
        let selected = state.selectedIDs(in: clips)
        return VStack(spacing: 12) {
            HStack(spacing: 10) {
                if state.suggestionsEnabled {
                    AmberOrb(magnet: orbMagnet, selected: state.suggesting, busy: state.preparingSuggestions) {
                        commitBoardName()
                        if !state.suggesting && !AXIsProcessTrusted() {
                            Paster.openAccessSettings()
                            return
                        }
                        state.toggleSuggestions()
                        focus = .search
                    }
                } else {
                    // Balance the menu on the right without shifting search and pinboards.
                    Color.clear.frame(width: 34, height: 34).allowsHitTesting(false)
                }
                GeometryReader { geometry in
                    headerRow(width: geometry.size.width)
                }
                if state.suggesting && !CGPreflightScreenCaptureAccess() {
                    Button("Включить распознавание…") {
                        state.endSuggestions()
                        if !CGRequestScreenCaptureAccess(),
                            let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                    .help("Разрешить распознавание текста на снимке окна. Снимок не сохраняется.")
                }
                moreMenu
            }
            .padding(.horizontal, 13)
            .frame(height: 36)

            ZStack {
                if state.preparingSuggestions {
                    ProgressView("Подбираю карточки…").controlSize(.small).frame(maxHeight: .infinity)
                } else if state.suggesting && clips.isEmpty {
                    Text(state.suggestionMessage ?? "Для этого окна нет подходящих карточек")
                        .foregroundStyle(.secondary).frame(maxHeight: .infinity)
                } else if clips.isEmpty {
                    Text(
                        !displayedQuery.isEmpty
                            ? (state.searchFailed ? "Не удалось выполнить поиск" : "Ничего не найдено")
                            : state.board == nil ? "История пуста" : "Пинборд пуст"
                    )
                    .font(.system(size: 22))  // large and quiet, as in Paste
                    .foregroundStyle(.tertiary)
                    .frame(maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: PanelMetrics.cardSpacing) {
                                ForEach(ClipSlots(rows: clips)) { slot in
                                    ClipSlotView(store: store, rows: clips, index: slot.index) { clip, image, size in
                                        card(clip, index: slot.index, selected: selected.contains(slot.id),
                                             image: image, size: size)
                                    }
                                    .id(slot.id)
                                    .transition(CardTransition())
                                }
                            }
                            .scrollTargetLayout()
                            .padding(.horizontal, PanelMetrics.stripPadding)
                            .id(Self.stripStart)  // scrolling to the whole strip keeps its leading padding
                        }
                        .allowsHitTesting(!pending)
                        .scrollIndicators(.never)
                        .onChange(of: displayedQuery) { _, _ in
                            proxy.scrollTo(Self.stripStart, anchor: .leading)
                        }
                        .onChange(of: state.cursor) { _, id in
                            scrollToCursor(id, using: proxy, clips: clips)
                        }
                        .onChange(of: state.cursorScrollRequest) { _, _ in
                            scrollToCursor(state.cursor, using: proxy, clips: clips)
                        }
                        .onChange(of: state.tabbedToCards) { _, onCards in
                            if onCards { proxy.scrollTo(Self.stripStart, anchor: .leading) }
                        }
                        .onChange(of: state.board) { _, _ in
                            proxy.scrollTo(Self.stripStart, anchor: .leading)
                        }
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: displayedQuery)
        }
        .task(id: state.suggestionRequest) { [token = state.suggestionRequest] in
            if let token { await state.suggest(token, store: store) }
        }
        .task(id: request) { await state.updateSearch(request, store: store) }
        .padding(.top, 12).padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .liquidGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .modifier(OrbTracking(magnet: state.suggestionsEnabled && !reduceMotion ? orbMagnet : nil))
        .onChange(of: state.shownAt) { _, _ in focus = .search }
        .onChange(of: state.searchFocusRequest) { _, _ in focus = .search }
        .onChange(of: state.tabbedToCards) { _, onCards in focus = onCards ? nil : .search }
        .onChange(of: state.boardEditor) { _, editor in
            if editor != nil {
                focus = .boardName
            } else if focus == .boardName {
                focus = .search
            }
        }
    }

    private func scrollToCursor(_ id: UUID?, using proxy: ScrollViewProxy, clips: [Clip]) {
        guard let id, clips.contains(where: { $0.id == id }) else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
            proxy.scrollTo(id, anchor: .center)
        }
    }

    private func card(_ clip: Clip, index i: Int, selected: Bool, image: NSImage?, size: CGSize?) -> some View {
        CardView(
            clip: clip, index: i + 1,
            selected: state.deletionSelection.map { $0 == clip.id }
                ?? selected,
            now: state.shownAt,
            thumbnail: image, imageSize: size,
            titleDraft: state.renamingClip == clip.id ? $clipTitleDraft : nil,
            onCommitTitle: {
                store.rename(clip, to: clipTitleDraft)
                state.renamingClip = nil
            }
        )
        // Single click selects at once; a sequential double-tap gesture would delay it by the double-click interval.
        .onTapGesture { state.select(clip.id) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { onPaste(clip) })
        // Tap gestures are invisible to VoiceOver: expose the card as a button whose default action pastes.
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onPaste(clip) }
        .accessibilityAction(named: "Удалить") { onDelete(clip) }
        .onDrag {
            state.dragging = clip
            // Real content, so the card can also be dropped into other apps.
            if let file = clip.files.first, let provider = NSItemProvider(contentsOf: file) {
                return provider
            }
            if let text = store.fullText(clip) { return NSItemProvider(object: text as NSString) }
            if let url = store.imageURL(clip), let provider = NSItemProvider(contentsOf: url) {
                return provider
            }
            return NSItemProvider()
        }
        .contextMenu {
            Button("Вставить") { onPaste(clip) }
            if clip.canEditContents {
                Button("Редактировать") { onEdit(clip) }
            }
            Button("Переименовать") {
                clipTitleDraft = clip.title ?? CardView.defaultTitle(clip)
                state.select(clip.id)
                state.renamingClip = clip.id
            }
            if !store.pinboards.isEmpty {
                Menu("Закрепить в") {
                    ForEach(Array(store.pinboards.enumerated()), id: \.element.id) { n, board in
                        if board.id != clip.pinboardID {
                            if n < 9, shortcuts.pinboardModifier != .disabled {
                                Button(board.name) { onPin(clip, board) }
                                    .keyboardShortcut(
                                        KeyEquivalent(Character("\(n + 1)")),
                                        modifiers: shortcuts.pinboardModifier.eventModifiers)
                            } else {
                                Button(board.name) { onPin(clip, board) }
                            }
                        }
                    }
                }
            }
            Button(clip.pinboardID == nil ? "Удалить" : "Открепить", role: .destructive) {
                onDelete(clip)
            }
        }
    }

    private func boardTab(_ board: Pinboard, index i: Int) -> some View {
        let targeted = Binding(
            get: { dropTarget == board.id },
            set: { on in
                if on { dropTarget = board.id } else if dropTarget == board.id { dropTarget = nil }
            })
        return tab(
            board.id, title: board.name,
            icon: Circle().fill(Self.color(of: board)).frame(width: 12, height: 12)
        )
        .simultaneousGesture(TapGesture(count: 2).onEnded { startRename(board) })
        .overlay(
            Capsule().strokeBorder(Color.accentColor, lineWidth: 2).opacity(
                dropTarget == board.id ? 1 : 0)
        )
        .onDrag {
            state.dragging = nil
            let provider = NSItemProvider()
            provider.suggestedName = board.id.uuidString
            provider.registerDataRepresentation(
                forTypeIdentifier: Self.pinboardDropType.identifier, visibility: .ownProcess
            ) { completion in
                completion(Data(), nil)
                return nil
            }
            return provider
        }
        .onDrop(of: [.item, Self.pinboardDropType], isTargeted: targeted) { providers in
            if let provider = providers.first(where: {
                $0.hasItemConformingToTypeIdentifier(Self.pinboardDropType.identifier)
            }) {
                guard let name = provider.suggestedName, let source = UUID(uuidString: name),
                    let from = store.pinboards.firstIndex(where: { $0.id == source }),
                    let to = store.pinboards.firstIndex(where: { $0.id == board.id })
                else { return false }
                withAnimation(tabAnimation) { store.movePinboard(source, by: to - from) }
                return true
            }
            defer { state.dragging = nil }
            guard let clip = state.dragging else { return false }  // drops from other apps are ignored
            onPin(clip, board)
            return true
        }
        .help(
            i < 9 && shortcuts.pinboardModifier != .disabled
                ? "\(shortcuts.pinboardModifier.symbol)\(i + 1) закрепляет выбранную карточку сюда"
                : ""
        )
        .overlay {
            PinboardMenu(
                selectedColor: board.color % Self.boardColors.count,
                rename: { startRename(board) },
                delete: {
                    if state.board == board.id { onSwitchBoard(nil) }
                    withAnimation(tabAnimation) { store.deletePinboard(board) }
                },
                selectColor: { store.setPinboardColor(board.id, to: $0) }
            )
        }
    }

    private struct PinboardMenu: NSViewRepresentable {
        let selectedColor: Int
        let rename: () -> Void
        let delete: () -> Void
        let selectColor: (Int) -> Void

        func makeNSView(context: Context) -> MenuView { MenuView() }

        func updateNSView(_ view: MenuView, context: Context) {
            view.configuration = self
        }

        final class MenuView: NSView {
            var configuration: PinboardMenu?

            override func hitTest(_ point: NSPoint) -> NSView? {
                // Let SwiftUI handle normal clicks and dragging on the tab.
                guard let event = NSApp.currentEvent,
                    event.type == .rightMouseDown
                        || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
                else { return nil }
                return super.hitTest(point)
            }

            override func menu(for event: NSEvent) -> NSMenu? {
                guard let configuration else { return nil }
                let menu = NSMenu()
                let rename = menu.addItem(
                    withTitle: "Переименовать", action: #selector(renameBoard), keyEquivalent: "")
                rename.target = self
                let delete = menu.addItem(
                    withTitle: "Удалить", action: #selector(deleteBoard), keyEquivalent: "")
                delete.target = self
                menu.addItem(.separator())

                let paletteItem = NSMenuItem()
                paletteItem.view = makePalette(selectedColor: configuration.selectedColor)
                menu.addItem(paletteItem)
                return menu
            }

            private func makePalette(selectedColor: Int) -> NSView {
                let swatchWidth: CGFloat = 25
                let inset: CGFloat = 10
                let frame = NSRect(x: 0, y: 0, width: 2 * inset + 8 * swatchWidth, height: 34)
                let row = NSView(frame: frame)
                for (index, colorIndex) in PanelView.paletteOrder.enumerated() {
                    let color = PanelView.boardColors[colorIndex]
                    let selected = colorIndex == selectedColor
                    let image = NSImage(size: NSSize(width: 22, height: 22), flipped: false) {
                        rect in
                        if selected {
                            NSColor.labelColor.withAlphaComponent(0.25).setFill()
                            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
                        }
                        NSColor(color.color).setFill()
                        NSBezierPath(ovalIn: rect.insetBy(dx: 4, dy: 4)).fill()
                        return true
                    }
                    let button = NSButton(
                        image: image, target: self, action: #selector(chooseColor(_:)))
                    button.frame = NSRect(
                        x: inset + CGFloat(index) * swatchWidth, y: 3,
                        width: swatchWidth, height: 28)
                    button.isBordered = false
                    button.imagePosition = .imageOnly
                    button.tag = colorIndex
                    button.toolTip = color.name
                    button.setAccessibilityLabel(color.name)
                    button.setAccessibilityValue(selected ? "Выбран" : "Не выбран")
                    row.addSubview(button)
                }
                return row
            }

            @objc private func chooseColor(_ sender: NSButton) {
                sender.superview?.enclosingMenuItem?.menu?.cancelTracking()
                configuration?.selectColor(sender.tag)
            }

            @objc private func renameBoard() { configuration?.rename() }
            @objc private func deleteBoard() { configuration?.delete() }
        }
    }

    // Keep the search control and every tab in the same row throughout the transition.
    // In search mode the empty leading space balances the scroll area on the right.
    private func headerRow(width: CGFloat) -> some View {
        let fieldWidth = min(Self.searchFieldWidth, max(34, width - 104))
        let side = (width - fieldWidth) / 2
        let scrolling = !searchMode && tabsWidth + 88 > width
        let gap: CGFloat = scrolling ? 21 : 10
        let available = max(0, width - 68 - 2 * gap)
        let viewport = searchMode ? max(0, side - 12) : min(tabsWidth, available)
        // Include the history button, 4 pt gaps and both scroll insets.
        let compactWidth = 8 + Self.tabDiameter
            + (Self.tabDiameter + 4) * CGFloat(store.pinboards.count)
        return HStack(spacing: 0) {
            searchField(width: searchMode ? fieldWidth : 34)
                .padding(.leading, searchMode ? side : 0)
            Divider()
                .frame(width: searchMode ? 12 : gap, height: 20)
                .opacity(scrolling ? 1 : 0)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    tabsRow
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                            if !searchMode { tabsWidth = width }
                        }
                        .padding(.horizontal, scrolling || searchMode ? 4 : 0)
                        .frame(height: 36)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .frame(width: viewport)
                .onChange(of: state.board) { _, board in
                    withAnimation(tabAnimation) {
                        proxy.scrollTo(board?.uuidString ?? "history", anchor: .center)
                    }
                }
                .onChange(of: state.boardEditor) { _, editor in
                    if editor == .new {
                        withAnimation(tabAnimation) { proxy.scrollTo("new", anchor: .trailing) }
                    }
                }
            }
            Divider()
                .frame(width: searchMode ? 0 : gap, height: 20)
                .opacity(scrolling ? 1 : 0)
            Button(action: startNewBoard) {
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverIconStyle())
            .help("Новый пинборд")
            .accessibilityLabel("Новый пинборд")
            .disabled(searchMode)
            .accessibilityHidden(searchMode)
            .scaleEffect(searchMode ? 0.6 : 1)
            .opacity(searchMode ? 0 : 1)
            .frame(width: searchMode ? 0 : 34)
            .offset(x: searchMode ? -max(0, viewport - compactWidth) : 0)
        }
        .frame(width: width, height: 36)
        .animation(tabAnimation, value: searchMode)
    }

    private var tabsRow: some View {
        GlassGroup {
            HStack(spacing: searchMode ? 4 : 10) {
                tab(nil, title: "Буфер обмена", icon: Image(systemName: "clock.arrow.circlepath"))
                    .id("history")
                ForEach(Array(store.pinboards.enumerated()), id: \.element.id) { i, board in
                    Group {
                        if state.boardEditor == .rename(board.id) {
                            nameField(color: Self.color(of: board))
                        } else {
                            boardTab(board, index: i)
                        }
                    }
                    .id(board.id.uuidString)
                }
                if state.boardEditor == .new {
                    // Same color addPinboard will assign, so the dot doesn't change on Enter.
                    nameField(
                        color: Self.boardColors[store.pinboards.count % Self.boardColors.count]
                            .color
                    )
                    .id("new")
                }
            }
        }
    }

    /// "+" while a name field is open commits that pinboard first, so "+ + +" quickly makes several.
    private func startNewBoard() {
        let wasEditing = state.boardEditor != nil
        if wasEditing { commitBoardName() }
        let open = {
            boardName = "Без названия"  // prefilled and selected: type to replace, or just press Enter
            // Animated like removal in reverse: the field slides in from the right, "+" glides along.
            withAnimation(tabAnimation) { state.boardEditor = .new }
        }
        // Reopen on the next tick so the editor goes nil → .new and the field refocuses with its text selected.
        if wasEditing { DispatchQueue.main.async(execute: open) } else { open() }
    }

    private func startRename(_ board: Pinboard) {
        commitBoardName()
        boardName = board.name
        state.searchExpanded = false
        state.boardEditor = .rename(board.id)
    }

    private func nameField(color: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 12, height: 12)
            TextField("Название", text: $boardName)
                .textFieldStyle(.plain)
                .font(Self.tabTitleFont)
                .focused($focus, equals: .boardName)
                .frame(width: 120)
                .accessibilityLabel("Название пинборда")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .liquidGlass(in: Capsule())
        .background { CommitOnOutsideClick(action: commitBoardName) }
        .onSubmit(commitBoardName)
    }

    private var tabAnimation: Animation? { reduceMotion ? nil : .smooth(duration: 0.3) }
    private static let tabDiameter: CGFloat = 32
    private static let tabTitleFont = Font.system(size: 13)
    private static let pinboardDropType = UTType(
        exportedAs: "dev.openpaste.pinboard-order", conformingTo: .data)

    private var searchMode: Bool { state.searchFieldVisible }
    private static let searchFieldWidth: CGFloat = 360

    /// The app has no menu bar icon, so settings and quit live here.
    private var moreMenu: some View {
        Menu {
            if store.persistenceError != nil {
                Button("Повторить сохранение истории") { store.flush() }
                Divider()
            }
            Button("Разрешения OpenPaste…", action: Paster.openAccessSettings)
            Button("Настройки…", action: onSettings).keyboardShortcut(",")
            Divider()
            Button("Завершить OpenPaste") { NSApp.terminate(nil) }.keyboardShortcut("q")
        } label: {
            Image(
                systemName: store.persistenceError == nil ? "ellipsis" : "exclamationmark.triangle"
            )
            .font(.system(size: 16, weight: .medium))
            .frame(width: 34, height: 34)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(HoverIconStyle())
        .fixedSize()
        .help(store.persistenceError ?? "Ещё")
        .accessibilityLabel(store.persistenceError == nil ? "Ещё" : "Ошибка сохранения истории")
        .accessibilityLabel("Ещё")
    }

    // The field keeps focus even when only the magnifier is visible, so typing opens search.
    private func searchField(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            Button {
                commitBoardName()
                state.searchExpanded = true
                focus = .search
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(searchMode ? Color(nsColor: .secondaryLabelColor) : Color.primary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverIconStyle(showsHover: !searchMode))
            .help("Поиск")
            .accessibilityLabel("Поиск")
            TextField("Поиск", text: $state.query)
                .textFieldStyle(.plain)
                .focused($focus, equals: .search)
                .frame(width: max(1, width - 46))
                .opacity(searchMode ? 1 : 0)
                .allowsHitTesting(searchMode)
        }
        .frame(width: width, height: searchMode ? 32 : 34, alignment: .leading)
        .background(Capsule().fill(.quaternary).opacity(searchMode ? 1 : 0))
        .background {
            if searchMode {
                CommitOnOutsideClick(waitForRelease: state.query.isEmpty) {
                    if focus == .search { focus = nil }
                    state.collapseEmptySearch()
                }
            }
        }
        .overlay {
            Capsule().strokeBorder(
                Color.accentColor.opacity(searchMode && focus == .search ? 0.9 : 0), lineWidth: 2)
                .allowsHitTesting(false)
        }
        .clipShape(Capsule())
    }

    private func tab(_ id: UUID?, title: String, icon: some View)
        -> some View
    {
        let compact = searchMode
        let selected = !state.suggesting && state.board == id
        return Button {
            commitBoardName()
            onSwitchBoard(id)
        } label: {
            HStack(spacing: compact ? 0 : 7) {
                icon
                Text(title)
                    .font(Self.tabTitleFont)
                    .fixedSize()
                    .opacity(compact ? 0 : 1)
                    .frame(width: compact ? 0 : nil, alignment: .leading)
                    .clipped()
            }
            .padding(.horizontal, compact ? 0 : 14)
            .frame(width: compact ? Self.tabDiameter : nil, height: Self.tabDiameter)
            .contentShape(Capsule())
            .background(Capsule().fill(Color.primary.opacity(selected ? 0.10 : 0)))
            .animation(nil, value: state.board)
        }
        .buttonStyle(HoverIconStyle(shape: AnyShape(Capsule()), showsHover: !selected))
        .accessibilityLabel(title)  // compact tabs show only an icon
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func commitBoardName() {
        guard let editor = state.boardEditor else { return }
        let name = boardName.trimmingCharacters(in: .whitespacesAndNewlines)
        withAnimation(tabAnimation) {
            state.boardEditor = nil
            guard !name.isEmpty else { return }
            switch editor {
            case .new: onSwitchBoard(store.addPinboard(name: name).id)
            case .rename(let id): store.renamePinboard(id, to: name)
            }
        }
    }
}

// Keep the full scroll extent and stable identity without rebuilding an enumerated array per keypress.
private struct ClipSlots: RandomAccessCollection {
    struct Element: Identifiable {
        let index: Int
        let id: UUID
    }
    let rows: [Clip]
    var startIndex: Int { rows.startIndex }
    var endIndex: Int { rows.endIndex }
    subscript(index: Int) -> Element { Element(index: index, id: rows[index].id) }
}

private struct ClipSlotView<Content: View>: View {
    let store: ClipStore
    let rows: [Clip]
    let index: Int
    let content: (Clip, NSImage?, CGSize?) -> Content
    @State private var media: (NSImage?, CGSize?) = (nil, nil)
    @State private var loaded: Clip?
    @State private var failed = false

    var body: some View {
        let row = rows[index]
        ZStack {
            if let clip = row.isDeferred ? loaded : row, clip.id == row.id {
                content(clip, media.0, media.1)
            } else {
                RoundedRectangle(cornerRadius: 18).fill(.quaternary)
                    .overlay { if failed { Text("Не удалось загрузить") } }
            }
        }
        .frame(width: PanelMetrics.cardSize, height: PanelMetrics.cardSize)
        .task(id: row.isDeferred ? row.id : nil) {
            failed = false
            do {
                let clip = row.isDeferred ? try await store.page(at: index, in: rows) : row
                guard !Task.isCancelled else { return }
                loaded = clip
                if clip.kind == .image || clip.kind == .file {
                    let result = await store.cardMedia(clip)
                    if !Task.isCancelled { media = result }
                }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onDisappear { loaded = nil; media = (nil, nil) }
    }
}

extension EnvironmentValues {
    @Entry fileprivate var cardIsRemoving = false
}

private struct CardTransition: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .environment(\.cardIsRemoving, phase == .didDisappear)
            .opacity(phase == .identity ? 1 : 0)
            .offset(y: phase == .willAppear ? 5 : 0)
            .scaleEffect(phase == .willAppear ? 0.98 : 1)
    }
}

struct CardView: View {
    @Environment(\.cardIsRemoving) private var isRemoving
    @Environment(\.self) private var environment
    let clip: Clip
    let index: Int
    let selected: Bool
    let now: Date
    let thumbnail: NSImage?
    var imageSize: CGSize? = nil
    /// Non-nil while this card's title is being edited inline.
    var titleDraft: Binding<String>? = nil
    var onCommitTitle: () -> Void = {}
    @FocusState private var titleFocused: Bool

    private static let radius: CGFloat = 18
    private static let headerHeight: CGFloat = 52
    private static let iconInset: CGFloat = 1  // same inset on the top, trailing and bottom edges
    private static let iconSize = headerHeight - iconInset * 2
    private static let iconTextClearance: CGFloat = 51
    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()

    var body: some View {
        let app = AppStyle.style(for: clip.appBundleID)
        let swatch = clipboardColor
        VStack(alignment: .leading, spacing: 0) {
            header(app)
            VStack(alignment: .leading, spacing: 0) {
                if let swatch {
                    ColorCardPreview(
                        value: clip.text ?? "", usesDarkText: swatch.usesDarkText, index: index)
                } else {
                    content(ink: .primary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    if clip.kind != .image { footerBar(ink: nil) }
                }
            }
            .background(
                swatch.map { Color(.sRGB, red: $0.red, green: $0.green, blue: $0.blue) } ?? .clear)
        }
        .frame(width: PanelMetrics.cardSize, height: PanelMetrics.cardSize)
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
        .overlay {
            if selected && !isRemoving {
                RoundedRectangle(cornerRadius: Self.radius + 4, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 4)
                    .padding(-4)
                    .transition(.identity)
            }
        }
    }

    private var clipboardColor: ClipboardColor? {
        guard clip.kind == .text, let color = ClipboardColor.parse(clip.text ?? "") else {
            return nil
        }
        let surface = Color(nsColor: .textBackgroundColor).resolve(in: environment)
        return color.composited(
            over: ClipboardColor(
                red: Double(surface.red), green: Double(surface.green), blue: Double(surface.blue)))
    }

    /// App-colored strip with the app icon inset evenly from the top, trailing and bottom edges.
    private func header(_ app: (icon: NSImage?, color: Color)) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            if let draft = titleDraft {
                TextField("Название", text: draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15, weight: .semibold))
                    .focused($titleFocused)
                    .onSubmit(onCommitTitle)
                    .onAppear { titleFocused = true }
                    .padding(.trailing, Self.iconTextClearance)  // keep clear of the app icon
            } else {
                Text(clip.title ?? Self.defaultTitle(clip))
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .padding(.trailing, Self.iconTextClearance)
            }
            Text(Self.relative.localizedString(for: clip.date, relativeTo: now))
                .font(.system(size: 11.5))
                .opacity(0.85)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: Self.headerHeight, maxHeight: Self.headerHeight, alignment: .leading)
        .background(app.color)
        .overlay(alignment: .topTrailing) {
            if let icon = app.icon {
                Image(nsImage: icon).resizable()
                    .frame(width: Self.iconSize, height: Self.iconSize)
                    .padding(.top, Self.iconInset)
                    .padding(.trailing, Self.iconInset)
                    .padding(.bottom, Self.iconInset)
            }
        }
        .clipped()
    }

    @ViewBuilder private func content(ink: Color) -> some View {
        switch clip.kind {
        case .image:
            ImageCardPreview(image: thumbnail, pixelSize: imageSize, index: index)
        case .file:
            if let image = thumbnail {
                Image(nsImage: image).resizable().scaledToFit()
                    .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
                    .padding(.horizontal, 28).padding(.vertical, 18)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .link:
            LinkCardPreview(text: clip.text ?? "")
        case .text:
            GeometryReader { area in
                Text(String((clip.text ?? "").prefix(600)))
                    .font(.system(size: 13))
                    .foregroundStyle(ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12).padding(.top, 10)
                    .frame(width: area.size.width, height: area.size.height, alignment: .topLeading)
                    .mask(alignment: .bottom) {
                        VStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(
                                colors: [.black, .clear], startPoint: .top, endPoint: .bottom
                            )
                            .frame(height: 22)
                        }
                    }
            }
        }
    }

    private func footerBar(ink: Color?) -> some View {
        let centered = ![.link, .file].contains(clip.kind)
        let badge = HStack(spacing: 6) {
            Image(systemName: "text.alignleft").font(.system(size: 10))
            Text("\(index)").monospacedDigit()
        }
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background((ink ?? Color.primary).opacity(0.08), in: .rect(cornerRadius: 5))
        return HStack(spacing: 6) {
            // Invisible twin of the badge, so centered text is centered on the card, not beside the badge.
            if centered { badge.hidden() }
            Text(footer)
                .lineLimit(clip.kind == .file ? 2 : 1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
            badge
        }
        .font(.system(size: 12))
        .foregroundStyle(ink ?? .secondary)
        .padding(.horizontal, 12).padding(.bottom, 9)
    }

    static func defaultTitle(_ clip: Clip) -> String {
        switch clip.kind {
        case .text: ClipboardColor.parse(clip.text ?? "") == nil ? "Текст" : "Цвет"
        case .link: "Ссылка"
        case .image: "Изображение"
        case .file: clip.files.count > 1 ? "Файлы · \(clip.files.count)" : "Файл"
        }
    }

    private var footer: String {
        switch clip.kind {
        case .text: Format.characters(clip.textLength ?? clip.text?.count ?? 0)
        case .link: Format.linkLabel(clip.text ?? "")
        case .image: ""
        case .file: clip.files.first?.path ?? ""
        }
    }
}

/// Header buttons (magnifier, "+", tabs): a soft gray shape appears under them on hover, as in Paste.
private struct HoverIconStyle: ButtonStyle {
    var shape = AnyShape(Circle())
    var showsHover = true

    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration, shape: shape, showsHover: showsHover)
    }

    private struct HoverBody: View {
        let configuration: Configuration
        let shape: AnyShape
        let showsHover: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .background(
                    shape.fill(.quaternary).opacity(hovering && isEnabled && showsHover ? 1 : 0)
                )
                .opacity(configuration.isPressed ? 0.6 : 1)
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}
