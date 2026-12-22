import AppKit
import CryptoKit
import ImageIO
import Observation

struct Clip: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case text, link, image, file }

    var id = UUID()
    var kind: Kind
    var text: String?  // text or URL string
    var richText: Data?
    var imageFile: String?  // file name inside the images folder
    var imageHash: String?  // SHA-256 of the copied bytes, to drop duplicate screenshots
    var textFile: String?  // big texts live in texts/<file>; `text` then holds only a preview
    var textLength: Int?  // full character count of an externalized text
    var appBundleID: String?
    var date = Date()
    var pinboardID: UUID?  // nil = clipboard history
    var title: String?  // user-given name; nil shows the default ("Текст", "Ссылка", …)
}

extension Clip {
    // SQLite keeps the text and RTF for cold rows. Images already live in sidecar files.
    var isDeferred: Bool { kind != .image && text == nil }

    mutating func unload() {
        guard kind != .image else { return }
        text = nil
        richText = nil
    }

    var canEditContents: Bool { kind == .text || kind == .link }
    /// Copied Finder files; their paths are stored newline-separated in `text` so search finds them.
    var files: [URL] {
        kind == .file
            ? (text ?? "").split(separator: "\n").map { URL(fileURLWithPath: String($0)) } : []
    }
}

struct Pinboard: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var color: Int  // index into PanelView.boardColors
}

