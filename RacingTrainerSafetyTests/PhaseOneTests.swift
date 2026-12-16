import XCTest

final class PhaseOneTests: XCTestCase {
    func testBadSpeedDoesNotPoisonNextFrameOrRefreshAnOldSpeed() {
        var filter = SpeedReadingFilter()
        XCTAssertTrue(filter.accept(136, at: 1))
        XCTAssertFalse(filter.accept(36, at: 1.1))
        XCTAssertEqual(filter.display(at: 1.1), 136)
        XCTAssertTrue(filter.accept(134, at: 1.2))
        XCTAssertFalse(filter.accept(nil, at: 1.4))
        XCTAssertNil(filter.display(at: 1.51))
        XCTAssertFalse(filter.accept(501, at: 1.6))
    }

    func testJumpRequiresDistinctCorroboration() {
        var filter = SpeedReadingFilter()
        XCTAssertTrue(filter.accept(115, at: 2))
        XCTAssertFalse(filter.accept(66, at: 2.1))
        XCTAssertFalse(filter.accept(66, at: 2.1))
        XCTAssertTrue(filter.accept(64, at: 2.2))
        XCTAssertEqual(filter.display(at: 2.2), 64)
    }

    func testRearOnlyRouteIsNotAnUpcomingBend() {
        let analyzer = MinimapGeometryAnalyzer()
        func route(_ rows: ClosedRange<Int>) -> MinimapGeometryResult {
            var data = Data(repeating: 0, count: 10000)
            for y in rows { data[y*100+50] = 255 }
            return analyzer.analyze(mask: MinimapRouteMask(width: 100, height: 100, pixels: data),
                                    playerAnchor: MinimapPoint(x: 0.5, y: 0.66), previousPath: [])
        }
        let rear = route(72...92)
        XCTAssertFalse(rear.isValid)
        XCTAssertEqual(rear.reason, "route_behind_player")
        XCTAssertTrue(route(10...60).isValid)
        XCTAssertTrue(route(10...92).isValid)
    }
}
