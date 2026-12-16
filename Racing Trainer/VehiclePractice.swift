import SwiftUI

struct VehiclePractice: Codable {
    var range = ""
    var specs = ""
    var assists = ""
    var acceleration = [Double]()
    var deceleration = [Double]()
    // Optional for profiles saved before turn histories existed.
    var wideTurns: [String: [Bool]]?

    mutating func finish(_ side: String, wide: Bool) {
        var history = wideTurns ?? [:]
        history[side] = Array(((history[side] ?? []) + [wide]).suffix(10))
        wideTurns = history
    }

    func earlierEntry(_ side: String) -> Bool {
        let recent = wideTurns?[side] ?? []
        return recent.count >= 4 && recent.filter { $0 }.count * 2 >= recent.count
    }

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
    private var collecting = false
    private var driftSince: Double?
    private var driftSign = 0
    private var observedWide = false
    private var observationStart: Double?
    private var previousTurnFrame: Double?
    private var edgeStart: Double?
    private var wasLinked = false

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
        if collecting != observe { baseline = nil; rate = nil; collecting = observe }
        if observe && !id.isEmpty {
            func estimate(_ values: [Double]) -> String {
                guard let value = profile.capacity(values) else { return "\(values.count)/12" }
                return String(format: "%.1f m/s²", value)
            }
            status = "Acceleration \(estimate(profile.acceleration)) · Deceleration \(estimate(profile.deceleration))"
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
        if active, let bend = road.bend, bend != "straight", bend != cue.direction {
            observationStart = nil
            previous = nil
            driftSince = nil
            return
        }
        if active {
            if direction != cue.direction || now - lastTurn > 0.7 {
                direction = cue.direction
                peak = 0
                started = now
                observationStart = nil
            }
            peak = max(peak, strength)
            lastTurn = now
        }
        let exiting = (fresh && cue.stage == .straight && now - lastTurn < 1.3)
            || (active && now - started > 0.45 && peak > 0.005 && strength < peak * 0.55 && road.curvature != nil)
        let linked = active && cue.upcomingDirection == (sign < 0 ? "right" : "left")
        let chicane = linked && RouteTurnSelector.visibleBends(map.orderedPath, minimumChange: 16)?.first(where: {
            $0.distance >= 0.08 && $0.distance <= 0.22 && $0.change * sign < 0
        }) != nil
        // Learn once per completed, well-observed, isolated corner. A single
        // lane jump, a chicane or loss of the route cannot count as an error.
        if !observe || id.isEmpty || !fresh || now - lastTurn > 0.4 || (!active && cue.stage != .straight) {
            observationStart = nil
        } else if active {
            let frame = road.capturedAt
            if observationStart == nil
                || frame - (previousTurnFrame ?? frame) > 0.3 {
                observationStart = frame
                observedWide = false
                edgeStart = nil
                wasLinked = false
            }
            previousTurnFrame = frame
            wasLinked = wasLinked || linked
            if road.bend == direction && offset * sign < -0.62 && abs(offset) < 1 {
                if edgeStart == nil { edgeStart = frame }
                if frame - (edgeStart ?? frame) >= 0.35 { observedWide = true }
            } else { edgeStart = nil }
        } else if cue.stage == .straight, let first = observationStart {
            if !wasLinked, let last = previousTurnFrame, last - first > 0.8, now - last <= 0.4 {
                var saved = VehiclePractice.load(id) ?? VehiclePractice()
                saved.finish(direction, wide: observedWide)
                saved.save(id)
                profile = saved
            }
            observationStart = nil
        }
        let apex = active && !exiting && now - started > 0.45 && strength >= 0.005
        let forecast = road.curvature.flatMap { PracticeForecast.shared?.forecast(mps: mps, curvature: $0) }

        if goal != "Pace" {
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
            if chicane { hint = "Chicane · Prepare to switch sides" }
            else if linked { hint = "Set up for the next \(cue.upcomingDirection ?? "bend")" }
            else if exiting { hint = "Exit · Unwind steering" }
            else if apex { hint = "Apex · Hold a smooth arc" }
            else if active { hint = "Entry · Turn smoothly" }
            else if approach { hint = "Set up for the \(cue.direction)" }
        }
        guard fresh, goal != "Line", !linked, abs(offset) < 0.52 else { return }
        let braking = profile.capacity(profile.deceleration) ?? 4
        let build = profile.capacity(profile.acceleration) ?? 3
        if approach, let etaAtCue = cue.secondsToTurn, mps > 12, let rate,
           map.direction.rawValue.lowercased() == cue.direction,
           abs(map.sourceFrameUptime - turn.sourceFrameUptime) < 0.3 {
            let reduction: Double
            switch map.severity {
            case .gentle: reduction = 0.10
            case .medium: reduction = 0.22
            case .sharp: reduction = 0.36
            case .uTurn: reduction = 0.48
            default: return
            }
            let eta = etaAtCue - max(0, now - cue.time)
            let personalLead = profile.earlierEntry(cue.direction) ? 0.35 : 0.0
            let lead = min(4.5, max(1.2, mps * reduction / braking + 0.45) + personalLead)
            if eta > 0 && eta <= lead && rate > -1 {
                if eta < lead * 0.65 || (forecast?.slowing ?? 0) > 0.55 {
                    hint = "Brake gently before entry"
                } else {
                    hint = personalLead > 0 ? "Ease off earlier · Leave room at exit" : "Ease off before entry"
                }
            }
        } else if exiting, cue.stage == .straight, map.severity == .straight, cue.upcomingDirection != "left", cue.upcomingDirection != "right",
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

/// Rolling display measurements from the HUD clock. Excludes pauses, stopped
/// vehicles, confirmed wrong-way travel and sessions without confirmed speed.
struct GuidanceHealth {
    private var session = -1
    private var lastTick: Double?
    private var lastMap: Double?
    private var gaps = 0
    private var gapTime = 0.0
    private var longest = 0.0
    private var measured = 0.0
    private var guided = 0.0
    private var samples = [Double]()
    private var nextReport = 0.0
    private(set) var summary = "Waiting for movement"

    mutating func sample(_ analyzer: FrameAnalyzer, at now: Double, paused: Bool) {
        let generation = analyzer.activeSession
        if session != generation { self = Self(); session = generation }
        let turn = analyzer.turnGuidance
        let dt = now - (lastTick ?? now)
        lastTick = now
        guard !paused, (0...0.5).contains(dt), turn.sourceSessionID == session,
              let speed = analyzer.coachSpeed, speed.sourceSessionID == session, speed.value > 3,
              (0...CoachSafetyPolicy.maximumSpeedAge).contains(now - speed.sourceFrameUptime),
              turn.cue.waitingFor != .routeBehind else {
            gapTime = 0
            return
        }
        let map = analyzer.coachSnapshot
        if map.sourceFrameUptime != lastMap, map.sourceFrameUptime > 0,
           (0...5000).contains(map.processingLatencyMilliseconds) {
            lastMap = map.sourceFrameUptime
            samples.append(map.processingLatencyMilliseconds)
            if samples.count > 300 { samples.removeFirst() }
        }
        measured += dt
        if turn.isFresh(at: now) && turn.cue.stage != .unavailable {
            guided += dt
            gapTime = 0
        } else {
            let before = gapTime
            gapTime += dt
            if before < 0.5 && gapTime >= 0.5 { gaps += 1 }
            longest = max(longest, gapTime)
        }
        guard measured > 0, now >= nextReport else { return }
        nextReport = now + 1
        let sorted = samples.sorted()
        let latency = sorted.isEmpty ? "—" : String(Int(sorted[(sorted.count - 1) * 95 / 100].rounded()))
        summary = String(format: "Guidance %.0f%% · %d gaps · longest %.1fs", 100 * guided / measured, gaps, longest)
            + "\nMap p95 \(latency) ms · \(Int(measured))s moving"
    }
}
