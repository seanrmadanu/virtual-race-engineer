import CoreVideo
import XCTest

/// The road found from its surface, the bend read from two road features, and
/// how both reach guidance.
final class RoadSurfaceTests: XCTestCase {
    /// A grey road on grass under a blue sky, seen from the chase camera.
    /// `bend` is K (see `RoadBend`): the centre swings by K / (rows below the horizon).
    private func roadFrame(bend: Double = 0, halfWidth: Double = 1.7, road: Bool = true) -> CVPixelBuffer {
        var result: CVPixelBuffer?
        CVPixelBufferCreate(nil, 960, 540, kCVPixelFormatType_32BGRA, nil, &result)
        let buffer = result!
        CVPixelBufferLockBaseAddress(buffer, [])
        let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<540 {
            let ny = (Double(y) + 0.5) / 540, t = ny - 0.40
            let centre = 0.5 + (t > 0 ? bend * (1 / t - 1 / 0.4) : 0)
            for x in 0..<960 {
                let nx = (Double(x) + 0.5) / 960
                var colour: (UInt8, UInt8, UInt8) = t <= 0 ? (225, 160, 110) : (50, 140, 60)   // b, g, r
                if road, t > 0, abs(nx - centre) <= halfWidth * t { colour = (112, 110, 110) }
                let i = y * stride + x * 4
                bytes[i] = colour.0; bytes[i + 1] = colour.1; bytes[i + 2] = colour.2; bytes[i + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    /// A quadratic through three points of `x(y)`, as the detectors produce.
    private func curve(from low: Double, to high: Double, _ x: (Double) -> Double) -> RoadLineDetector.Curve {
        let middle = (low + high) / 2, h = (high - low) / 2
        let x0 = x(low), x1 = x(middle), x2 = x(high)
        let c = (x0 - 2 * x1 + x2) / (2 * h * h), b = (x2 - x0) / (2 * h) - 2 * c * (middle - 0.6)
        let a = x1 - b * (middle - 0.6) - c * (middle - 0.6) * (middle - 0.6)
        return RoadLineDetector.Curve(a: a, b: b, c: c, minY: low, maxY: high, rows: 30, color: .white)
    }

    func testFindsBothEdgesOfAStraightRoadAndReadsItAsStraight() throws {
        let detector = RoadSurfaceDetector()
        let rows = try XCTUnwrap(detector.rows(in: roadFrame()))
        XCTAssertGreaterThan(rows.count, 50)
        var checked = 0
        for row in rows {
            let t = row.y - 0.40
            if let left = row.left { XCTAssertEqual(left, 0.5 - 1.7 * t, accuracy: 0.012, "left at \(row.y)"); checked += 1 }
            if let right = row.right { XCTAssertEqual(right, 0.5 + 1.7 * t, accuracy: 0.012, "right at \(row.y)"); checked += 1 }
        }
        XCTAssertGreaterThan(checked, 40)
        // A narrower road disappears behind the car between its roof line and
        // its widest point: no edge may be invented at the car's outline there.
        let narrow = try XCTUnwrap(detector.rows(in: roadFrame(halfWidth: 1.2)))
        let hidden = narrow.filter { ($0.y > 0.475 && $0.y < 0.49) || ($0.y > 0.50 && $0.y < 0.55) }
        XCTAssertGreaterThan(hidden.count, 8)
        XCTAssertTrue(hidden.allSatisfy { $0.left == nil && $0.right == nil })
        XCTAssertTrue(narrow.contains { $0.y > 0.62 && $0.left != nil && $0.right != nil }, "and found again beside the car")
        let fit = try XCTUnwrap(detector.analyze(roadFrame(), camera: .chase))
        XCTAssertNotNil(fit.left); XCTAssertNotNil(fit.right)
        XCTAssertEqual(RoadBend.direction(for: fit.bend?.curvature), "straight")
        XCTAssertNil(detector.analyze(roadFrame(), camera: .cockpit), "chase camera only")
    }

    func testReadsWhichWayTheRoadAheadBends() throws {
        let detector = RoadSurfaceDetector()
        for (bend, direction) in [(0.006, "right"), (-0.006, "left")] {
            let fit = try XCTUnwrap(detector.analyze(roadFrame(bend: bend), camera: .chase))
            let reading = try XCTUnwrap(fit.bend, direction)
            XCTAssertEqual(reading.curvature, bend, accuracy: 0.003)
            XCTAssertEqual(RoadBend.direction(for: reading.curvature), direction)
        }
    }

    func testNoVergeMeansNoEdges() {
        // Nothing but one colour: there is no edge to find, and none is made up.
        XCTAssertNil(RoadSurfaceDetector().analyze(roadFrame(road: false), camera: .chase))
    }

    func testTwoRoadFeaturesGiveTheBendWhateverTheCarsAngle() throws {
        let straight = RoadBend.reading(curve(from: 0.44, to: 0.60) { 0.5 - 1.2 * ($0 - 0.40) },
                                        curve(from: 0.44, to: 0.60) { 0.5 + 1.2 * ($0 - 0.40) })
        XCTAssertEqual(try XCTUnwrap(straight).curvature, 0, accuracy: 0.0005)
        // The car is at an angle to a straight road: both features lean the same way.
        let angled = RoadBend.reading(curve(from: 0.44, to: 0.60) { 0.45 - 0.7 * ($0 - 0.40) },
                                      curve(from: 0.44, to: 0.60) { 0.45 + 1.7 * ($0 - 0.40) })
        XCTAssertEqual(try XCTUnwrap(angled).curvature, 0, accuracy: 0.0005)
        for sign in [1.0, -1.0] {
            let swing = { (y: Double) in sign * 0.008 * (1 / (y - 0.40) - 2.5) }
            let reading = RoadBend.reading(curve(from: 0.44, to: 0.56) { 0.5 - 1.2 * ($0 - 0.40) + swing($0) },
                                           curve(from: 0.44, to: 0.56) { 0.5 + 1.2 * ($0 - 0.40) + swing($0) })
            XCTAssertEqual(RoadBend.direction(for: reading?.curvature), sign > 0 ? "right" : "left")
        }
    }

    func testACrestIsNotABend() throws {
        // Over a crest both features flare outward by the same factor. One
        // feature alone would look like a turn; the pair cancels it, even
        // when the two sit unevenly either side of the camera.
        let flare = { (y: Double) in (y - 0.40) * (1 + 2.5 * (0.60 - y)) }
        let reading = RoadBend.reading(curve(from: 0.44, to: 0.60) { 0.5 - 0.4 * flare($0) },
                                       curve(from: 0.44, to: 0.60) { 0.5 + 1.6 * flare($0) })
        XCTAssertEqual(try XCTUnwrap(reading).curvature, 0, accuracy: 0.0005)
    }

    func testCloseNeighboursAndPairsSeenOnlyBesideTheCarAreNotUsed() {
        // The two stripes of a double centre line.
        XCTAssertNil(RoadBend.reading(curve(from: 0.44, to: 0.60) { 0.5 - 1.2 * ($0 - 0.40) },
                                      curve(from: 0.44, to: 0.60) { 0.5 - 1.05 * ($0 - 0.40) }))
        // A whole lane apart, but only beside the car: a bend barely shows there.
        XCTAssertNil(RoadBend.reading(curve(from: 0.64, to: 0.78) { 0.5 - 1.2 * ($0 - 0.40) },
                                      curve(from: 0.64, to: 0.78) { 0.5 + 1.2 * ($0 - 0.40) }))
        // Lines that would meet far above or below the horizon are not road features.
        XCTAssertNil(RoadBend.reading(curve(from: 0.44, to: 0.60) { 0.3 - 0.7 * ($0 - 0.10) },
                                      curve(from: 0.44, to: 0.60) { 0.3 + 0.7 * ($0 - 0.10) }))
        XCTAssertNil(RoadBend.curvature(of: [curve(from: 0.44, to: 0.60) { 0.5 - 1.2 * ($0 - 0.40) }]), "one feature is never enough")
    }

    func testOneBadPairCannotMoveTheReading() throws {
        let good = [RoadBend.Reading(curvature: 0.0002, weight: 8), RoadBend.Reading(curvature: -0.0003, weight: 6)]
        let reading = try XCTUnwrap(RoadBend.curvature(of: [], with: good + [RoadBend.Reading(curvature: 0.09, weight: 4)]))
        XCTAssertEqual(reading.value, 0.0002, accuracy: 0.0001)
        XCTAssertEqual(reading.pairs, 3)
    }

    func testRoadEdgesMustBeSeenAFewTimesAndNeverOutliveTheirPixelsForGuidance() {
        var tracker = RoadLineTracker()
        let fit = RoadSurfaceFit(left: curve(from: 0.44, to: 0.60) { 0.5 - 1.7 * ($0 - 0.40) },
                                 right: curve(from: 0.44, to: 0.60) { 0.5 + 1.7 * ($0 - 0.40) },
                                 bend: RoadBend.Reading(curvature: 0.012, weight: 10))
        var result = tracker.update(candidates: [], surface: fit, at: 1)
        XCTAssertNil(result.observation.surface, "one sighting is not enough")
        XCTAssertEqual(result.observation.bend, "right")
        for i in 1..<6 { result = tracker.update(candidates: [], surface: fit, at: 1 + Double(i) / 60) }
        XCTAssertEqual(result.observation.surface?.left.count, 16)
        XCTAssertEqual(result.observation.surface?.right.count, 16)
        XCTAssertEqual(result.observation.currentBendDirection, "right")
        XCTAssertTrue(result.observation.hasBendEvidence)
        XCTAssertFalse(result.observation.hasCorridor, "road edges are not a painted lane")

        // A frame with no road: guidance gets nothing, the drawing holds briefly.
        result = tracker.update(candidates: [], surface: nil, at: 1.1)
        XCTAssertNil(result.observation.surface); XCTAssertNil(result.observation.bend)
        XCTAssertEqual(result.observation.currentBendDirection, "unknown")
        XCTAssertNotNil(result.display.surface); XCTAssertEqual(result.display.bend, "right")
        result = tracker.update(candidates: [], surface: nil, at: 1.45)
        XCTAssertNil(result.display.bend, "a held reading expires")
        // An edge somewhere else entirely starts over.
        let moved = RoadSurfaceFit(left: curve(from: 0.44, to: 0.60) { 0.2 - 0.5 * ($0 - 0.40) }, right: nil, bend: nil)
        result = tracker.update(candidates: [], surface: moved, at: 1.47)
        XCTAssertTrue(result.observation.surface?.left.isEmpty ?? true)
    }

    func testAStraightRoadAheadIsNotPassedToGuidance() throws {
        var road = RoadLineObservation.unavailable(at: 5, reason: "fixture")
        road.curvature = 0.0003; road.bend = "straight"
        XCTAssertEqual(road.currentBendDirection, "unknown", "a junction turn looks like a straight road")
        XCTAssertFalse(road.hasBendEvidence)
        road.curvature = -0.011; road.bend = "left"
        road.surface = RoadSurfaceEdges(left: [RoadPoint(x: 0.2, y: 0.5), RoadPoint(x: 0.1, y: 0.6)], right: [])
        XCTAssertEqual(road.currentBendDirection, "left")
        XCTAssertTrue(road.hasBendEvidence)
        XCTAssertGreaterThanOrEqual(road.evidenceConfidence, 0.65)
        let decoded = try JSONDecoder().decode(RoadLineObservation.self, from: JSONEncoder().encode(road))
        XCTAssertEqual(decoded, road)
    }

    func testRoadEdgesFadeInOnTheOverlayAndAreMarkedAsEdges() {
        let animator = RoadOverlayAnimator()
        var road = RoadLineObservation.unavailable(at: 1, reason: "fixture")
        road.surface = RoadSurfaceEdges(left: (0..<16).map { RoadPoint(x: 0.3 - Double($0) * 0.01, y: 0.45 + Double($0) * 0.01) },
                                        right: (0..<16).map { RoadPoint(x: 0.7 + Double($0) * 0.01, y: 0.45 + Double($0) * 0.01) })
        var frame = animator.frame(for: road, at: 1)
        XCTAssertTrue(frame.strokes.allSatisfy { $0.opacity < 0.2 }, "edges fade in, never pop")
        for time in [1.1, 1.2, 1.3] { frame = animator.frame(for: road, at: time) }
        XCTAssertEqual(frame.strokes.filter(\.isRoadEdge).count, 2)
        XCTAssertTrue(frame.strokes.filter(\.isRoadEdge).allSatisfy { $0.opacity == 1 && !$0.isBoundary })
    }
}
