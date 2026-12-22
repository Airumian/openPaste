import AppKit
import XCTest

@testable import OpenPaste

final class HistoryPagingTests: XCTestCase {
    private func fixture(count: Int = 300) throws -> ClipStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let rows = (0..<count).map { index in
            Clip(kind: .text, text: "Запись \(index)", richText: Data("RTF \(index)".utf8))
        }
        try ClipDatabase(dir: dir).save(clips: rows, pinboards: [], changed: [])
        return ClipStore(dir: dir)
    }

    @MainActor
    func testDistantPagesAndSearchLeaveScrollOrderIntact() async throws {
        let store = try fixture(count: 5000)
        let order = store.clips.map(\.id)
        XCTAssertEqual(store.clips.filter { !$0.isDeferred }.count, 32)
        XCTAssertNil(store.clips.last?.richText)
        let hits = try await store.search("зАПИсь 4999", board: nil)
        XCTAssertEqual(hits.map(\.id), [order[4999]])
        XCTAssertEqual(store.fullText(hits[0]), "Запись 4999")
        for i in [31, 32, 90, 4900, 4999, 33, 1000, 32] {
            let item = try await store.page(at: i, in: store.clips)
            XCTAssertEqual(item.text, "Запись \(i)")
            XCTAssertEqual(item.richText, Data("RTF \(i)".utf8))
        }
        XCTAssertEqual(store.clips.map(\.id), order)
        XCTAssertEqual(store.clips.filter { !$0.isDeferred }.count, 32)
        let state = PanelState()
        state.query = "Запись 12"
        let stale = state.request(store)
        state.query = "Запись 4998"
        await state.updateSearch(stale, store: store)
        XCTAssertNil(state.searchResult)
        await state.updateSearch(state.request(store), store: store)
        XCTAssertEqual(state.visibleClips(store).map(\.id), [order[4998]])
    }

    @MainActor
    func testSearchKeepsLastFrameUntilNextPageIsReady() async throws {
        let store = try fixture()
        let state = PanelState()
        state.query = "Запись 2"
        let pending = state.displayedClips(store)
        XCTAssertEqual(pending.rows.map(\.id), store.clips.map(\.id))
        XCTAssertEqual(pending.query, "")

        await state.updateSearch(state.request(store), store: store)
        let first = state.displayedClips(store)
        XCTAssertEqual(first.query, "Запись 2")
        XCTAssertTrue(first.rows.prefix(ClipDatabase.pageSize).allSatisfy { !$0.isDeferred })
        XCTAssertTrue(first.rows.last?.isDeferred == true)

        state.query = "Запись 299"
        XCTAssertEqual(state.displayedClips(store).rows, first.rows)
        XCTAssertEqual(state.visibleClips(store).first?.id, store.clips.last?.id)
        await state.updateSearch(state.request(store), store: store)
        XCTAssertEqual(state.displayedClips(store).rows.first?.text, "Запись 299")
        XCTAssertTrue(store.clips.last?.isDeferred == true)

        state.query = "no matches"
        await state.updateSearch(state.request(store), store: store)
        state.query = "Запись"
        XCTAssertTrue(state.displayedClips(store).rows.isEmpty)
        state.query = ""
        XCTAssertEqual(state.displayedClips(store).rows.count, store.clips.count)
    }

    func testDeferredEditsAndUndoPreserveRichText() throws {
        let store = try fixture()
        let old = store.clips[111]
        store.rename(old, to: "Метка")
        store.flush(wait: true)
        XCTAssertEqual(store.filtered("метка").first?.id, old.id)
        let restored = try store.materialize(store.clips[111])
        XCTAssertEqual(restored.richText, Data("RTF 111".utf8))
        store.delete([store.clips[112], store.clips[198]])
        store.flush(wait: true)
        XCTAssertEqual(store.undoDelete()?.text, "Запись 112")
        store.flush(wait: true)
        try store.editContents(of: old.id, text: "changed", richText: nil)
        XCTAssertTrue(store.filtered("Запись 111").isEmpty)
        store.flush(wait: true)
        let reopened = ClipStore(dir: store.dir)
        XCTAssertEqual(try reopened.materialize(reopened.clips[111]).text, "changed")
        XCTAssertEqual(try reopened.materialize(reopened.clips[198]).richText, Data("RTF 198".utf8))
        XCTAssertNil(store.persistenceError)
    }

    func testColdPinPasteAndDeduplication() throws {
        let store = try fixture()
        let board = store.addPinboard(name: "Pinned")
        let old = store.clips[280]
        store.pin(old, to: board)
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        store.copy(old, to: pb)
        XCTAssertEqual(pb.string(forType: .string), "Запись 280")
        XCTAssertEqual(pb.data(forType: .rtf), Data("RTF 280".utf8))
        store.add(Clip(kind: .text, text: "Запись 299"))
        store.flush(wait: true)
        let loaded = ClipStore(dir: store.dir)
        XCTAssertEqual(loaded.filtered("").count, 300)
        XCTAssertEqual(loaded.filtered("Запись 280", board: board.id).count, 1)
        XCTAssertEqual(loaded.filtered("Запись 299").count, 1)
    }
}
