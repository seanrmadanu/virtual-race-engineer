import SwiftUI

struct VehiclePractice: Codable {
    var range = ""
    var specs = ""
    var assists = ""
    var acceleration = [Double]()
    var deceleration = [Double]()

    static func key(_ car: String, _ tune: String) -> String {
        let parts = [car, tune].map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return parts[0].isEmpty ? "" : "practice.\(parts[0].utf8.count).\(parts[0]).\(parts[1])"
    }

    static func load(_ key: String) -> Self? {
        guard !key.isEmpty, let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(_ key: String) {
        guard !key.isEmpty, let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    mutating func record(_ rate: Double) {
        guard abs(rate) >= 0.7, abs(rate) <= 14 else { return }
        if rate > 0 { acceleration = Array((acceleration + [rate]).suffix(160)) }
        else { deceleration = Array((deceleration + [-rate]).suffix(160)) }
    }

    func capacity(_ samples: [Double]) -> Double? {
        guard samples.count >= 12 else { return nil }
        return samples.sorted()[samples.count * 4 / 5]
    }
}

/// All time values come from the capture clock. No repeated display sample
/// counts as another observation. The line stays within the observed corridor.
@MainActor struct PracticeState {
    var centerOnly = false
    var hint: String?
    var status = ""
    var line = [RoadPoint]()
    var session = -1
    private var key = ""
    private var baseline: (time: Double, speed: Double)?
    private var previous: (time: Double, offset: Double)?
    private var direction = ""
    private var peak = 0.0
    private var started = 0.0
    private var lastTurn = -Double.infinity
    private var rate: Double?
    private var profile = VehiclePractice()
    private var latency = 0.0
    private var previousMap = -Double.infinity
    private var driftSince: Double?
    private var driftSign = 0

    init() {}

    mutating func update(_ analyzer: FrameAnalyzer, car: String, tune: String,
                         observe: Bool, goal: String, now: Double) {
        let id = VehiclePractice.key(car, tune)
        let generation = analyzer.activeSession
        if session != generation || key != id {
            self = Self()
            session = generation
            key = id
            profile = VehiclePractice.load(id) ?? VehiclePractice()
        }
        centerOnly = false
        hint = nil
        line.removeAll(keepingCapacity: true)
        status = ""
        guard goal != "Off" || observe else { return }
        let map = analyzer.coachSnapshot
        if map.sourceFrameUptime > previousMap, map.processingLatencyMilliseconds.isFinite {
            previousMap = map.sourceFrameUptime
            latency += (map.processingLatencyMilliseconds - latency) * (latency == 0 ? 1 : 0.15)
        }
        if observe && !id.isEmpty {
            status = "Observed +\(profile.acceleration.count) / −\(profile.deceleration.count) · Map \(Int(latency.rounded())) ms"
        }
        let turn = analyzer.turnGuidance
        let cue = turn.cue
        guard turn.sourceSessionID == generation, cue.waitingFor != .routeBehind,
              let speed = analyzer.coachSpeed, speed.sourceSessionID == generation,
              (0...CoachSafetyPolicy.maximumSpeedAge).contains(now - speed.sourceFrameUptime),
              let unit = analyzer.detectedSpeedUnit?.lowercased(), ["km/h", "mph"].contains(unit)
        else { baseline = nil; rate = nil; previous = nil; driftSince = nil; return }
        let mps = Double(speed.value) * (unit == "mph" ? 0.44704 : 1 / 3.6)
        let t = speed.sourceFrameUptime
        if mps < 3 { baseline = nil; previous = nil; rate = nil; driftSince = nil; return }
        if let start = baseline, t - start.time >= 0.6 {
            let dt = t - start.time
            let change = (mps - start.speed) / dt
            rate = dt <= 1.1 && abs(change) <= 14 ? change : nil
            if let rate, observe, !id.isEmpty, abs(rate) >= 0.7 {
                var saved = VehiclePractice.load(id) ?? VehiclePractice()
                saved.record(rate)
                saved.save(id)
                profile = saved
            }
            baseline = nil
        }
        if baseline == nil { baseline = (t, mps) }
        guard goal != "Off" else { return }
        let road = analyzer.roadLines
        guard road.isFresh(at: now) else { previous = nil; driftSince = nil; return }
        guard road.hasCorridor, analyzer.modelSupportsLine != false,
              let nearL = road.left.last, let nearR = road.right.last,
              nearR.x - nearL.x >= 0.12 else {
            previous = nil
            driftSince = nil
            if goal != "Pace", !road.hasCorridor, let center = road.surface?.visibleCenter {
                centerOnly = true
                hint = "Road center only · Lane markings unclear"
                line = center
            }
            return
        }
        let offset = (1 - nearL.x - nearR.x) / (nearR.x - nearL.x)
        let fresh = turn.isFresh(at: now) && cue.stage != .unavailable
        let active = fresh && (cue.stage == .following || cue.stage == .turnNow)
        let approach = fresh && (cue.stage == .headsUp || cue.stage == .preview)
        let sign = cue.direction == "left" ? -1.0 : cue.direction == "right" ? 1.0 : 0
        let strength = abs(road.curvature ?? 0)
        if active {
            if direction != cue.direction || now - lastTurn > 0.7 {
                direction = cue.direction
                peak = 0
                started = now
            }
            peak = max(peak, strength)
            lastTurn = now
        }
        let exiting = (fresh && cue.stage == .straight && now - lastTurn < 1.3)
            || (active && peak > 0.005 && strength < peak * 0.55 && road.curvature != nil)
        let linked = active && cue.upcomingDirection == (sign < 0 ? "right" : "left")
        let apex = active && !exiting && now - started > 0.45 && strength >= 0.005
        let forecast = road.curvature.flatMap { PracticeForecast.shared?.forecast(mps: mps, curvature: $0) }

        if goal != "Pace" {
            let agreement = road.bend == nil || road.bend == "straight" || road.bend == cue.direction
            if fresh && !agreement && active { return }
            let count = road.left.count
            for (i, pair) in zip(road.left, road.right).enumerated() {
                let (l, r) = pair
                let ahead = 1 - Double(i) / Double(count - 1)
                let target: Double
                if !fresh || exiting { target = 0 }
                else if approach { target = -0.15 * sign * ahead }
                else if apex { target = sign * (0.17 - 0.28 * ahead) }
                else if active { target = sign * (0.19 * sin(.pi * ahead) - (linked ? 0.14 * ahead : 0)) }
                else { target = 0 }
                line.append(RoadPoint(x: l.x + (r.x-l.x) * (0.5 + target), y: l.y))
            }
            if !fresh {
                centerOnly = true
                hint = "Lane center only · GPS unavailable"
                previous = nil
                driftSince = nil
                return
            }
            if let prior = previous, road.capturedAt > prior.time {
                let dt = road.capturedAt - prior.time
                let velocity = (offset - prior.offset) / dt
                let side = velocity > 0 ? 1 : -1
                if dt < 0.35, abs(velocity) > 0.5, abs(velocity) < 3, velocity * offset > 0 {
                    if driftSince == nil || side != driftSign { driftSince = road.capturedAt }
                    driftSign = side
                } else { driftSince = nil }
            }
            previous = (road.capturedAt, offset)
            if abs(offset) > 0.57 {
                if let since = driftSince, road.capturedAt - since >= 0.22, active, road.bend == direction {
                    hint = offset * sign < 0 ? "Running wide · Ease off" : "Sliding inward? Smooth your steering"
                } else { hint = offset > 0 ? "Right edge · Recenter" : "Left edge · Recenter" }
                return
            }
            if linked { hint = "Set up for the next \(cue.upcomingDirection ?? "bend")" }
            else if exiting { hint = "Exit · Unwind steering" }
            else if apex { hint = "Apex · Hold a smooth arc" }
            else if active { hint = "Entry · Turn smoothly" }
            else if approach { hint = "Set up for the \(cue.direction)" }
        }
        guard fresh, goal != "Line", !linked, abs(offset) < 0.52 else { return }
        let braking = profile.capacity(profile.deceleration) ?? 4
        let build = profile.capacity(profile.acceleration) ?? 3
        if approach, let eta = cue.secondsToTurn, eta > 0, mps > 12 {
            let lead = min(4.5, max(1.2, mps * 0.28 / braking + 0.45))
            if eta <= lead && (rate ?? 0) > -1 {
                hint = eta < lead * 0.65 || (forecast?.slowing ?? 0) > 0.55 ? "Brake gently before entry" : "Ease off before entry"
            }
        } else if exiting, cue.stage == .straight, cue.upcomingDirection != "left", cue.upcomingDirection != "right",
                  road.bend == "straight", let rate, rate < build * 0.5,
                  (forecast?.slowing ?? 0) < 0.45, abs(forecast?.bend ?? 0) < 0.002 {
            hint = (forecast?.speeding ?? 0) > 0.55 ? "Exit · Build speed if clear" : "Exit · Roll on gently"
        }
    }
}

private extension RoadSurfaceEdges {
    /// Use only the overlap of two independently observed edges. No extrapolation.
    var visibleCenter: [RoadPoint]? {
        guard left.count >= 6, right.count >= 6,
              let l0 = left.first, let l1 = left.last, let r0 = right.first, let r1 = right.last else { return nil }
        let low = max(l0.y, r0.y), high = min(l1.y, r1.y)
        guard high - low >= 0.07 else { return nil }
        func value(_ points: [RoadPoint], _ y: Double) -> Double? {
            for (a,b) in zip(points, points.dropFirst()) where a.y <= y && y <= b.y && b.y > a.y {
                return a.x + (b.x - a.x) * (y - a.y) / (b.y - a.y)
            }
            return nil
        }
        var centers = [RoadPoint]()
        var widths = [Double]()
        for i in 0..<12 {
            let y = i == 11 ? high : low + (high - low) * Double(i) / 11
            guard let l = value(left, y), let r = value(right, y),
                  l >= 0, r <= 1, r - l >= 0.06 else { return nil }
            let x = (l + r) / 2
            if let previous = centers.last, abs(previous.x - x) > 0.06 { return nil }
            centers.append(RoadPoint(x: x, y: y))
            widths.append(r - l)
        }
        guard widths[11] > max(0.2, widths[0] * 1.12),
              abs(centers[11].x - 0.5) < widths[11] * 0.5 else { return nil }
        return centers
    }
}
