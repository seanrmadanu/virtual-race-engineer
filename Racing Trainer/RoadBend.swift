import Foundation

/// Which way the road ahead curves, read from any two road features that run
/// along it: painted lines, the road's own edges, or one of each.
///
/// Two such features are parallel on the ground, so in the picture they close
/// in on each other toward the horizon. On a straight road the point midway
/// between them moves in step with the gap between them, whatever the car's
/// angle and whether the road climbs or dips (a crest pinches both features
/// together, which changes the gap and the midpoint alike). A bend adds a
/// sideways swing that grows toward the horizon as 1 / (rows below it). This
/// fits `midpoint = A + B·gap + K / t` and reports K: positive when the road
/// ahead swings right. K is the same for a given bend whichever rows the
/// features were seen on, so near and far evidence can be compared.
///
/// One feature alone is not enough: a crest or dip bends a single line in the
/// picture exactly as a turn would. Image geometry only; not a steering angle.
nonisolated enum RoadBend {
    /// Rows both features must share.
    static let minimumSharedRows = 0.07
    /// How fast the gap between them must open toward the car, per unit of
    /// frame height. A lane opens at about 1.2; the two stripes of a double
    /// line, or a painted edge line and the verge beside it, at 0.1 to 0.3.
    /// Such close neighbours say nothing about the road's direction.
    static let minimumGapGrowth = 0.6
    /// Where two real road features may appear to meet (the horizon row).
    static let horizon = 0.30...0.48
    /// A bend shows far up the road long before it shows beside the car: the
    /// same position error costs (rows below the horizon)³ / (rows shared)²
    /// in K. Pairs seen only near the car are above this and are not used.
    static let maximumNoise = 0.25
    /// |K| at or below `straight` is a straight road; at or above `bend` it curves.
    static let straight = 0.002, bend = 0.005

    struct Reading: Equatable, Sendable {
        let curvature: Double
        /// Larger is steadier: 1 / the noise factor above.
        let weight: Double
    }

    /// K for one pair, or nil when the two are not a usable pair of road features.
    static func reading(_ a: RoadLineDetector.Curve, _ b: RoadLineDetector.Curve) -> Reading? {
        let low = max(a.minY, b.minY), high = min(a.maxY, b.maxY)
        guard high - low >= minimumSharedRows else { return nil }
        let (left, right) = a.x(high) <= b.x(high) ? (a, b) : (b, a)
        let count = 12
        var rows: [(y: Double, gap: Double, middle: Double)] = []
        for i in 0..<count {
            let y = low + (high - low) * Double(i) / Double(count - 1)
            let l = left.x(y), r = right.x(y)
            guard r > l else { return nil }
            rows.append((y, r - l, (l + r) / 2))
        }
        // The row where the gap would close is the horizon.
        var n = 0.0, sy = 0.0, syy = 0.0, sg = 0.0, sgy = 0.0
        for row in rows { n += 1; sy += row.y; syy += row.y * row.y; sg += row.gap; sgy += row.gap * row.y }
        let growth = (n * sgy - sy * sg) / (n * syy - sy * sy)
        guard growth.isFinite, growth >= minimumGapGrowth else { return nil }
        let meeting = sy / n - (sg / n) / growth
        guard horizon.contains(meeting) else { return nil }
        let below = (low + high) / 2 - meeting
        let noise = below * below * below / ((high - low) * (high - low))
        guard noise <= maximumNoise else { return nil }
        var m = [[Double]](repeating: [0, 0, 0], count: 3), v = [0.0, 0.0, 0.0]
        for row in rows {
            let basis = [1, row.gap, 1 / max(0.015, row.y - meeting)]
            for i in 0..<3 {
                v[i] += basis[i] * row.middle
                for j in 0..<3 { m[i][j] += basis[i] * basis[j] }
            }
        }
        guard let solved = solve(m, v), abs(solved[2]) < 0.2 else { return nil }
        return Reading(curvature: solved[2], weight: 1 / max(noise, 0.005))
    }

    /// K straight from rows where both sides of the road were found, without
    /// first smoothing each side into a curve. This is what sees a bend far up
    /// the road, where the two edges are close together above the car.
    static func reading(rows: [(y: Double, left: Double, right: Double)]) -> Reading? {
        var kept = rows.filter { $0.right > $0.left }
        var result: Double?, meeting = 0.0
        for _ in 0..<3 {
            guard kept.count >= 8 else { return nil }
            var n = 0.0, sy = 0.0, syy = 0.0, sg = 0.0, sgy = 0.0
            for row in kept {
                let gap = row.right - row.left
                n += 1; sy += row.y; syy += row.y * row.y; sg += gap; sgy += gap * row.y
            }
            let growth = (n * sgy - sy * sg) / (n * syy - sy * sy)
            guard growth.isFinite, growth >= minimumGapGrowth else { return nil }
            meeting = sy / n - (sg / n) / growth
            guard horizon.contains(meeting) else { return nil }
            var m = [[Double]](repeating: [0, 0, 0], count: 3), v = [0.0, 0.0, 0.0]
            for row in kept {
                let basis = [1, row.right - row.left, 1 / max(0.015, row.y - meeting)]
                let middle = (row.left + row.right) / 2
                for i in 0..<3 {
                    v[i] += basis[i] * middle
                    for j in 0..<3 { m[i][j] += basis[i] * basis[j] }
                }
            }
            guard let solved = solve(m, v), abs(solved[2]) < 0.2 else { return nil }
            result = solved[2]
            // Drop rows where the gap or the midpoint is off the fit (a parked
            // car, a side road), then fit again.
            let next = kept.filter { row in
                let slack = 0.006 + max(0, row.y - 0.40) * 0.04
                let gap = row.right - row.left
                let middle = solved[0] + solved[1] * gap + solved[2] / max(0.015, row.y - meeting)
                return abs((row.left + row.right) / 2 - middle) <= slack && abs(gap - growth * (row.y - meeting)) <= 2 * slack
            }
            if next.count == kept.count { break }
            kept = next
            result = nil
        }
        guard let result, kept.count * 10 >= rows.count * 7,
              let low = kept.map(\.y).min(), let high = kept.map(\.y).max(), high - low >= 0.04 else { return nil }
        let below = (low + high) / 2 - meeting
        let noise = below * below * below / ((high - low) * (high - low))
        guard noise <= maximumNoise else { return nil }
        return Reading(curvature: result, weight: 1 / max(noise, 0.005))
    }

    /// K from every usable pair among `features`, plus any readings made
    /// another way: the middle value by weight, so one bad pair cannot move it.
    static func curvature(of features: [RoadLineDetector.Curve], with others: [Reading] = []) -> (value: Double, pairs: Int)? {
        var readings = others
        for i in features.indices {
            for j in features.indices where j > i {
                if let reading = reading(features[i], features[j]) { readings.append(reading) }
            }
        }
        guard !readings.isEmpty else { return nil }
        readings.sort { $0.curvature < $1.curvature }
        let half = readings.reduce(0) { $0 + $1.weight } / 2
        var sum = 0.0
        for reading in readings {
            sum += reading.weight
            if sum >= half { return (reading.curvature, readings.count) }
        }
        return (readings[readings.count - 1].curvature, readings.count)
    }

    static func direction(for curvature: Double?) -> String? {
        guard let curvature, curvature.isFinite else { return nil }
        if abs(curvature) <= straight { return "straight" }
        guard abs(curvature) >= bend else { return nil }
        return curvature < 0 ? "left" : "right"
    }

    /// Cramer's rule for a 3×3 system.
    static func solve(_ m: [[Double]], _ v: [Double]) -> [Double]? {
        func det(_ a: [[Double]]) -> Double {
            a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1]) - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0])
                + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0])
        }
        let d = det(m)
        guard abs(d) > 1e-18 else { return nil }
        let result = (0..<3).map { column -> Double in
            var replaced = m
            for row in 0..<3 { replaced[row][column] = v[row] }
            return det(replaced) / d
        }
        return result.allSatisfy(\.isFinite) ? result : nil
    }
}