@Observable
final class ClipStore {
    private(set) var clips: [Clip] = [] {
        didSet {
            contentRevision &+= 1
            boardCache = nil
        }
    }
    // A scroll-position change invalidates the panel body but not the visible board's order.
    @ObservationIgnored private var boardCache: (board: UUID?, rows: [Clip])?
    private(set) var contentRevision = 0
    private(set) var storageRevision = 0
    private(set) var pinboards: [Pinboard] = []
    private(set) var persistenceError: String?
    let dir: URL
    private var lastChange = NSPasteboard.general.changeCount
    private var timer: Timer?
    private var ticks = 0
    @ObservationIgnored private let thumbCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 100  // visible cards plus scroll headroom
        return cache
    }()
    @ObservationIgnored private let imageSizeCache: NSCache<NSString, NSValue> = {
        let cache = NSCache<NSString, NSValue>()
        cache.countLimit = 100
        return cache
    }()
    @ObservationIgnored private var saveScheduled = false
    @ObservationIgnored private var needsSave = false
    @ObservationIgnored private var saveRevision = 0
    @ObservationIgnored private var changedClips: Set<UUID> = []
    @ObservationIgnored private var pendingFileRemovals: [Clip] = []
    @ObservationIgnored private var storageReady = false
    private let database: ClipDatabase
    /// Disk writes and image encoding, off the main thread. Serial, so saves land in order.
    private static let io = DispatchQueue(label: "openpaste.io", qos: .utility)
    static let thumbnailPixels = 480  // card is 232 pt wide, 2x on Retina
    static let bigTextBytes = 50_000
    static let previewChars = 10_000

    var imagesDir: URL { dir.appendingPathComponent("images") }
    var textsDir: URL { dir.appendingPathComponent("texts") }

    static let defaultDirectory = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
    )[0].appendingPathComponent("OpenPaste")

    init(dir: URL = ClipStore.defaultDirectory) {
        self.dir = dir
        database = ClipDatabase(dir: dir)
        try? FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: textsDir, withIntermediateDirectories: true)
        do {
            let loaded = try database.load()
            clips = loaded.clips
            pinboards = loaded.pinboards
            storageReady = true
            if loaded.needsImport {
                needsSave = true
                flush(wait: true)
            }
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    // macOS has no "pasteboard changed" notification, so polling changeCount is the standard way.
    func start() {
        pruneExpired()
        resume()
        // Nothing gets copied while the screen sleeps or is locked: stop waking the CPU.
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main)
        { [weak self] _ in self?.pause() }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) {
            [weak self] _ in self?.resume()
        }
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) {
            [weak self] _ in self?.pause()
        }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) {
            [weak self] _ in self?.resume()
        }
    }

    private func pause() {
        timer?.invalidate()
        timer = nil
    }

    private func resume() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.2  // lets macOS coalesce our wakeups with other timers
        RunLoop.main.add(t, forMode: .common)
        timer = t
        poll()
    }

    /// Every 0.4 s while the user is active, every 1.2 s after 30 s without input.
    private func tick() {
        ticks += 1
        let anyInput = CGEventType(rawValue: ~0)!
        if ticks % 3 != 0,
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) > 30
        {
            return
        }
        poll()
    }

    func poll(_ pb: NSPasteboard = .general) {
        guard pb.changeCount != lastChange else { return }
        lastChange = pb.changeCount

        let types = pb.types ?? []
        // Password managers mark secrets with these types; never store them.
        if types.contains(.init("org.nspasteboard.ConcealedType"))
            || types.contains(.init("org.nspasteboard.TransientType"))
        {
            return
        }
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        // Finder also puts the file name as a string, so file URLs must be checked first.
        if let urls = pb.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
            !urls.isEmpty
        {
            add(Clip(kind: .file, text: urls.map(\.path).joined(separator: "\n"), appBundleID: app))
        } else if let s = pb.string(forType: .string),
            !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            add(
                Clip(
                    kind: Self.isLink(s) ? .link : .text, text: s,
                    // Big texts go to a sidecar file; their RTF would bloat history, so drop it.
                    richText: s.utf8.count > Self.bigTextBytes ? nil : pb.data(forType: .rtf),
                    appBundleID: app))
        } else if let raw = pb.data(forType: .png) ?? pb.data(forType: .tiff) {
            // Encoding a Retina screenshot takes tens of ms: do it off the main thread.
            let isPNG = pb.availableType(from: [.png]) != nil
            var clip = Clip(kind: .image, appBundleID: app)
            clip.imageFile = "\(clip.id).png"
            let dst = imagesDir.appendingPathComponent(clip.imageFile!)
            Self.io.async { [weak self] in
                guard
                    let png = isPNG
                        ? raw
                        : NSBitmapImageRep(data: raw)?.representation(using: .png, properties: [:]),
                    (try? png.write(to: dst)) != nil
                else { return }
                clip.imageHash = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
                DispatchQueue.main.async { self?.add(clip) }
            }
        }
    }

    func add(_ clip: Clip) {
        guard var clip = resolved([clip])?.first else { return }
        if clip.textFile == nil, let text = clip.text, text.utf8.count > Self.bigTextBytes {
            // Keep multi-MB logs out of memory; search and cards only need the start.
            do {
                clip.textFile = try HistoryCompression.writeText(text, to: textsDir, id: clip.id)
                clip.textLength = text.count
                clip.text = String(text.prefix(Self.previewChars))
            } catch {
                // Preserve the complete text in history if the sidecar cannot be written.
            }
        }
        // Duplicates move to the front of their board. Big texts compare only previews, so they never dedupe.
        if clip.textFile == nil, let text = clip.text {
            var matches = Set<UUID>()
            if clips.contains(where: { $0.isDeferred && $0.pinboardID == clip.pinboardID }) {
                do {
                    matches = try Self.io.sync { try database.duplicates(text, board: clip.pinboardID) }
                } catch { persistenceError = error.localizedDescription }
            }
            if let i = clips.firstIndex(where: {
                $0.textFile == nil && $0.pinboardID == clip.pinboardID
                    && ($0.isDeferred ? matches.contains($0.id) : $0.text == text)
            }) {
                clip.title = clip.title ?? clips[i].title
                clips.remove(at: i)
            }
        }
        if let hash = clip.imageHash,
            let i = clips.firstIndex(where: {
                $0.imageHash == hash && $0.pinboardID == clip.pinboardID
            })
        {
            clip.title = clip.title ?? clips[i].title
            scheduleFileRemoval(of: clips.remove(at: i))
        }
        clips.insert(clip, at: 0)
        changedClips.insert(clip.id)
        save()
    }

    /// Last deletion, with files retained for one level of undo during this session.
    private var trash: [(clip: Clip, index: Int)] = []

    func delete(_ clip: Clip) {
        delete([clip])
    }

    func delete(_ selection: [Clip]) {
        let ids = Set(selection.map(\.id))
        let removed = clips.enumerated().compactMap { index, clip in
            ids.contains(clip.id) ? (clip: clip, index: index) : nil
        }
        guard !removed.isEmpty, let complete = resolved(removed.map(\.clip)) else { return }
        trash.forEach { scheduleFileRemoval(of: $0.clip) }
        trash = zip(complete, removed.map(\.index)).map { (clip: $0, index: $1) }
        clips.removeAll { ids.contains($0.id) }
        save()
    }

    /// Restores the last deletion and returns the first restored clip for navigation.
    @discardableResult
    func undoDelete() -> Clip? {
        guard !trash.isEmpty else { return nil }
        var first: Clip?
        for (deleted, index) in trash {
            var clip = deleted
            if let b = clip.pinboardID, !pinboards.contains(where: { $0.id == b }) {
                clip.pinboardID = nil  // its pinboard was deleted meanwhile: restore into history
            }
            clips.insert(clip, at: min(index, clips.count))
            changedClips.insert(clip.id)
            if first == nil { first = clip }
        }
        trash.removeAll()
        save()
        return first
    }

    /// Steps of the "keep history" slider in Settings; nil days = forever.
    static let retentionOptions: [(title: String, days: Int?)] = [
        ("День", 1), ("Неделя", 7), ("Месяц", 30), ("Год", 365), ("Бесконечно", nil),
    ]
    static let retentionKey = "historyRetention"  // UserDefaults: index into retentionOptions
    static let defaultRetention = 2  // month

    static var retentionDays: Int? {
        let i = UserDefaults.standard.object(forKey: retentionKey) as? Int ?? defaultRetention
        return retentionOptions[min(max(i, 0), retentionOptions.count - 1)].days
    }

    /// Applies the user's retention setting (on launch, before the panel shows, when the setting changes).
    func pruneExpired() { prune(olderThanDays: Self.retentionDays) }

    struct RetentionChange: Equatable {
        let index: Int
        let expiredIDs: Set<UUID>
    }

    /// Return a proposal without changing preferences or history until the exact set is approved.
    func changeRetention(
        to index: Int, confirmed: RetentionChange? = nil, now: Date = Date(),
        defaults: UserDefaults = .standard
    ) -> RetentionChange? {
        let expired = expiredHistory(olderThanDays: Self.retentionOptions[index].days, now: now)
        if !expired.isEmpty {
            let proposal = RetentionChange(index: index, expiredIDs: Set(expired.map(\.id)))
            guard proposal == confirmed else { return proposal }
        }
        defaults.set(index, forKey: Self.retentionKey)
        removeExpired(expired)
        return nil
    }

    func prune(olderThanDays days: Int?, now: Date = Date()) {
        removeExpired(expiredHistory(olderThanDays: days, now: now))
    }

    private func expiredHistory(olderThanDays days: Int?, now: Date) -> [Clip] {
        guard let days else { return [] }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        return clips.filter { $0.pinboardID == nil && $0.date < cutoff }
    }

    private func removeExpired(_ expired: [Clip]) {
        guard !expired.isEmpty else { return }
        let ids = Set(expired.map(\.id))
        expired.forEach(scheduleFileRemoval)
        clips.removeAll { ids.contains($0.id) }
        save()
    }

    /// Clears history; pinboards stay.
    func clear() {
        clips.filter { $0.pinboardID == nil }.forEach(scheduleFileRemoval)
        clips.removeAll { $0.pinboardID == nil }
        trash.forEach { scheduleFileRemoval(of: $0.clip) }
        trash.removeAll()
        save()
    }

    func renamePinboard(_ id: UUID, to name: String) {
        guard let i = pinboards.firstIndex(where: { $0.id == id }) else { return }
        pinboards[i].name = name
        save()
    }

    func setPinboardColor(_ id: UUID, to color: Int) {
        guard let i = pinboards.firstIndex(where: { $0.id == id }) else { return }
        pinboards[i].color = color
        save()
    }

    /// Moves a pinboard relative to its current position, preserving the order of the other tabs.
    func movePinboard(_ id: UUID, by delta: Int) {
        guard let i = pinboards.firstIndex(where: { $0.id == id }),
            delta != 0, pinboards.indices.contains(i + delta)
        else { return }
        let board = pinboards.remove(at: i)
        pinboards.insert(board, at: i + delta)
        save()
    }

    @discardableResult
    func addPinboard(name: String) -> Pinboard {
        let board = Pinboard(name: name, color: pinboards.count)
        pinboards.append(board)
        save()
        return board
    }

    func deletePinboard(_ board: Pinboard) {
        clips.filter { $0.pinboardID == board.id }.forEach(scheduleFileRemoval)
        clips.removeAll { $0.pinboardID == board.id }
        pinboards.removeAll { $0.id == board.id }
        save()
    }

    func pin(_ clip: Clip, to board: Pinboard) {
        guard let full = resolved([clip])?.first else { return }
        add(duplicate(full, into: board.id))
    }

    /// Copy with its own id and image file, so deleting one never breaks the other.
    private func duplicate(_ clip: Clip, into board: UUID?) -> Clip {
        var copy = clip
        copy.id = UUID()
        copy.date = Date()
        copy.pinboardID = board
        if let src = imageURL(clip) {
            copy.imageFile = "\(copy.id).png"
            try? FileManager.default.copyItem(
                at: src, to: imagesDir.appendingPathComponent(copy.imageFile!))
        }
        if let file = clip.textFile {
            copy.textFile = copy.id.uuidString + (file.hasSuffix(".lzfse") ? ".txt.lzfse" : ".txt")
            try? FileManager.default.copyItem(
                at: textsDir.appendingPathComponent(file),
                to: textsDir.appendingPathComponent(copy.textFile!))
        }
        return copy
    }

    /// Puts the clip back on the system pasteboard and moves it to the front.
    func copy(_ clip: Clip, to pb: NSPasteboard = .general, plainText: Bool = false) {
        copy([clip], to: pb, plainText: plainText)
    }

    @discardableResult
    func copy(_ selection: [Clip], to pb: NSPasteboard = .general, plainText: Bool = false) -> Bool {
        guard !selection.isEmpty, let selection = resolved(selection) else { return false }
        let groups = selection.map { clip -> [any NSPasteboardWriting] in
            if clip.kind == .file { return clip.files.map { $0 as NSURL } }
            let item = NSPasteboardItem()
            if let text = fullText(clip) {
                item.setString(text, forType: .string)
                if !plainText, let richText = clip.richText { item.setData(richText, forType: .rtf) }
            } else if let url = imageURL(clip), let png = try? Data(contentsOf: url) {
                item.setData(png, forType: .png)  // preserve original bytes
            }
            return item.types.isEmpty ? [] : [item]
        }
        guard groups.allSatisfy({ !$0.isEmpty }) else { return false }
        var objects = groups.flatMap { $0 }
        if let items = objects as? [NSPasteboardItem], items.count > 1 {
            let strings = items.compactMap { $0.string(forType: .string) }
            if strings.count == items.count {
                objects = [combinedTextItem(items, strings: strings)]
            }
        }
        pb.clearContents()
        let written = pb.writeObjects(objects)
        lastChange = pb.changeCount
        guard written else { return false }
        for clip in selection.reversed() {
            if clip.pinboardID != nil {
                add(duplicate(clip, into: nil))  // record the paste in history and keep the pin
            } else {
                var moved = clip
                moved.date = Date()
                clips.removeAll { $0.id == clip.id }
                add(moved)
            }
        }
        return true
    }

    private func combinedTextItem(_ items: [NSPasteboardItem], strings: [String])
        -> NSPasteboardItem
    {
        let result = NSPasteboardItem()
        result.setString(strings.joined(separator: "\n"), forType: .string)
        let richTexts = items.map { $0.data(forType: .rtf) }
        if richTexts.contains(where: { $0 != nil }) {
            let combined = NSMutableAttributedString(string: "")
            for (index, text) in strings.enumerated() {
                if index > 0 { combined.append(NSAttributedString(string: "\n")) }
                let formatted = richTexts[index].flatMap {
                    NSAttributedString(rtf: $0, documentAttributes: nil)
                }
                combined.append(formatted ?? NSAttributedString(string: text))
            }
            if let rtf = combined.rtf(
                from: NSRange(location: 0, length: combined.length), documentAttributes: [:])
            {
                result.setData(rtf, forType: .rtf)
            }
        }
        return result
    }

    /// Whole text for pasting and dragging; `clip.text` may be just a preview.
    func fullText(_ clip: Clip) -> String? {
        if clip.isDeferred { return resolved([clip])?.first.flatMap(fullText) }
        guard let file = clip.textFile else { return clip.text }
        return try? HistoryCompression.readText(textsDir.appendingPathComponent(file))
    }

    func textForEditing(_ clip: Clip) throws -> String {
        let clip = try materialize(clip)
        guard let file = clip.textFile else { return clip.text ?? "" }
        return try HistoryCompression.readText(textsDir.appendingPathComponent(file))
    }

    func editContents(of id: UUID, text: String, richText: Data?) throws {
        guard let index = clips.firstIndex(where: { $0.id == id && $0.canEditContents }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        var clip = clips[index]
        clip.kind = Self.isLink(text) ? .link : .text
        clip.richText = richText
        if clip.textFile != nil || text.utf8.count > Self.bigTextBytes {
            // The on-disk record still points to the old contents until the database commits.
            let file = try HistoryCompression.writeText(text, to: textsDir, id: UUID())
            scheduleFileRemoval(of: clip)
            clip.textFile = file
            clip.textLength = text.count
            clip.text = String(text.prefix(Self.previewChars))
        } else {
            clip.text = text
        }
        clips[index] = clip
        changedClips.insert(id)
        save()
    }

    /// Sets a custom card title; empty or whitespace resets it to the default.
    func rename(_ clip: Clip, to title: String) {
        guard let i = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var full = resolved([clips[i]])?.first else { return }
        full.title = trimmed.isEmpty ? nil : trimmed
        clips[i] = full
        changedClips.insert(clip.id)
        save()
    }

    func materialize(_ clip: Clip) throws -> Clip {
        guard clip.isDeferred else { return clip }
        return try Self.io.sync { try database.read([clip])[0] }
    }

    private func resolved(_ rows: [Clip]) -> [Clip]? {
        guard rows.contains(where: \.isDeferred) else { return rows }
        do { return try Self.io.sync { try database.read(rows) } }
        catch {
            persistenceError = error.localizedDescription
            return nil
        }
    }

    // One stable slot per ID. Read ahead in both directions without changing the array SwiftUI sees.
    func page(at index: Int, in rows: [Clip]) async throws -> Clip {
        let stride = ClipDatabase.pageSize / 2
        let start = max(0, (index / stride) * stride - stride / 2)
        let page = Array(rows[start...].prefix(ClipDatabase.pageSize))
        return try await withCheckedThrowingContinuation { continuation in
            Self.io.async { [database] in
                continuation.resume(with: Result { try database.read(page)[index - start] })
            }
        }
    }

    private static func filter(_ rows: [Clip], query: String, board: UUID?, database: ClipDatabase)
        throws -> [Clip]
    {
        let q = query.trimmingCharacters(in: .whitespaces)
        let candidates = rows.filter { $0.pinboardID == board }
        guard !q.isEmpty else { return candidates }
        let matches = candidates.contains(where: \.isDeferred)
            ? try database.matching(q, board: board) : []
        return candidates.filter {
            $0.title?.localizedCaseInsensitiveContains(q) == true
                || ($0.isDeferred ? matches.contains($0.id) : $0.text?.localizedCaseInsensitiveContains(q) == true)
        }
    }

    func filtered(_ query: String, board: UUID? = nil) -> [Clip] {
        let rows = clips
        if query.isEmpty {
            if let cached = boardCache, cached.board == board { return cached.rows }
            let visible = rows.filter { $0.pinboardID == board }
            boardCache = (board, visible)
            return visible
        }
        do {
            return try Self.io.sync {
                try Self.filter(rows, query: query, board: board, database: database)
            }
        } catch {
            persistenceError = error.localizedDescription
            return []
        }
    }

    @MainActor
    func search(_ query: String, board: UUID?) async throws -> [Clip] {
        try await withCheckedThrowingContinuation { continuation in
            Self.io.async { [database, clips] in
                continuation.resume(with: Result {
                    var rows = try Self.filter(clips, query: query, board: board, database: database)
                    // Publish ready-to-draw hits without materializing the rest of the history.
                    let first = try database.read(Array(rows.prefix(ClipDatabase.pageSize)))
                    rows.replaceSubrange(0..<first.count, with: first)
                    return rows
                })
            }
        }
    }

    // Keep at most eight results and release each page before requesting another one.
    @MainActor
    func suggestions(for context: SuggestionContext) async throws -> [UUID] {
        guard context.kind != "unknown" else { return [] }
        let history = filtered("")
        var best: [(id: UUID, score: Int, index: Int)] = []
        for start in stride(from: 0, to: history.count, by: ClipDatabase.pageSize) {
            try Task.checkCancellation()
            let page = Array(history[start...].prefix(ClipDatabase.pageSize))
            let ranked: [(id: UUID, score: Int, index: Int)] = try await withCheckedThrowingContinuation { continuation in
                Self.io.async { [database] in
                    continuation.resume(with: Result {
                        try database.suggestionPage(page).enumerated().compactMap { offset, clip in
                            let index = start + offset
                            guard let score = context.score(clip, position: index) else { return nil }
                            return (clip.id, score, index)
                        }
                    })
                }
            }
            best = Array((best + ranked).sorted {
                $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score
            }.prefix(8))
        }
        return best.map(\.id)
    }

    private func unloadSavedRows() {
        guard clips.count > ClipDatabase.pageSize else { return }
        var rows = clips
        var changed = false
        for i in ClipDatabase.pageSize..<rows.count where rows[i].kind != .image && !rows[i].isDeferred {
            rows[i].unload()
            changed = true
        }
        if changed { clips = rows }
    }

    func imageURL(_ clip: Clip) -> URL? {
        clip.imageFile.map { imagesDir.appendingPathComponent($0) }
    }

    static func isLink(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.contains(where: \.isWhitespace), let url = URL(string: t) else { return false }
        return (url.scheme == "http" || url.scheme == "https") && url.host != nil
    }

    // Thumbnail decoding uses only immutable paths and thread-safe caches, off the UI executor.
    nonisolated func cardMedia(_ clip: Clip) async -> (NSImage?, CGSize?) {
        guard !Task.isCancelled else { return (nil, nil) }
        return (thumbnail(clip), imageSize(clip))
    }

    /// Small preview for cards; full images stay on disk for pasting. Generated once, then served from disk/memory.
    func thumbnail(_ clip: Clip) -> NSImage? {
        if let file = clip.files.first {
            // Not cached on disk: the file can change; image files get a preview, others their Finder icon.
            let key = file.path as NSString
            if let cached = thumbCache.object(forKey: key) { return cached }
            let image =
                Self.makeThumbnail(file).map { NSImage(cgImage: $0, size: .zero) }
                ?? NSWorkspace.shared.icon(forFile: file.path)
            thumbCache.setObject(image, forKey: key)
            return image
        }
        guard let src = imageURL(clip) else { return nil }
        let key = src.lastPathComponent as NSString
        if let cached = thumbCache.object(forKey: key) { return cached }

        let dst = Self.thumbnailURL(for: src)
        if !FileManager.default.fileExists(atPath: dst.path) {
            guard let cg = Self.makeThumbnail(src),
                let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
            else { return nil }
            try? png.write(to: dst, options: .atomic)
        }
        guard let image = NSImage(contentsOf: dst) else { return nil }
        thumbCache.setObject(image, forKey: key)
        return image
    }

    /// Read original pixel dimensions without decoding the full image or using its reduced thumbnail.
    func imageSize(_ clip: Clip) -> CGSize? {
        guard clip.kind == .image, let url = imageURL(clip) else { return nil }
        let key = url.lastPathComponent as NSString
        if let cached = imageSizeCache.object(forKey: key) { return cached.sizeValue }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0
        else { return nil }
        let size = CGSize(width: width, height: height)
        imageSizeCache.setObject(NSValue(size: size), forKey: key)
        return size
    }

    static func makeThumbnail(_ url: URL) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailPixels,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func thumbnailURL(for image: URL) -> URL {
        image.deletingPathExtension().appendingPathExtension("thumb.png")
    }

    @MainActor
    func historyDiskUsage() async throws -> Int64 {
        let history = filtered("")
        guard !history.isEmpty else { return 0 }
        let hasPins = history.count != clips.count
        let databaseBytes: Int64 = try await withCheckedThrowingContinuation { continuation in
            Self.io.async { [database] in
                continuation.resume(with: Result { try database.historyBytes(hasPins: hasPins) })
            }
        }
        let attachments = try await Self.attachmentBytes(history, images: imagesDir, texts: textsDir)
        return databaseBytes + attachments
    }

    // Only inspect files owned by current history cards. Finder references, undo files
    // and attachments belonging to pinboards do not contribute to this counter.
    private static func attachmentBytes(_ history: [Clip], images: URL, texts: URL) async throws
        -> Int64
    {
        var files = Set<URL>()
        for clip in history {
            if let name = clip.textFile { files.insert(texts.appendingPathComponent(name)) }
            if let name = clip.imageFile {
                let image = images.appendingPathComponent(name)
                files.insert(image)
                files.insert(thumbnailURL(for: image))
            }
        }
        var total: Int64 = 0
        for url in files {
            try Task.checkCancellation()
            do {
                let size = try url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
                total += Int64(size.totalFileAllocatedSize ?? size.fileSize ?? 0)
            } catch CocoaError.fileReadNoSuchFile {
                // A thumbnail may not have been generated yet.
                continue
            }
        }
        return total
    }

    private func scheduleFileRemoval(of clip: Clip) {
        if clip.textFile != nil || clip.imageFile != nil { pendingFileRemovals.append(clip) }
    }

    private func removeUnreferencedFiles() {
        guard !pendingFileRemovals.isEmpty else { return }
        let retained = clips + trash.map(\.clip)
        let texts = Set(retained.compactMap(\.textFile))
        let images = Set(retained.compactMap(\.imageFile))
        for clip in pendingFileRemovals {
            if let file = clip.textFile, !texts.contains(file) {
                try? FileManager.default.removeItem(at: textsDir.appendingPathComponent(file))
            }
            if let file = clip.imageFile, !images.contains(file) {
                let url = imagesDir.appendingPathComponent(file)
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: Self.thumbnailURL(for: url))
                thumbCache.removeObject(forKey: file as NSString)
            }
        }
        pendingFileRemovals.removeAll()
    }

    /// Coalesces bursts of changes into one background write ~0.5 s later.
    private func save() {
        needsSave = true
        saveRevision += 1
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.flush() }
    }

    /// Failed writes keep the current snapshot pending for retry.
    func flush(wait: Bool = false) {
        saveScheduled = false
        guard needsSave, storageReady else { return }
        saveRevision += 1
        let revision = saveRevision
        let write = { [database, clips, pinboards, changedClips] in
            Result { try database.save(clips: clips, pinboards: pinboards, changed: changedClips) }
        }
        if wait {
            finishSave(Self.io.sync(execute: write), revision: revision)
        } else {
            Self.io.async { [weak self] in
                let result = write()
                DispatchQueue.main.async { self?.finishSave(result, revision: revision) }
            }
        }
    }

    private func finishSave(_ result: Result<Void, Error>, revision: Int) {
        guard revision == saveRevision else { return }
        switch result {
        case .success:
            needsSave = false
            changedClips.removeAll()
            unloadSavedRows()
            removeUnreferencedFiles()
            storageRevision &+= 1
            persistenceError = nil
        case .failure(let error):
            needsSave = true
            persistenceError = error.localizedDescription
        }
    }
}

