import AppKit
import CoreData
import CryptoKit

struct PasteImport {
    static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(
            "Library/Containers/com.wiheads.paste/Data/Library/Application Support/Paste")

    enum Failure: LocalizedError {
        case missing, denied, wrongFolder, format, storage, changed
        var errorDescription: String? {
            switch self {
            case .missing: return "История Paste на этом Mac не найдена."
            case .denied:
                return
                    "macOS по-прежнему блокирует базу Paste. В «Конфиденциальность и безопасность» → «Файлы и папки» проверьте доступ OpenPaste именно к Paste, если он отображается. Доступ к рабочему столу и документам не требуется."
            case .wrongFolder:
                return
                    "Импорт отменён. Повторите импорт и нажмите «Разрешить» в открывшейся папке Paste."
            case .format:
                return
                    "Не удалось прочитать базу Paste. Убедитесь, что Paste 7 установлен и его история доступна."
            case .storage: return "Хранилище OpenPaste недоступно."
            case .changed: return "Во время импорта история изменилась. Повторите импорт."
            }
        }
    }

    var clips = [Clip]()
    var duplicates = 0
    enum Skip: String, CaseIterable, Error {
        case missing = "Нет локальных данных"
        case concealed = "Скрытые и временные записи"
        case archive = "Архивы старого формата"
        case plist = "Неизвестный формат plist"
        case json = "Неизвестный формат JSON"
        case compressed = "Не удалось распаковать LZFSE"
        case unknown = "Неизвестная кодировка"
        case unsupported = "Неподдерживаемые типы"
    }
    var skipped = [Skip: Int]()
    var expired = 0
    var summary: String {
        var lines = ["Добавлено: \(clips.count). Повторов: \(duplicates)."]
        if expired > 0 { lines.append("Вне срока хранения: \(expired).") }
        for reason in Skip.allCases {
            if let count = skipped[reason] { lines.append("\(reason.rawValue): \(count).") }
        }
        return lines.joined(separator: "\n")
    }

