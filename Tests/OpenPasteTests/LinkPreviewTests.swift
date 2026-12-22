import XCTest

@testable import OpenPaste

final class LinkPreviewTests: XCTestCase {
    let base = URL(string: "https://example.org/news/page")!

    func testOpenGraph() throws {
        let html = """
            <!doctype html><html><head><title>Fallback</title>
            <meta content='Заголовок &amp; текст' property='og:title'>
            <meta property='og:description' content='Две   строки'>
            <meta name="og:image" content="../cover.jpg">
            <meta property="og:image" content="second.jpg">
            </head><body>
            """
        let data = try XCTUnwrap(LinkMetadata.parse(Data(html.utf8), base: base))
        XCTAssertEqual(data.title, "Заголовок & текст")
        XCTAssertEqual(data.description, "Две строки")
        XCTAssertEqual(data.imageURL?.absoluteString, "https://example.org/cover.jpg")
    }

    func testFallbacks() throws {
        let html = "<head><title> Page </title><meta name='description' content='Info'></head>"
        let metadata = try XCTUnwrap(LinkMetadata.parse(Data(html.utf8), base: base))
        XCTAssertEqual(metadata.title, "Page")
        XCTAssertEqual(metadata.description, "Info")
        XCTAssertNil(metadata.imageURL)
        XCTAssertNil(
            LinkMetadata.parse(Data("<html><body>No metadata</body></html>".utf8), base: base))
    }

    func testURLPolicy() throws {
        XCTAssertTrue(LinkPreviewLoader.allowed(base))
        for value in [
            "file:///tmp/file", "http://example.org", "https://example.org:8080",
            "https://user:pass@example.org", "https://localhost", "https://device.local",
            "https://127.0.0.1", "https://[::1]", "https://example.org/?access_token=test",
        ] {
            XCTAssertFalse(LinkPreviewLoader.allowed(try XCTUnwrap(URL(string: value))), value)
        }
        for address: UInt32 in [0x7f00_0001, 0x0a00_0002, 0xac10_0000, 0xc0a8_0001, 0xa9fe_0001] {
            XCTAssertFalse(LinkPreviewLoader.publicIPv4(address))
        }
        XCTAssertTrue(LinkPreviewLoader.publicIPv4(0x0808_0808))
    }
}