extension ClipStore {
    @MainActor
    func importPaste(from folder: URL = PasteImport.folder) async throws -> String {
        guard storageReady else { throw PasteImport.Failure.storage }
        let history = clips.filter { $0.pinboardID == nil }
        let revision = saveRevision
        let days = Self.retentionDays
        let destination = dir
        let batch = try await Task.detached(priority: .userInitiated) { [database] in
            try PasteImport.checkAccess(to: folder)
            var seen = Set<String>()
            for offset in stride(from: 0, to: history.count, by: ClipDatabase.pageSize) {
                let rows = Array(history[offset...].prefix(ClipDatabase.pageSize))
                let page = try Self.io.sync { try database.read(rows) }
                for clip in page {
                    if let key = PasteImport.key(clip, dir: destination) { seen.insert(key) }
                }
            }
            return try PasteImport.read(
                folder: folder, destination: destination, seen: seen, days: days)
        }.value
        guard !batch.clips.isEmpty else { return batch.summary }

        // A copy, edit or deletion while reading can invalidate the duplicate check.
        guard revision == saveRevision, days == Self.retentionDays else {
            batch.discardFiles(in: dir)
            throw PasteImport.Failure.changed
        }
        // Merge newest first without moving existing cards relative to each other.
        var merged = [Clip]()
        merged.reserveCapacity(clips.count + batch.clips.count)
        var incoming = batch.clips[...]
        for clip in clips {
            if clip.pinboardID == nil {
                while let next = incoming.first, next.date > clip.date {
                    merged.append(incoming.removeFirst())
                }
            }
            merged.append(clip)
        }
        merged.append(contentsOf: incoming)
        let changed = changedClips.union(batch.clips.map(\.id))
        do {
            try Self.io.sync { [database, pinboards] in
                try database.save(clips: merged, pinboards: pinboards, changed: changed)
            }
        } catch {
            batch.discardFiles(in: dir)
            throw error
        }
        saveRevision += 1
        clips = merged
        finishSave(.success(()), revision: saveRevision)
        return batch.summary
    }
}
