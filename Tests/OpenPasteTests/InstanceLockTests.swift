import XCTest

@testable import OpenPaste

final class InstanceLockTests: XCTestCase {
    func testExclusiveAccessAndRelaunch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(".instance.lock")
        do {
            let first = try XCTUnwrap(InstanceLock(directory: dir))
            try withExtendedLifetime(first) {
                XCTAssertNil(try InstanceLock(directory: dir))
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNotNil(try InstanceLock(directory: dir))
    }
}
