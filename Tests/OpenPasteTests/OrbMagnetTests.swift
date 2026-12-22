import XCTest

@testable import OpenPaste

final class OrbMagnetTests: XCTestCase {
    func testFollowsPointerWithoutOvershooting() {
        let origin = OrbMagnet.origin
        XCTAssertEqual(OrbMagnet.pull(origin), .zero)
        for x in stride(from: -120, through: 120, by: 2) {
            let pull = OrbMagnet.pull(CGPoint(x: origin.x + CGFloat(x), y: origin.y))
            XCTAssertEqual(pull.height, 0)
            XCTAssertLessThanOrEqual(abs(pull.width), min(4.5, CGFloat(abs(x))))
            if abs(x) >= 112 { XCTAssertEqual(pull, .zero) }
            else if x != 0 { XCTAssertGreaterThan(pull.width * CGFloat(x), 0) }
        }
    }

    func testDiagonalPullStaysWithinFourPoints() {
        for d in 1...80 {
            let p = CGFloat(d) + OrbMagnet.origin.x
            let pull = OrbMagnet.pull(CGPoint(x: p, y: p))
            XCTAssertLessThan(hypot(pull.width, pull.height), 4)
        }
    }

    func testExitResetsPull() {
        let magnet = OrbMagnet()
        magnet.track(CGPoint(x: 48, y: 12))
        XCTAssertEqual(magnet.offset.width, -magnet.offset.height)
        XCTAssertGreaterThan(magnet.offset.width, 0)
        magnet.track(nil)
        XCTAssertEqual(magnet.offset, .zero)
    }
}
