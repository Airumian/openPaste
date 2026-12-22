import AppKit
import XCTest

@testable import OpenPaste

final class IntelligentSuggestionsTests: XCTestCase {
    func testSuggestionsDisabledByDefault() {
        let state = PanelState()
        state.query = "keep"
        state.toggleSuggestions()
        XCTAssertFalse(state.suggestionsEnabled)
        XCTAssertNil(state.suggestionRequest)
        XCTAssertEqual(state.query, "keep")
    }

    func testLocalModeAvailableButProtectedContextDoesNotOfferResults() {
        let state = PanelState(suggestionsEnabled: true)
        state.query = "keep"
        state.toggleSuggestions()
        XCTAssertTrue(state.suggesting)
        XCTAssertEqual(state.query, "")
        let unknown = SuggestionContext(kind: "unknown", topic: "example", app: "editor")
        XCTAssertNil(
            unknown.score(Clip(kind: .text, text: "example", appBundleID: "editor"), position: 0))
    }

    func testSwitchingModesClearsSuggestionRequest() {
        let state = PanelState(suggestionsEnabled: true)
        state.board = UUID()
        state.query = "a"
        state.toggleSuggestions()
        XCTAssertTrue(state.preparingSuggestions)
        XCTAssertNil(state.board)
        XCTAssertTrue(state.query.isEmpty)
        XCTAssertFalse(state.searchExpanded)
        state.query = "новый поиск"
        XCTAssertFalse(state.suggesting)
        state.toggleSuggestions()
        state.board = UUID()
        XCTAssertFalse(state.suggesting)
        state.toggleSuggestions()
        state.toggleSuggestions()
        XCTAssertFalse(state.suggesting)
    }

    func testTargetTypes() {
        for (kind, text) in [
            ("email", "me@example.org"), ("color", "#FFA320"), ("phone", "+7 (495) 000-00-00"),
            ("terminal", "git diff"), ("code", "let v = 2"),
        ] {
            let context = SuggestionContext(kind: kind, topic: "", app: nil)
            XCTAssertNotNil(context.score(Clip(kind: .text, text: text), position: 0))
            XCTAssertNil(context.score(Clip(kind: .text, text: "unrelated"), position: 0))
        }
    }

    @MainActor
    func testRankAcrossPagesWithoutReorderingHistory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipStore(dir: dir)
        let match = Clip(kind: .link, text: "https://example.org/flights")
        store.add(match)
        for i in 0..<90 {
            store.add(Clip(kind: .link, text: "https://example.org/\(i)"))
        }
        let board = store.addPinboard(name: "Pinned")
        store.add(
            Clip(kind: .link, text: "https://example.org/flights/again", pinboardID: board.id))
        store.add(Clip(kind: .text, text: "flights"))
        store.flush(wait: true)
        let cold = ClipStore(dir: dir)
        let before = cold.clips
        let ids = try await cold.suggestions(
            for: SuggestionContext(kind: "url", topic: "flights", app: nil))
        XCTAssertEqual(ids.count, 8)
        XCTAssertEqual(ids.first, match.id)
        XCTAssertEqual(cold.clips, before)
        let state = PanelState(suggestionsEnabled: true)
        state.isVisible = true
        state.destination = .current
        state.toggleSuggestions()
        let token = try XCTUnwrap(state.suggestionRequest)
        await state.suggest(token, store: cold) { _ in
            SuggestionContext(kind: "url", topic: "flights", app: nil)
        }
        XCTAssertEqual(state.visibleClips(cold).map(\.id), ids)
        XCTAssertEqual(state.cursor, match.id)
        state.endSuggestions()
        state.toggleSuggestions()
        await state.suggest(try XCTUnwrap(state.suggestionRequest), store: cold) { _ in
            state.query = "flights"
            return SuggestionContext(kind: "email", topic: "", app: nil)
        }
        XCTAssertFalse(state.suggesting)
        XCTAssertNil(state.suggestedIDs)
        XCTAssertFalse(
            ids.contains { id in before.contains { $0.id == id && $0.pinboardID != nil } })
    }
}
