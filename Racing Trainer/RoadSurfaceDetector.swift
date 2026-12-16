import CoreGraphics
import CoreVideo
import Foundation

/// The road's own edges, found from its surface instead of its paint.
/// Coordinates are fractions of the full frame, top-left origin. Each edge is
/// sampled over the rows where it was seen; either may be empty.
nonisolated struct RoadSurfaceEdges: Codable, Equatable, Sendable {
    let left: [RoadPoint]
    let right: [RoadPoint]
}

/// Where the road surface ends on one image row.
nonisolated struct RoadSurfaceRow: Equatable, Sendable {
    let y: Double
    /// nil where the edge is out of view on that side (frame edge, HUD, the car).
    var left: Double?
    var right: Double?
}

/// One frame's fitted road edges, before any smoothing over time.
nonisolated struct RoadSurfaceFit: Equatable, Sendable {
    var left: RoadLineDetector.Curve?
    var right: RoadLineDetector.Curve?
    /// The bend read straight from rows where both edges were found.
    var bend: RoadBend.Reading?
}

/// Finds the road when there is no paint to go by. It learns the surface
/// colour from beside and just ahead of the car (the car is on the road), then
/// walks up the picture row by row, following the stretch of that colour the
/// car is on and noting where it ends on each side.
///
/// Uses one frame: no minimap, wheel, pedal or other frame.
nonisolated struct RoadSurfaceDetector {
    static let columns = 480
    /// Rows searched, as fractions of frame height (the horizon is near 0.40).
    static let band = 0.43...0.80
    static let rowsPerFrame = 180.0

    /// Where the surface colour is learned: beside the car and just above its roof.
    static let seedRegions = [CGRect(x: 0.24, y: 0.62, width: 0.07, height: 0.10),
                              CGRect(x: 0.69, y: 0.62, width: 0.07, height: 0.10),
                              CGRect(x: 0.44, y: 0.455, width: 0.12, height: 0.03)]

    /// The player's car in the chase camera: its body from `carBodyTop` down,
    /// its roof above that. Wider than any one car, so wings and mirrors fit.
    static let carRoofTop = 0.47, carBodyTop = 0.50
    static let carRoof = 0.38...0.62, carBody = 0.315...0.685

    /// Colour tolerances, as fractions of brightness. Shade makes asphalt bluer,
    /// so more is allowed toward blue than toward the green and yellow of verges.
    static let greenLimit: Float = 0.085, redLimit: Float = 0.14
    static let yellowLimit: Float = 0.20, blueLimit: Float = 0.26

    func analyze(_ buffer: CVPixelBuffer, camera: RoadCameraMode) -> RoadSurfaceFit? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard width >= 480, height >= 270, abs(Double(width) / Double(height) - 16 / 9.0) < 0.03,
              let rows = rows(in: buffer, camera: camera) else { return nil }
        return fit(rows)
    }

    // MARK: Pixels

    /// Road extent per row, nearest row first. nil when the surface colour
    /// beside the car is not consistent enough to learn from.
    func rows(in buffer: CVPixelBuffer, camera: RoadCameraMode = .chase) -> [RoadSurfaceRow]? {
        var none: [UInt8]? = nil
        return rows(in: buffer, mask: &none, camera: camera)
    }

    /// `mask`, when not nil, receives each cell's class for inspection
    /// (rows top to bottom, `columns` cells each): 1 road colour, 0 other, 2 hidden.
    func rows(in buffer: CVPixelBuffer, mask: inout [UInt8]?, camera: RoadCameraMode = .chase) -> [RoadSurfaceRow]? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let columns = Self.columns
        let firstRow = Int((Self.band.lowerBound * Self.rowsPerFrame).rounded(.up))
        // Exclude the dashboard and learn pavement through the windshield.
        let bottom = camera == .chase ? Self.band.upperBound : 0.64
        let lastRow = Int((bottom * Self.rowsPerFrame).rounded(.down))
        let rowCount = lastRow - firstRow + 1
        let cellWidth = Double(width) / Double(columns)
        // Two samples per cell soften compression noise and grass texture.
        let offsetA = Int(cellWidth * 0.25), offsetB = Int(cellWidth * 0.75)

        // Colour per cell, with brightness divided out: u is red against green,
        // v is blue against green. Raw buffers keep unoptimised builds fast.
        let count = rowCount * columns
        let chroma = UnsafeMutablePointer<Float>.allocate(capacity: count * 2)
        let state = UnsafeMutablePointer<UInt8>.allocate(capacity: columns)
        let prefix = UnsafeMutablePointer<Int32>.allocate(capacity: columns + 1)
        defer { chroma.deallocate(); state.deallocate(); prefix.deallocate() }
        let us = chroma, vs = chroma + count
        for r in 0..<rowCount {
            let y = min(height - 1, Int(Double(firstRow + r) / Self.rowsPerFrame * Double(height)))
            let row = bytes + y * rowBytes
            let u = us + r * columns, v = vs + r * columns
            for c in 0..<columns {
                let x = Int(Double(c) * cellWidth)
                let p = row + (x + offsetA) * 4, q = row + min(width - 1, x + offsetB) * 4
                let b = Float(Int(p[0]) + Int(q[0])), g = Float(Int(p[1]) + Int(q[1])), red = Float(Int(p[2]) + Int(q[2]))
                // Twice the luminance (two samples); floored so near-black noise stays small.
                let scale = 1 / max(0.2126 * red + 0.7152 * g + 0.0722 * b, 80)
                u[c] = (red - g) * scale
                v[c] = (b - g) * scale
            }
        }

        // The surface colour: the middle value over the seed regions, so paint,
        // a shadow edge or a strip of verge inside them is outvoted.
        var seedU: [Float] = [], seedV: [Float] = []
        seedU.reserveCapacity(2048); seedV.reserveCapacity(2048)
        let seeds = camera == .chase ? Self.seedRegions : [
            CGRect(x: 0.40, y: 0.53, width: 0.08, height: 0.06),
            CGRect(x: 0.52, y: 0.53, width: 0.08, height: 0.06)]
        for region in seeds {
            let r0 = max(0, Int(region.minY * Self.rowsPerFrame) - firstRow)
            let r1 = min(rowCount - 1, Int(region.maxY * Self.rowsPerFrame) - firstRow)
            let c0 = Int(region.minX * Double(columns)), c1 = Int(region.maxX * Double(columns))
            guard r0 <= r1 else { continue }
            for r in r0...r1 {
                for c in c0..<c1 { seedU.append(us[r * columns + c]); seedV.append(vs[r * columns + c]) }
            }
        }
        guard seedU.count >= 200 else { return nil }
        let medianU = seedU.sorted()[seedU.count / 2], medianV = seedV.sorted()[seedV.count / 2]
        let roadU = medianU, roadV = medianV
        let lowU = roadU - Self.greenLimit, highU = roadU + Self.redLimit
        let lowV = roadV - Self.yellowLimit, highV = roadV + Self.blueLimit
        // Most of the seed must be one colour, or there is nothing to follow.
        var agreeing = 0
        for index in seedU.indices where seedU[index] >= lowU && seedU[index] <= highU && seedV[index] >= lowV && seedV[index] <= highV { agreeing += 1 }
        guard agreeing * 10 >= seedU.count * 6 else { return nil }

        let carFirst = Int(Self.carBody.lowerBound * Double(columns)), carLast = Int(Self.carBody.upperBound * Double(columns))
        let roofFirst = Int(Self.carRoof.lowerBound * Double(columns)), roofLast = Int(Self.carRoof.upperBound * Double(columns))
        var rows: [RoadSurfaceRow] = []
        rows.reserveCapacity(rowCount)
        if mask != nil { mask = [UInt8](repeating: 0, count: count) }
        var centre = 0.5
        // The stretch of road found on the row below, and the last edges seen.
        var boundLeft = 0.0, boundRight = 1.0
        var lastLeft: Double?, lastRight: Double?
        for r in stride(from: rowCount - 1, through: 0, by: -1) {
            let ny = Double(firstRow + r) / Self.rowsPerFrame
            let u = us + r * columns, v = vs + r * columns
            // 1 road colour, 0 something else, 2 hidden behind the HUD.
            for c in 0..<columns {
                state[c] = u[c] >= lowU && u[c] <= highU && v[c] >= lowV && v[c] <= highV ? 1 : 0
            }
            for range in RoadLineDetector.excludedRanges(y: ny, camera: .cockpit) {
                let first = max(0, Int(range.lowerBound * Double(columns)))
                let last = min(columns - 1, Int(range.upperBound * Double(columns)))
                if first <= last { for c in first...last { state[c] = 2 } }
            }
            if mask != nil { for c in 0..<columns { mask![r * columns + c] = state[c] } }
            // A run of other colour this wide is the verge; anything narrower
            // (paint, a shadow line, a patch) is still inside the road.
            let verge = max(3, Int(((ny - 0.395) * 0.11 * Double(columns)).rounded()))

            // The car is on the road: on rows it covers, each side is searched
            // outward from the car. Above it, from the middle of the row below.
            var fromLeft: Int, fromRight: Int
            let behindCar = camera == .chase && ny >= Self.carRoofTop
            if behindCar {
                fromLeft = ny >= Self.carBodyTop ? carFirst : roofFirst
                fromRight = ny >= Self.carBodyTop ? carLast : roofLast
            } else {
                var start = min(columns - 1, max(0, Int(centre * Double(columns))))
                if state[start] != 1 {
                    // The centre moved off the surface: take the nearest road inside
                    // the stretch found on the row below, or stop where the road ends.
                    let low = max(0, Int(boundLeft * Double(columns))), high = min(columns - 3, Int(boundRight * Double(columns)))
                    var found: Int?
                    var offset = 1
                    while found == nil, start - offset >= low || start + offset <= high {
                        for candidate in [start - offset, start + offset] where candidate >= low && candidate <= high {
                            if state[candidate] == 1, state[candidate + 1] == 1, state[candidate + 2] == 1 {
                                found = candidate + 1; break
                            }
                        }
                        offset += 1
                    }
                    guard let found else { break }
                    start = found
                }
                fromLeft = start; fromRight = start
            }
            // An edge is a step: mostly road colour on the inside, mostly not on
            // the outside, over a window as wide as a verge. Single odd cells
            // (leaf shadows on the road, pale patches in the grass) do not count.
            prefix[0] = 0
            for c in 0..<columns { prefix[c + 1] = prefix[c] + (state[c] == 0 ? 1 : 0) }
            let window = max(5, verge)
            let enough = Int32((Double(window) * 0.75).rounded(.up)), few = Int32(Double(window) * 0.34)
            // On rows the car covers, an edge this close to the car is hidden by it.
            let clearance = behindCar ? 3 : 0
            var left: Double?, limitLeft = 0.0
            var c = fromLeft - 1
            while true {
                if c < 0 || state[c] == 2 { limitLeft = Double(max(0, c + 1)) / Double(columns); break }
                if state[c] == 0 {
                    let outer = c - window + 1
                    if outer < 0 || prefix[c + 1] - prefix[outer] < enough { c -= 1; continue }
                    let inner = min(fromLeft, c + window)
                    if prefix[inner + 1] - prefix[c + 1] <= few {
                        limitLeft = Double(c + 1) / Double(columns)
                        left = fromLeft - c > clearance ? limitLeft : nil
                        break
                    }
                }
                c -= 1
            }
            var right: Double?, limitRight = 1.0
            c = fromRight + 1
            while true {
                if c >= columns || state[c] == 2 { limitRight = Double(min(columns, c)) / Double(columns); break }
                if state[c] == 0 {
                    let outer = c + window - 1
                    if outer >= columns || prefix[outer + 1] - prefix[c] < enough { c += 1; continue }
                    let inner = max(fromRight, c - window)
                    if prefix[c] - prefix[inner] <= few {
                        limitRight = Double(c) / Double(columns)
                        right = c - fromRight > clearance ? limitRight : nil
                        break
                    }
                }
                c += 1
            }
            // A road only narrows toward the horizon. If it suddenly widens, the
            // side that jumped outward ran into something road-coloured (a
            // cliff, a wall, a side road): that edge is not trusted on this row.
            if let l = left, let r = right, let previousLeft = lastLeft, let previousRight = lastRight,
               r - l > (previousRight - previousLeft) * 1.03 + 0.012 {
                if previousLeft - l >= r - previousRight { left = nil } else { right = nil }
            }
            if let l = left, let previous = lastLeft, previous - l > 0.035 { left = nil }
            if let r = right, let previous = lastRight, r - previous > 0.035 { right = nil }
            guard limitRight - limitLeft >= 0.015 else { break }
            rows.append(RoadSurfaceRow(y: ny, left: left, right: right))
            if let left { lastLeft = left }
            if let right { lastRight = right }
            boundLeft = limitLeft; boundRight = limitRight
            centre = ((left ?? limitLeft) + (right ?? limitRight)) / 2
        }
        return rows
    }

    // MARK: Geometry

    /// Rows needed before an edge is believed.
    static let minimumEdgeRows = 12
    /// How far a row's edge may sit from its fitted curve, in frame widths.
    private static func tolerance(_ y: Double) -> Double { 0.006 + max(0, y - 0.40) * 0.03 }

    /// Pure geometry stage, also used by tests.
    func fit(_ rows: [RoadSurfaceRow]) -> RoadSurfaceFit? {
        let left = edge(rows.compactMap { row in row.left.map { ($0, row.y) } })
        let right = edge(rows.compactMap { row in row.right.map { ($0, row.y) } })
        let bend = RoadBend.reading(rows: rows.compactMap { row in
            guard let l = row.left, let r = row.right else { return nil }
            return (row.y, l, r)
        })
        guard left != nil || right != nil || bend != nil else { return nil }
        // Two edges that cross are not a road.
        if let left, let right {
            let low = max(left.minY, right.minY), high = min(left.maxY, right.maxY)
            if high > low, left.x(low) >= right.x(low) || left.x(high) >= right.x(high) { return nil }
        }
        return RoadSurfaceFit(left: left, right: right, bend: bend)
    }

    /// A smooth curve through one side's edge points, ignoring rows that do
    /// not fit (a parked car, a driveway, a shadow).
    private func edge(_ points: [(x: Double, y: Double)]) -> RoadLineDetector.Curve? {
        var kept = points
        var model: (a: Double, b: Double, c: Double)?
        for _ in 0..<4 {
            guard kept.count >= Self.minimumEdgeRows, let solved = Self.quadratic(kept) else { return nil }
            model = solved
            let next = points.filter {
                let t = $0.y - 0.6
                return abs($0.x - (solved.a + solved.b * t + solved.c * t * t)) <= Self.tolerance($0.y)
            }
            if next.count == kept.count { break }
            kept = next
        }
        // Most rows must agree, without a long gap, and the curve must head
        // toward the horizon like a road edge does.
        guard let model, kept.count >= Self.minimumEdgeRows, kept.count * 10 >= points.count * 7,
              let low = kept.map(\.y).min(), let high = kept.map(\.y).max(), high - low >= 0.06,
              Double(kept.count) >= (high - low) * Self.rowsPerFrame * 0.6,
              abs(model.b) < 4, abs(model.c) < 12 else { return nil }
        return RoadLineDetector.Curve(a: model.a, b: model.b, c: model.c, minY: low, maxY: high, rows: kept.count, color: .white)
    }

    private static func quadratic(_ points: [(x: Double, y: Double)]) -> (a: Double, b: Double, c: Double)? {
        var n = 0.0, s1 = 0.0, s2 = 0.0, s3 = 0.0, s4 = 0.0, x0 = 0.0, x1 = 0.0, x2 = 0.0
        for point in points {
            let t = point.y - 0.6, t2 = t * t
            n += 1; s1 += t; s2 += t2; s3 += t2 * t; s4 += t2 * t2
            x0 += point.x; x1 += point.x * t; x2 += point.x * t2
        }
        return RoadBend.solve([[n, s1, s2], [s1, s2, s3], [s2, s3, s4]], [x0, x1, x2]).map { ($0[0], $0[1], $0[2]) }
    }

    /// Points for drawing from a (possibly smoothed) fit.
    static func edges(left: RoadLineDetector.Curve?, right: RoadLineDetector.Curve?) -> RoadSurfaceEdges? {
        func sampled(_ curve: RoadLineDetector.Curve) -> [RoadPoint] {
            (0..<16).map { i -> RoadPoint in
                let y = curve.minY + Double(i) / 15 * (curve.maxY - curve.minY)
                return RoadPoint(x: curve.x(y), y: y)
            }
        }
        guard left != nil || right != nil else { return nil }
        return RoadSurfaceEdges(left: left.map(sampled) ?? [], right: right.map(sampled) ?? [])
    }
}
