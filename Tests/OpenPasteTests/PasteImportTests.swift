import AppKit
import CoreData
import XCTest

@testable import OpenPaste

final class PasteImportTests: XCTestCase {
    func testAccessCheckDoesNotCreateAMissingDatabase() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertThrowsError(try PasteImport.checkAccess(to: dir)) { error in
            XCTAssertEqual(error as? PasteImport.Failure, .missing)
        }
        let file = dir.appendingPathComponent("db.sqlite")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let bytes = Data("read only".utf8)
        try bytes.write(to: file)
        try PasteImport.checkAccess(to: dir)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testReportSeparatesPrivateAndUnsupportedItems() throws {
        let privateItem = PasteImport.Item(
            types: ["org.nspasteboard.ConcealedType"],
            dataByType: ["public.utf8-plain-text": Data("hidden".utf8)])
        let bytes = try PropertyListEncoder().encode([privateItem])
        XCTAssertThrowsError(try PasteImport.parse(bytes)) { error in
            XCTAssertEqual(error as? PasteImport.Skip, .concealed)
        }
        let packed = try (bytes as NSData).compressed(using: .lzfse) as Data
        XCTAssertThrowsError(try PasteImport.parse(packed)) { error in
            XCTAssertEqual(error as? PasteImport.Skip, .concealed)
        }
        var batch = PasteImport()
        batch.skipped = [.concealed: 2, .unsupported: 3]
        XCTAssertTrue(batch.summary.contains("Скрытые и временные записи: 2"))
        XCTAssertTrue(batch.summary.contains("Неподдерживаемые типы: 3"))
        XCTAssertFalse(batch.summary.contains("hidden"))
    }

    func testFormatsAndPrivacy() throws {
        func decode(_ maps: [[String: Data]], types: [String]? = nil) throws -> Clip? {
            let items = maps.map { PasteImport.Item(types: types, dataByType: $0) }
            let data = try JSONEncoder().encode(items)
            return try? PasteImport.parse(data).first?.0
        }
        let text = ["public.utf8-plain-text": Data("https://example.org".utf8)]
        XCTAssertEqual(try decode([text])?.kind, .link)
        let empty = ["public.utf8-plain-text": Data("  ".utf8)]
        let html = [
            "public.html": Data(
                "<head><title>ignore</title></head><p>Привет &amp; Hi</p><script>ignore</script><div>Two<br>Three</div>"
                    .utf8)
        ]
        XCTAssertEqual(try decode([html])?.text, "Привет & Hi\nTwo\nThree")
        XCTAssertEqual(
            try decode([text, empty, html])?.text, "https://example.org\nПривет & Hi\nTwo\nThree")
        XCTAssertNil(try decode([empty]))
        XCTAssertNil(try decode([["public.html": Data("<span>&nbsp;</span>".utf8)]]))
        XCTAssertEqual(
            try decode([empty.merging(html) { _, rhs in rhs }])?.text, "Привет & Hi\nTwo\nThree")
        XCTAssertNil(try decode([text], types: ["org.nspasteboard.ConcealedType"]))
        XCTAssertNil(try decode([text, ["org.nspasteboard.TransientType": Data()]]))
        let paths = ["/tmp/a b", "/tmp/c"]
        XCTAssertEqual(
            try decode(
                paths.map { ["public.file-url": URL(fileURLWithPath: $0).dataRepresentation] })?
                .files.map(\.path), paths)
        XCTAssertThrowsError(try PasteImport.parse(Data("broken".utf8)))
        let image = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                bitsPerPixel: 0
            ))
        let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        let mixed = try JSONEncoder().encode(
            [text, ["public.png": png]].map {
                PasteImport.Item(types: nil, dataByType: $0)
            })
        XCTAssertEqual(try PasteImport.parse(mixed).map { $0.0.kind }, [.link, .image])
        XCTAssertEqual(try decode([["public.png": png]])?.imageHash, PasteImport.hash(png))
    }

    @MainActor
    func testPasteDatabase() async throws {
        guard let model = try? PasteImport.model() else { throw XCTSkip("Requires Paste 7") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipStore(dir: dir)
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let source = try coordinator.addPersistentStore(
            type: .sqlite, at: dir.appendingPathComponent("db.sqlite"))
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        let big = String(repeating: "x", count: 2_000_000)
        for (index, text) in ["new", "old", big, "new"].enumerated() {
            let row = NSEntityDescription.insertNewObject(
                forEntityName: "ItemEntity", into: context)
            let data = NSEntityDescription.insertNewObject(
                forEntityName: "ItemDataEntity", into: context)
            let payload = [
                PasteImport.Item(
                    types: nil, dataByType: ["public.utf8-plain-text": Data(text.utf8)])
            ]
            let raw = try PropertyListEncoder().encode(payload)
            let bytes =
                index.isMultiple(of: 2)
                ? try (raw as NSData).compressed(using: .lzfse) as Data : raw
            data.setValue(bytes, forKey: "rawPasteboardItems")
            row.setValue(data, forKey: "data")
            row.setValue(UUID().uuidString, forKey: "identifier")
            row.setValue(UUID().uuidString, forKey: "checksum")
            row.setValue(Date(), forKey: "createdAt")
            row.setValue(Date().addingTimeInterval(-Double(index + 1)), forKey: "timestamp")
            row.setValue("title", forKey: "title")
        }
        try context.save()
        try coordinator.remove(source)
        store.add(Clip(kind: .text, text: "old"))
        _ = try await store.importPaste(from: dir)
        _ = try await store.importPaste(from: dir)
        let loaded = ClipStore(dir: dir)
        XCTAssertEqual(loaded.clips.count, 3)
        XCTAssertEqual(loaded.clips.prefix(2).compactMap(\.text), ["old", "new"])
        XCTAssertEqual(loaded.clips.last?.title, "title")
        XCTAssertTrue(loaded.clips.last.flatMap(loaded.fullText) == big)
        XCTAssertTrue(loaded.clips.last?.textFile?.hasSuffix(".txt.lzfse") == true)
        let expired = try PasteImport.read(
            folder: dir, destination: dir, seen: [], days: 0)
        XCTAssertEqual(expired.expired, 4)
        let stale = ClipStore(dir: dir)
        loaded.add(Clip(kind: .text, text: "more"))
        loaded.flush(wait: true)
        XCTAssertEqual(loaded.clips.prefix(3).compactMap(\.text), ["more", "old", "new"])
        XCTAssertTrue(loaded.clips.last.flatMap(loaded.fullText) == big)
        XCTAssertTrue(loaded.clips.last?.textFile?.hasSuffix(".txt.lzfse") == true)
        stale.clear()
        do {
            _ = try await stale.importPaste(from: dir)
            XCTFail("Stale write succeeded")
        } catch {
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: store.textsDir.path).count, 1)
            XCTAssertEqual(ClipStore(dir: dir).clips.count, 4)
        }
    }
}