    func discardFiles(in dir: URL) {
        for clip in clips {
            if let file = clip.imageFile {
                try? FileManager.default.removeItem(
                    at: dir.appendingPathComponent("images/\(file)"))
            }
            if let file = clip.textFile {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("texts/\(file)"))
            }
        }
    }

    // Use Paste's own schema so Core Data resolves external binary storage and WAL records.
    static func model() throws -> NSManagedObjectModel {
        let app =
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.wiheads.paste")
            ?? URL(fileURLWithPath: "/Applications/Paste.app")
        let url = app.appendingPathComponent(
            "Contents/Resources/PastePackages_PasteCore.bundle/Contents/Resources/v5Paste.momd")
        guard let model = NSManagedObjectModel(contentsOf: url)?.copy() as? NSManagedObjectModel,
            let item = model.entitiesByName["ItemEntity"],
            ["timestamp", "createdAt", "data", "title", "list", "sourceApplication"].allSatisfy({
                item.propertiesByName[$0] != nil
            })
        else { throw Failure.format }
        for entity in model.entities { entity.managedObjectClassName = "NSManagedObject" }
        return model
    }

    static func checkAccess(to directory: URL) throws {
        let url = directory.appendingPathComponent("db.sqlite")
        // FileHandle maps ENOENT and EPERM to unexpected Cocoa codes on macOS 27.
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            switch code {
            case ENOENT, ENOTDIR: throw Failure.missing
            case EPERM, EACCES: throw Failure.denied
            default: throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
        }
        close(fd)
    }

    // macOS 27 may deny direct access without displaying a consent prompt.
    // Ask for the existing Paste directory once, including SQLite sidecars and external blobs.
    @MainActor
    static func confirmFolder() async throws -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Импорт из Paste"
        panel.message =
            "Чтобы прочитать историю Paste, нажмите «Разрешить». Нужная папка уже открыта. OpenPaste не изменит файлы Paste."
        panel.prompt = "Разрешить"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        guard await panel.begin() == .OK, let url = panel.url else { return nil }
        guard url.standardizedFileURL.path == folder.standardizedFileURL.path else {
            throw Failure.wrongFolder
        }
        return url
    }

    static func read(folder: URL, destination: URL, seen: Set<String>, days: Int?)
        throws
        -> PasteImport
    {
        let url = folder.appendingPathComponent("db.sqlite")
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: try model())
        do {
            _ = try coordinator.addPersistentStore(
                type: .sqlite, at: url,
                options: [
                    NSReadOnlyPersistentStoreOption: true,
                    NSMigratePersistentStoresAutomaticallyOption: false,
                    NSInferMappingModelAutomaticallyOption: false,
                ])
        } catch { throw Failure.format }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "ItemEntity")
            request.sortDescriptors = ["timestamp", "createdAt"].map {
                NSSortDescriptor(key: $0, ascending: false)
            }
            request.fetchBatchSize = 50
            request.predicate = NSPredicate(
                format: "list == nil OR list.rawType == 1 OR list.name == %@", "Clipboard")
            let rows = try context.fetch(request)
            let cutoff = days.map { Date().addingTimeInterval(-Double($0) * 86400) }
            var seen = seen
            var batch = PasteImport()
            do {
                for row in rows {
                    try autoreleasepool {
                        guard
                            let date =
                                (row.value(forKey: "timestamp") ?? row.value(forKey: "createdAt"))
                                as? Date,
                            date.timeIntervalSinceReferenceDate.isFinite
                        else {
                            batch.skipped[.missing, default: 0] += 1
                            return
                        }
                        if let cutoff, date < cutoff {
                            batch.expired += 1
                            return
                        }
                        guard let raw = row.value(forKeyPath: "data.rawPasteboardItems") as? Data
                        else {
                            batch.skipped[.missing, default: 0] += 1
                            return
                        }
                        let entries: [(Clip, Data?)]
                        do {
                            entries = try parse(raw)
                        } catch let reason as Skip {
                            batch.skipped[reason, default: 0] += 1
                            return
                        }
                        for (decoded, image) in entries {
                            guard let identity = key(decoded, dir: destination) else {
                                batch.skipped[.missing, default: 0] += 1
                                continue
                            }
                            guard seen.insert(identity).inserted else {
                                batch.duplicates += 1
                                continue
                            }
                            var clip = decoded
                            clip.date = date
                            clip.title = row.value(forKey: "title") as? String
                            clip.appBundleID =
                                row.value(forKeyPath: "sourceApplication.bundleIdentifier")
                                as? String
                            if let image {
                                let name = "\(clip.id).png"
                                try image.write(
                                    to: destination.appendingPathComponent("images/\(name)"),
                                    options: .atomic)
                                clip.imageFile = name
                            } else if let text = clip.text, text.utf8.count > ClipStore.bigTextBytes
                            {
                                clip.textFile = try HistoryCompression.writeText(
                                    text, to: destination.appendingPathComponent("texts"),
                                    id: clip.id)
                                clip.textLength = text.count
                                clip.text = String(text.prefix(ClipStore.previewChars))
                                clip.richText = nil
                            }
                            batch.clips.append(clip)
                        }
                    }
                }
                // Older records may only have createdAt, so timestamp order alone is insufficient.
                batch.clips.sort { $0.date > $1.date }
                return batch
            } catch {
                batch.discardFiles(in: destination)
                throw error
            }
        }
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func key(_ clip: Clip, dir: URL) -> String? {
        if let hash = clip.imageHash { return "image:" + hash }
        if let file = clip.textFile {
            let url = dir.appendingPathComponent("texts/\(file)")
            return (try? HistoryCompression.readText(url)).map { hash(Data($0.utf8)) }
        }
        return clip.text.map { hash(Data($0.utf8)) }
    }

    struct Item: Codable {
        let types: [String]?
        let dataByType: [String: Data]
    }

    private struct Payload: Decodable {
        let items: [Item]

        private enum CodingKeys: String, CodingKey { case items }

        init(from decoder: Decoder) throws {
            if let container = try? decoder.container(keyedBy: CodingKeys.self) {
                items = try container.decode([Item].self, forKey: .items)
            } else {
                items = try decoder.singleValueContainer().decode([Item].self)
            }
        }
    }

    static func parse(_ input: Data) throws -> [(Clip, Data?)] {
        if input.isEmpty { return [] }
        guard let raw = try? HistoryCompression.unpackPaste(input) else { throw Skip.compressed }
        guard
            let payload = (try? PropertyListDecoder().decode(Payload.self, from: raw))
                ?? (try? JSONDecoder().decode(Payload.self, from: raw))
        else {
            if raw.starts(with: "bplist".utf8) {
                if raw.range(of: Data("NSKeyedArchiver".utf8)) != nil { throw Skip.archive }
                throw Skip.plist
            }
            if raw.first == 91 || raw.first == 123 { throw Skip.json }
            throw Skip.unknown
        }
        let items = payload.items
        let hidden = Set(["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"])
        guard
            items.allSatisfy({
                hidden.isDisjoint(with: $0.types ?? [])
                    && hidden.isDisjoint(with: $0.dataByType.keys)
            })
        else { throw Skip.concealed }
        let entries = try items.compactMap { try decodeItem($0.dataByType) }
        guard entries.count > 1 else { return entries }
        if entries.allSatisfy({ $0.0.kind == .file }) {
            return [
                (
                    Clip(
                        kind: .file, text: entries.compactMap { $0.0.text }.joined(separator: "\n")),
                    nil
                )
            ]
        }
        if entries.allSatisfy({ $0.0.kind == .text || $0.0.kind == .link }) {
            let text = entries.compactMap { $0.0.text }.joined(separator: "\n")
            return [(Clip(kind: .text, text: text), nil)]
        }
        // OpenPaste has no mixed-media card. Keep the original order at equal timestamps.
        return entries
    }

    private static func decodeItem(_ data: [String: Data]) throws -> (Clip, Data?)? {
        if let bytes = data["public.file-url"],
            let url = URL(dataRepresentation: bytes, relativeTo: nil), url.isFileURL
        {
            return (Clip(kind: .file, text: url.path), nil)
        }
        var empty = data.values.allSatisfy { $0.isEmpty }
        for type in [
            "public.utf8-plain-text", "public.url", "public.utf16-plain-text", "public.text",
        ] {
            guard let bytes = data[type],
                let text = String(
                    data: bytes, encoding: type == "public.utf16-plain-text" ? .utf16 : .utf8)
            else { continue }
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                empty = true
                continue
            }
            return (
                Clip(
                    kind: ClipStore.isLink(text) ? .link : .text, text: text,
                    richText: data["public.rtf"]), nil
            )
        }
        if let raw = data["public.png"] ?? data["public.tiff"] ?? data["public.jpeg"] {
            guard let bitmap = NSBitmapImageRep(data: raw),
                let png = data["public.png"] ?? bitmap.representation(using: .png, properties: [:])
            else { throw Skip.unsupported }
            return (Clip(kind: .image, imageHash: hash(raw)), png)
        }
        if let archive = data["com.apple.AnnotationKit.AnnotationItem"] {
            guard let png = PasteRectangle.png(archive) else { throw Skip.unsupported }
            return (Clip(kind: .image, imageHash: hash(archive)), png)
        }
        if let html = data["public.html"], !html.isEmpty {
            guard let text = htmlText(html) else { throw Skip.unsupported }
            if text.isEmpty { return nil }
            return (Clip(kind: ClipStore.isLink(text) ? .link : .text, text: text), nil)
        }
        if empty { return nil }
        throw Skip.unsupported
    }
}
