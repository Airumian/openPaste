import LinkPresentation
import UniformTypeIdentifiers
import XCTest

@testable import OpenPaste

final class LinkPreviewTests: XCTestCase {
    let base = URL(string: "https://example.org/news/page")!

    func testSystemMetadataWithTitleOnly() async {
        let metadata = LPLinkMetadata()
        metadata.title = "  Заголовок  страницы  "
        let preview = await LinkPreview(metadata)
        XCTAssertEqual(preview?.title, "Заголовок страницы")
        XCTAssertNil(preview?.image)
    }

    func testMissingMetadata() async {
        let metadata = LPLinkMetadata()
        metadata.title = "  "
        let preview = await LinkPreview(metadata)
        XCTAssertNil(preview)
    }

    func testSystemImageWithoutTitle() async throws {
        let metadata = LPLinkMetadata()
        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        metadata.imageProvider = NSItemProvider(item: png as NSData, typeIdentifier: UTType.png.identifier)
        let preview = await LinkPreview(metadata)
        XCTAssertEqual(preview?.image?.width, 1)
        XCTAssertNil(preview?.title)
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