final class RectangleFixture: NSObject, NSCoding {
    let width: Double
    init(width: Double) { self.width = width }
    required init?(coder: NSCoder) { return nil }
    func encode(with coder: NSCoder) {
        coder.encode(["Width": width, "Height": 30.0] as NSDictionary, forKey: "rectangle")
        coder.encode(4.0, forKey: "strokeWidth")
        coder.encode(0.0, forKey: "rotationAngle")
        coder.encode(0.0, forKey: "cornerRadius")
        coder.encode(false, forKey: "dashed")
        coder.encode(false, forKey: "hasShadow")
        coder.encode("1 0 0 1 kCGColorSpaceSRGB 1", forKey: "strokeColorString")
        coder.encode("1 1 kCGColorSpaceGenericGrayGamma2_2 1", forKey: "fillColorString")
    }
}

extension PasteImportTests {
    func testAnnotationRectangle() throws {
        func archive(_ width: Double) -> Data {
            let coder = NSKeyedArchiver(requiringSecureCoding: false)
            coder.setClassName("AKRectAnnotation", for: RectangleFixture.self)
            coder.encode(RectangleFixture(width: width), forKey: NSKeyedArchiveRootObjectKey)
            coder.finishEncoding()
            return coder.encodedData
        }
        let item = PasteImport.Item(
            types: nil, dataByType: ["com.apple.AnnotationKit.AnnotationItem": archive(20)])
        let data = try PropertyListEncoder().encode([item])
        let entry = try XCTUnwrap(PasteImport.parse(data).first)
        XCTAssertEqual(entry.0.kind, .image)
        let png = try XCTUnwrap(entry.1)
        let image = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(image.pixelsWide, 24)
        XCTAssertEqual(image.pixelsHigh, 34)
        XCTAssertEqual(image.colorAt(x: 1, y: 1)?.greenComponent, 0)
        XCTAssertEqual(image.colorAt(x: 10, y: 10)?.greenComponent, 1)
        XCTAssertNil(PasteRectangle.png(archive(100_000)))
    }
}
