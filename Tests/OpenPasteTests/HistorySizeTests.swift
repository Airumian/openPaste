import XCTest

@testable import OpenPaste

@MainActor
final class HistorySizeTests: XCTestCase {
    func testCountsStoredAttachmentsAndExcludesPinsAndFinderOriginals() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipStore(dir: dir)
        let empty = try await store.historyDiskUsage()
        XCTAssertEqual(empty, 0)
        let original = dir.appendingPathComponent("original")
        try Data(repeating: 1, count: 1_000_000).write(to: original)
        store.add(Clip(kind: .file, text: original.path))
        store.add(Clip(kind: .image, imageFile: "test.png"))
        let image = store.imagesDir.appendingPathComponent("test.png")
        try Data(repeating: 2, count: 80_000).write(to: image)
        store.flush(wait: true)

        let before = try await store.historyDiskUsage()
        let thumbnail = ClipStore.thumbnailURL(for: image)
        try Data(repeating: 3, count: 24_000).write(to: thumbnail)
        let after = try await store.historyDiskUsage()
        func allocated(_ url: URL) throws -> Int64 {
            let values = try url.resourceValues(forKeys: [.totalFileAllocatedSizeKey])
            return Int64(try XCTUnwrap(values.totalFileAllocatedSize))
        }
        XCTAssertGreaterThan(before, try allocated(image))
        XCTAssertLessThan(before, try allocated(original))
        XCTAssertEqual(after - before, try allocated(thumbnail))

        let board = store.addPinboard(name: "Pinned")
        store.add(Clip(kind: .text, text: String(repeating: "x", count: 2_000_000), pinboardID: board.id))
        store.flush(wait: true)
        let withPin = try await store.historyDiskUsage()
        XCTAssertLessThan(withPin, 500_000)
        XCTAssertGreaterThanOrEqual(withPin, try allocated(image) + allocated(thumbnail))
        store.clear()
        store.flush(wait: true)
        let cleared = try await store.historyDiskUsage()
        XCTAssertEqual(cleared, 0)
        XCTAssertEqual(store.clips.count, 1)
    }

    func testCountsUnloadedLargeTextsAfterRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipStore(dir: dir)
        store.add(Clip(kind: .text, text: String(repeating: "x", count: 150_000)))
        for i in 0..<40 { store.add(Clip(kind: .text, text: "item \(i)")) }
        store.flush(wait: true)
        let reopened = ClipStore(dir: dir)
        let size = try await reopened.historyDiskUsage()
        XCTAssertGreaterThan(size, 0)
        XCTAssertLessThan(size, 150_000)
        XCTAssertTrue(reopened.clips.last?.isDeferred == true)
    }
}
