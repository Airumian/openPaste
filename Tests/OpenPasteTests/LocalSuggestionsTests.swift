import AppKit
import XCTest

@testable import OpenPaste

final class LocalSuggestionsTests: XCTestCase {
    func testRulesWithoutScreenAccess() {
        for (app, label, expected) in [
            ("com.apple.Terminal", "", "terminal"),
            ("com.jetbrains.WebStorm", "", "code"),
            ("ru.keepcoder.Telegram", "", "message"),
            ("com.apple.Safari", "Номер телефона", "phone"),
            ("com.apple.Safari", "Введите ссылку", "url"),
            ("com.apple.Safari", "Электронная почта", "email"),
            ("com.apple.Safari", "Password", "unknown"),
            ("com.apple.Safari", "Код подтверждения", "unknown"),
        ] {
            XCTAssertEqual(
                LocalSuggestions.classify(app: app, hint: label, lines: []).kind, expected)
        }
    }

    func testFieldWinsAndPasswordsStayProtected() {
        let context = LocalSuggestions.classify(
            app: "browser", hint: "E-mail", lines: ["Мобильный телефон"])
        XCTAssertEqual(context.kind, "email")
        XCTAssertEqual(
            LocalSuggestions.classify(app: "browser", hint: "", lines: ["Пароль"]).kind, "unknown")
        let code = LocalSuggestions.classify(
            app: "com.apple.dt.Xcode", hint: "", lines: ["url = target"])
        XCTAssertEqual(code.kind, "code")
    }

    @MainActor
    func testVisionReadsFocusedRussianLabel() async throws {
        let width = 900
        let height = 480
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width,
                pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let graphics = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        NSColor.white.setFill()
        CGRect(x: 0, y: 0, width: width, height: height).fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.black,
        ]
        ("Номер телефона" as NSString).draw(at: CGPoint(x: 60, y: 370), withAttributes: attributes)
        ("Электронная почта" as NSString).draw(
            at: CGPoint(x: 60, y: 70), withAttributes: attributes)
        NSGraphicsContext.restoreGraphicsState()
        let image = try XCTUnwrap(bitmap.cgImage)
        let window = CGRect(x: -100, y: 50, width: width, height: height)
        let region = LocalSuggestions.region(
            field: CGRect(x: -40, y: 112, width: 420, height: 54), window: window)
        let lines = try await LocalSuggestions.recognize(image, region: region)
        XCTAssertEqual(
            LocalSuggestions.classify(app: nil, hint: "", lines: lines).kind, "phone", "\(lines)")
        XCTAssertFalse(lines.joined().contains("почта"))
    }

    func testColdVisionUsesRulesWithoutWaiting() async {
        let result = await LocalSuggestions.withinBudget(.milliseconds(20)) {
            try await Task.sleep(for: .seconds(10))
            return ["Email"]
        }
        XCTAssertEqual(result, [])
        XCTAssertEqual(
            LocalSuggestions.classify(app: "com.apple.Terminal", hint: "", lines: result).kind,
            "terminal")
        let fast = await LocalSuggestions.withinBudget { ["Номер телефона"] }
        XCTAssertEqual(fast, ["Номер телефона"])
    }

    func testPasteFrequencyBoostsRepeatedChoice() {
        let clip = Clip(kind: .text, text: "hello")
        var context = LocalSuggestions.classify(app: "ru.keepcoder.Telegram", hint: "", lines: [])
        let previous = context.score(clip, position: 100)
        context.pasteCounts[clip.id] = 4
        XCTAssertGreaterThan(context.score(clip, position: 100) ?? 0, previous ?? 0)
    }
}
