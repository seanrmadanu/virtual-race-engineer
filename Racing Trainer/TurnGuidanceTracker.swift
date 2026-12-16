import Foundation

/// Causal navigation with separate near-route direction and upcoming bend.
/// Map coordinates are not meters. An ETA alone never authorizes Turn Now.
nonisolated struct TurnGuidanceTracker {
    static let version = "turn-guidance-v6-visible-route"
    private var session: Int?
    private var lastTime: Double?
    private var lastCapture: Double?
    private var lastValidCapture: Double?
    private var bearings: [(time: Double, value: Double)] = []
    private var currentFilter = DirectionConfirmation(retainsAccepted: true)
    private var nextFilter = DirectionConfirmation()
    private var upcomingFilter = UpcomingBendConfirmation()
    private var roadFilter = DirectionConfirmation()
    private var approachDirection: String?
    private var track: [(time: Double, distance: Double)] = []
    private var approachedFromOutside = false
    private var firedAt: Double?
    private var announced = false
    private var lookahead = TurnLookahead()
    private var delivered: [String: Double] = [:]
    private var maneuverDirection: String?
    private var maneuver = "bend"
    private var completedTurn = false
    private var turnExitSince: Double?
    private var stableCue: TurnGuidanceSample?
    private var wheel = RoadSteeringEstimate()
    private var urgent = UrgentTurnGate()
    private var lastBend: (side: String, time: Double)?

    /// Why Turn Now did or did not fire on the last update. Measurement only:
    /// nothing in guidance reads it.
    private(set) var turnNowGate = TurnNowGate()
    /// How the minimap and the road view combine into Turn Now.
    var rule = TurnInRule()

    mutating func reset() { let rule = rule; self = Self(); self.rule = rule }

    mutating func update(row: CoachHistoryRow, session: Int) -> TurnGuidanceSample {
        let time = row.time
        if self.session != session || lastTime.map({ time <= $0 }) == true { reset() }
        else if let lastTime, time - lastTime > 0.75 {
            let gate = urgent
            reset()
            urgent = gate
        }
        self.session = session; lastTime = time
        turnNowGate = TurnNowGate()
        func usable(_ key: String, age: Double, confidence: Float) -> Bool {
            row.observations[key]?.isUsable(at: time, sessionID: session, maximumAge: age, minimumConfidence: confidence) == true
        }
        guard time.isFinite, time >= 0,
              usable("validity", age: 0.65, confidence: 0), row.observations["validity"]?.value?.flag == true,
              usable("minimap", age: 0.65, confidence: 0.52), row.observations["minimap"]?.value?.flag == true,
              usable("geometry", age: 0.65, confidence: 0.52),
              let geometry = row.observations["geometry"], let points = geometry.value?.path,
              points.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isFinite) }) else {
            if time - (lastValidCapture ?? -.infinity) > 0.35 { clearApproach() }
            if let retained = retainDuringReconfirmation(row, session: session) { return retained }
            // Keep a short history for immediate reacquisition, but never publish
            // an expired, missing, malformed, or different-source observation.
            if time - (lastValidCapture ?? -.infinity) > 0.35 {
                currentFilter.reset(); bearings = []
                maneuverDirection = nil; maneuver = "bend"; completedTurn = false; turnExitSince = nil
            }
            let waitingFor: TurnGuidanceWaitReason
            if row.observations["minimap"]?.value?.flag != true { waitingFor = .minimap }
            else if !["validity", "minimap", "geometry"].allSatisfy({ key in
                guard let item = row.observations[key] else { return false }
                return item.sourceSessionID == session && item.capturedAt.isFinite && item.completedAt.isFinite
                    && item.capturedAt <= item.completedAt && item.completedAt <= time
                    && time - item.capturedAt <= 0.65 && item.state != .stale
            }) { waitingFor = .freshFrame }
            else if row.observations["geometry"]?.failureReason == "route_behind_player" {
                waitingFor = .routeBehind
            } else { waitingFor = .route }
            return sample(time, .unavailable, "unknown", "Fresh route evidence is missing", waitingFor: waitingFor)
        }
        let capture = geometry.capturedAt
        let path = points.map { MinimapPoint(x: $0[0], y: $0[1]) }
        let anchor = geometry.value?.playerAnchor.flatMap { values -> MinimapPoint? in
            guard values.count == 2, values.allSatisfy(\.isFinite) else { return nil }
            return MinimapPoint(x: values[0], y: values[1])
        }
        let near = RouteTurnSelector.nearRoute(path, anchor: anchor)
        let selection = RouteTurnSelector.select(path, preferUpcoming: false)
        let speedUsable = usable("speed", age: 0.75, confidence: 0.30)
            && ["km/h", "mph"].contains(row.observations["speed"]?.units ?? "")
            && (row.observations["speed"]?.value?.number).map({ $0.isFinite && $0 >= 0 && $0 <= 500 }) == true
            && abs((row.observations["speed"]?.capturedAt ?? -10) - capture) <= 0.75
        let moving = speedUsable && (row.observations["speed"]?.value?.number ?? 0) > 3
        if speedUsable && !moving {
            clearApproach(); currentFilter.reset(); bearings = []; stableCue = nil
            return sample(time, .unavailable, "unknown", "Vehicle is stopped", waitingFor: .movement)
        }
        let isNewFrame = lastCapture != capture
        lastValidCapture = capture
        if isNewFrame {
            lastCapture = capture
            if let near {
                // Keep a static junction beyond the marker as Next. Only trust the
                // visible tangent after tracking this same bend approaching us.
                let closing = rule.measuresFromVisibleRoute && approachedFromOutside
                    && approachDirection == selection.direction && track.count >= 3
                    && (track.first?.distance ?? 0) - (track.last?.distance ?? 0) > 0.04
                    && abs(near.bearing) < 6 && (near.tangent < 0 ? "left" : "right") == selection.direction
                // The player icon can hide a gentle arc. Require agreement of
                // two visible chords, motion, and a smooth change of heading.
                // A straight approach to a sharp junction must remain straight.
                let recentOpposite = lastBend.map {
                    time - $0.time <= 1 && $0.side != (near.tangent < 0 ? "left" : "right")
                } ?? false
                let gentle = rule.measuresFromVisibleRoute && moving && !recentOpposite
                    ? Self.gentleHeading(path, near: near) : nil
                bearings.append((capture, closing ? near.tangent : gentle ?? near.currentHeading))
                bearings.removeAll { $0.time < capture - 0.25 }
            } else { bearings.removeAll { $0.time < capture - 0.25 } }
        }
        let sortedBearings = bearings.map(\.value).sorted()
        let bearing = sortedBearings.isEmpty ? nil : sortedBearings[sortedBearings.count / 2]
        var rawCurrent = "unknown"
        if let bearing, near != nil {
            if abs(bearing) <= 9 { rawCurrent = "straight" }
            else if abs(bearing) >= 14 { rawCurrent = bearing < 0 ? "left" : "right" }
            else if currentFilter.accepted == "straight" { rawCurrent = "straight" }
            else if currentFilter.accepted == (bearing < 0 ? "left" : "right") { rawCurrent = currentFilter.accepted }
        }
        let current = currentFilter.update(rawCurrent, at: capture)
        let next = nextFilter.update(selection.direction, at: capture)
        let matchedNext = next == selection.direction && ["left", "right"].contains(next)
        // Next includes gentle bends, not just the larger changes used by the
        // turn-in tracker. Otherwise a small left bend is skipped for a later right.
        // Use the committed maneuver, not a transient unknown classification,
        // to decide which bend has already become the current one.
        let committedCurrent = currentFilter.accepted
        let future = RouteTurnSelector.select(path, preferUpcoming: ["left", "right"].contains(committedCurrent), minimumChange: 16)
        // Do not repeat the same continuing bend as a supposed next action.
        let futureOutsideCurrent = !["left", "right"].contains(committedCurrent)
            || ((future.distance ?? 0) >= 0.08 && future.direction != committedCurrent)
        let futureDirection = upcomingFilter.update(futureOutsideCurrent ? future : nil,
                                                    current: committedCurrent, at: capture)
        // Explicit unknown prevents legacy display fallback from substituting
        // the timing tracker's farther bend while Next is still confirming.
        let upcoming: String? = ["left", "right"].contains(futureDirection) ? futureDirection : "unknown"
        let distance = selection.distance.map { $0 + (near?.startGap ?? .infinity) }

        var roadDirection = "unknown"
        var roadReading: RoadLineObservation?
        if usable("road", age: 0.65, confidence: 0.65), let observation = row.observations["road"],
           abs(observation.capturedAt - capture) <= 0.25,
           let road = observation.value?.road, road.isFresh(at: time) {
            roadDirection = roadFilter.update(road.currentBendDirection, at: observation.capturedAt)
            roadReading = road
        } else { roadFilter.reset() }

        if matchedNext, let distance, distance.isFinite, isNewFrame {
            if approachDirection != next || track.last.map({ abs(distance - $0.distance) > 0.075 }) == true {
                clearApproach(); approachDirection = next
            }
            // A newly distant bend is a new approach, even if its direction is the same.
            if let previous = track.last, distance > 0.18, previous.distance < 0.08 {
                clearApproach(); approachDirection = next
            }
            track.append((capture, distance))
            approachedFromOutside = approachedFromOutside || distance >= 0.12
            track.removeAll { $0.time < capture - 1.5 }
        } else if isNewFrame, let last = track.last, capture - last.time > 0.35 {
            clearApproach()
        }
        var rates: [Double] = []
        for i in track.indices {
            for j in track.indices where j > i && track[j].time - track[i].time >= 0.3 {
                rates.append((track[i].distance - track[j].distance) / (track[j].time - track[i].time))
            }
        }
        rates.sort()
        let rate = rates.isEmpty ? 0 : rates[rates.count / 2]
        let approaching = rate >= 0.015 && rate <= 0.6
        // Account for time already spent processing this frame. Bound extrapolation
        // to a fraction of the marker gap and require corroborating road evidence.
        let elapsed = min(0.15, max(0, time - capture))
        let eta = approaching && matchedNext ? distance.map { max(0, $0 / rate - elapsed) } : nil

        let advanceCue = lookahead.read(side: next, severity: selection.severity,
            eta: matchedNext && moving ? eta : nil, capture: capture, now: time)
        let roadContradictsCurrent = roadDirection != "unknown" && roadDirection != current
        // How far the tracked bend's onset is from the car. The player marker
        // hides the first 0.05 to 0.09 of the route, so measured from the
        // marker's centre this can never reach zero.
        let gap = near?.startGap ?? .infinity
        let onset = distance.map { rule.measuresFromVisibleRoute ? $0 - gap : $0 } ?? .infinity
        let advance = approaching && roadDirection == current && matchedNext ? min(0.012, rate * elapsed) : 0
        let routeConnected = rule.measuresFromVisibleRoute ? gap.isFinite : gap <= rule.reach
        let roadAllows = rule.roadMustAgree ? roadDirection == current : !roadContradictsCurrent
        turnNowGate = TurnNowGate(current: current, roadDirection: roadDirection,
            routeAtCar: moving && ["left", "right"].contains(current) && currentFilter.supportedAt == capture
                && matchedNext && next == current && approachedFromOutside && approaching
                && routeConnected && onset - advance <= rule.reach
                && track.first.map({ capture - $0.time >= 0.7 }) == true,
            moving: moving, currentSupported: currentFilter.supportedAt == capture,
            next: matchedNext ? next : "unknown", startGap: near?.startGap, distance: distance,
            approachedFromOutside: approachedFromOutside, approaching: approaching,
            trackedFor: track.first.map { capture - $0.time } ?? 0)
        // Only a confirmed current maneuver owns the wheel. A change in banner
        // wording does not change its angle, and Next cannot pull it into a turn.
        if ["left", "right"].contains(current), !roadContradictsCurrent {
            wheel.update(direction: current, path: path, anchor: anchor, road: roadReading, at: capture)
        } else if current == "straight" || roadContradictsCurrent {
            wheel = RoadSteeringEstimate()
        }
        if current == "straight" { maneuverDirection = nil; maneuver = "bend"; completedTurn = false; turnExitSince = nil }
        if ["left", "right"].contains(current), !roadContradictsCurrent {
            if maneuverDirection != current {
                maneuver = "bend"; maneuverDirection = current; completedTurn = false; turnExitSince = nil
            }
            if !completedTurn, rawCurrent == current {
                if abs(bearing ?? 0) >= 45 { maneuver = "turn"; turnExitSince = nil }
                else if maneuver == "turn", abs(bearing ?? 0) < 30 {
                    if turnExitSince == nil { turnExitSince = capture }
                    if capture - turnExitSince! >= 0.20 - 1e-9 {
                        maneuver = "bend"; completedTurn = true
                    }
                } else { turnExitSince = nil }
            }
            // Even in visible-route mode a contradictory road bend vetoes the cue.
            if moving, currentFilter.supportedAt == capture, matchedNext, next == current, approachedFromOutside, approaching,
               routeConnected, onset - advance <= rule.reach,
               let first = track.first, capture - first.time >= 0.7,
               roadAllows, firedAt == nil,
               time - (delivered["turn_now|\(current)"] ?? -.infinity) >= 4 {
                firedAt = time
                maneuver = "turn"; completedTurn = false; turnExitSince = nil
                return sample(time, .turnNow, current, roadDirection == current
                    ? "Near route and visible road agree at the tracked bend"
                    : "Near route reaches the tracked bend; the road view does not disagree",
                    cue: true, current: current, upcoming: upcoming)
            }
            if moving, !completedTurn, currentFilter.supportedAt == capture,
               let firedAt, time - firedAt <= 0.8, roadAllows,
               matchedNext, onset - advance <= rule.reach + 0.015 {
                return sample(time, .turnNow, current, "Confirmed turn-in remains at the vehicle", current: current, upcoming: upcoming)
            }
            return sample(time, .following, current, "Stable nearby route tangent indicates the current bend",
                          current: current, maneuver: maneuver, upcoming: upcoming)
        }
        // A past Turn Now is never evidence that a bend is still in progress.
        let resolvedCurrent = roadDirection == "straight" ? "straight" : roadContradictsCurrent ? "unknown" : current
        if matchedNext, let distance, distance <= 0.30 || (eta.map { $0 <= 6 } == true) {
            let cue = !announced; announced = true
            var call = sample(time, .headsUp, next, "Upcoming bend is separate from the current path", eta: eta,
                          cue: cue, current: resolvedCurrent, upcoming: upcoming)
            if upcoming == next || upcoming == "unknown" {
                call.advanceSeconds = advanceCue.seconds
                call.advanceSeverity = advanceCue.severity
            }
            return call
        }
        if resolvedCurrent == "straight" {
            return sample(time, .straight, "straight", "Stable near-route direction is straight", current: "straight", upcoming: upcoming)
        }
        if matchedNext {
            return sample(time, .preview, next, "Bend is visible but current turn-in is not established", current: "unknown", upcoming: upcoming)
        }
        return sample(time, .unavailable, "unknown", "Confirming the nearby route across frames", waitingFor: .confirmation)
    }

    private mutating func clearApproach() {
        lookahead = TurnLookahead()
        approachDirection = nil; track = []; approachedFromOutside = false; firedAt = nil; announced = false
    }

    static func gentleHeading(_ path: [MinimapPoint], near: RouteTurnSelector.NearRoute) -> Double? {
        guard let first = path.first, abs(near.bearing) < 10, abs(near.tangent) <= 28 else { return nil }
        func chord(_ distance: Double) -> Double? {
            var remaining = distance
            for (a,b) in zip(path, path.dropFirst()) {
                let length = hypot(b.x-a.x, b.y-a.y)
                if length >= remaining {
                    let k = remaining / length
                    let dx = a.x + k*(b.x-a.x) - first.x
                    let dy = first.y - a.y - k*(b.y-a.y)
                    return atan2(dx, dy) * 180 / .pi
                }
                remaining -= length
            }
            return nil
        }
        guard let middle = chord(0.089), let outer = chord(0.124) else { return nil }
        guard (14...30).contains(abs(middle)), middle * outer > 0,
              (12...36).contains(abs(outer)), abs(outer - middle) <= 9,
              abs(middle - near.tangent) <= 9, near.tangent * middle > 0 else { return nil }
        return middle
    }

    private func retainDuringReconfirmation(_ row: CoachHistoryRow, session: Int) -> TurnGuidanceSample? {
        // Only a confidence dip with a still-visible route gets a brief grace.
        // True loss, stale/future inputs, a stop, and a source change clear it.
        guard let prior = stableCue, prior.stage != .turnNow,
              row.time >= prior.time, row.time - prior.time <= 0.25,
              let expiry = prior.validUntil, row.time <= expiry,
              row.observations["minimap"]?.value?.flag == true,
              let geometry = row.observations["geometry"]?.value,
              let points = geometry.path, points.count >= 8,
              points.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isFinite) }),
              let anchor = geometry.playerAnchor, anchor.count == 2,
              anchor.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return nil }
        for key in ["validity", "minimap", "geometry"] {
            guard let item = row.observations[key], [.fresh, .uncertain].contains(item.state),
                  item.sourceSessionID == session, item.capturedAt.isFinite, item.completedAt.isFinite,
                  item.confidence.isFinite, (0...1).contains(item.confidence),
                  item.capturedAt >= 0, item.completedAt >= item.capturedAt, item.completedAt <= row.time,
                  row.time - item.capturedAt <= 0.65 else { return nil }
        }
        if let speed = row.observations["speed"],
           speed.isUsable(at: row.time, sessionID: session, maximumAge: 0.75, minimumConfidence: 0.30),
           let value = speed.value?.number, value <= 3 { return nil }
        if let road = row.observations["road"],
           road.isUsable(at: row.time, sessionID: session, maximumAge: 0.65, minimumConfidence: 0.65),
           let direction = road.value?.road?.currentBendDirection,
           direction != "unknown", direction != prior.currentDirection { return nil }
        return TurnGuidanceSample(time: row.time, stage: prior.stage, direction: prior.direction,
            reason: "Retaining still-fresh direction during brief route reconfirmation",
            currentDirection: prior.currentDirection, currentManeuver: prior.currentManeuver,
            upcomingDirection: prior.upcomingDirection, evidenceCapturedAt: prior.evidenceCapturedAt,
            validUntil: min(expiry, prior.time + 0.25), steeringDegrees: prior.steeringDegrees)
    }

    private mutating func sample(_ time: Double, _ stage: TurnGuidanceStage, _ direction: String,
                                 _ reason: String, eta: Double? = nil, cue: Bool = false,
                                 current: String = "unknown", maneuver: String? = nil, upcoming: String? = nil,
                                 waitingFor: TurnGuidanceWaitReason? = nil) -> TurnGuidanceSample {
        // A confirmed turn stays authoritative for one second. Never hold
        // its old direction when an opposite urgent command is suppressed.
        if (stage == .turnNow || (stage == .following && maneuver == "turn")),
           !urgent.allow(direction, at: time) {
            stableCue = nil
            return TurnGuidanceSample(time: time, stage: .unavailable, direction: "unknown",
                reason: "Confirming a change in turn direction", waitingFor: .confirmation)
        }
        if stage == .turnNow || stage == .following { lastBend = (direction, time) }
        let key = "\(stage.rawValue)|\(direction)"
        let freshCue = cue && time - (delivered[key] ?? -.infinity) >= (stage == .headsUp ? 6 : 4)
        if freshCue { delivered[key] = time }
        let evidence = current != "unknown" ? currentFilter.supportedAt ?? lastValidCapture : lastValidCapture
        let result = TurnGuidanceSample(time: time, stage: stage, direction: direction, reason: reason,
                                  secondsToTurn: eta?.isFinite == true ? eta : nil, isCueStart: freshCue,
                                  currentDirection: current, currentManeuver: maneuver, upcomingDirection: upcoming,
                                  evidenceCapturedAt: evidence, validUntil: stage == .unavailable ? time : evidence.map { $0 + 0.65 },
                                  waitingFor: waitingFor,
                                  steeringDegrees: [.following, .turnNow].contains(stage) ? wheel.degrees : nil)
        if current != "unknown", stage != .unavailable, currentFilter.supportedAt == lastCapture {
            stableCue = result
        } else if stage == .unavailable { stableCue = nil }
        return result
    }
}

nonisolated struct UrgentTurnGate {
    private var last: (direction: String, time: Double)?

    mutating func allow(_ direction: String, at time: Double) -> Bool {
        guard ["left", "right"].contains(direction), time.isFinite, time >= 0 else { return false }
        if let last, time < last.time || (last.direction != direction && time - last.time <= 1) {
            return false
        }
        last = (direction, time)
        return true
    }
}

/// How the minimap and the road view combine into Turn Now.
nonisolated struct TurnInRule: Equatable, Sendable {
    static let preferenceKey = "guidance.turnNowFromMinimap"
    static var enabled: Bool { UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true }
    static func configured(_ enabled: Bool) -> Self {
        Self(measuresFromVisibleRoute: enabled, roadMustAgree: !enabled)
    }
    /// How close the tracked bend must be, in map units.
    var reach = 0.035
    /// Measure that from where the route comes out from under the player
    /// marker (true) or from the marker's centre (false, the original rule,
    /// which the marker's own size makes impossible to meet).
    var measuresFromVisibleRoute = false
    /// The road view must show the same bend (true), or merely not show a
    /// different one (false).
    var roadMustAgree = true
}

/// The two halves of the Turn Now rule, for measurement tools.
nonisolated struct TurnNowGate: Equatable, Sendable {
    var current = "unknown"
    /// Confirmed near-road bend from the road view ("unknown" when it cannot tell).
    var roadDirection = "unknown"
    /// Every minimap-side condition holds: the tracked bend has reached the car.
    var routeAtCar = false
    // The separate minimap-side conditions behind `routeAtCar`.
    var moving = false
    var currentSupported = false
    var next = "unknown"
    var startGap: Double? = nil
    var distance: Double? = nil
    var approachedFromOutside = false
    var approaching = false
    var trackedFor = 0.0
    var roadAgrees: Bool { roadDirection == current }
}

/// Counts distinct capture times, not redraws. The timing and road filters require
/// strict agreement. Current direction tolerates a short candidate transition,
/// bounded by the last frame that actually supported the accepted direction.
private nonisolated struct DirectionConfirmation {
    let retainsAccepted: Bool

    init(retainsAccepted: Bool = false) {
        self.retainsAccepted = retainsAccepted
    }
    private var candidate = "unknown"
    private var since = 0.0
    private var lastCapture: Double?
    private var count = 0
    private(set) var accepted = "unknown"
    private(set) var supportedAt: Double?

    mutating func reset() { self = Self(retainsAccepted: retainsAccepted) }
    mutating func update(_ direction: String, at capture: Double) -> String {
        if lastCapture.map({ capture - $0 > 0.35 || capture < $0 }) == true { reset() }
        guard ["left", "right", "straight"].contains(direction) else {
            candidate = "unknown"; count = 0
            if retainsAccepted, capture - (supportedAt ?? -.infinity) <= 0.30 { return accepted }
            reset(); return "unknown"
        }
        if direction != candidate { candidate = direction; since = capture; count = 0 }
        if lastCapture != capture { count += 1; lastCapture = capture }
        if count >= 3 && capture - since >= 0.20 - 1e-9 { accepted = candidate }
        if direction == accepted { supportedAt = capture; return accepted }
        return retainsAccepted && capture - (supportedAt ?? -.infinity) <= 0.30 ? accepted : "unknown"
    }
}

/// Match the upcoming bend by side and onset distance across frames. Brief
/// selection noise cannot replace it; entering that bend consumes it once.
private nonisolated struct UpcomingBendConfirmation {
    private var accepted: RouteTurnSelector.Selection?
    private var candidate: RouteTurnSelector.Selection?
    private var since = 0.0
    private var count = 0
    private var lastCapture: Double?
    private var supportedAt = -Double.infinity

    mutating func update(_ selection: RouteTurnSelector.Selection?, current: String, at time: Double) -> String {
        if lastCapture.map({ time < $0 || time - $0 > 0.65 }) == true { self = Self() }
        let distinct = lastCapture != time
        lastCapture = time
        if accepted?.direction == current { accepted = nil; candidate = nil; count = 0 }
        if let selection, ["left", "right"].contains(selection.direction) {
            let sameCandidate = candidate?.direction == selection.direction
                && abs((candidate?.distance ?? 0) - (selection.distance ?? 0)) <= 0.12
            if !sameCandidate { candidate = selection; since = time; count = 0 }
            if distinct { count += 1 }
            candidate = selection
            let sameAccepted = accepted?.direction == selection.direction
                && abs((accepted?.distance ?? 0) - (selection.distance ?? 0)) <= 0.12
            if sameAccepted || (count >= 3 && time - since >= 0.30 - 1e-9) {
                accepted = selection; supportedAt = time
            }
        } else { candidate = nil; count = 0 }
        return time - supportedAt <= 0.35 ? accepted?.direction ?? "unknown" : "unknown"
    }
}


/// Smooth the size of a confirmed bend using near-field geometry only. Map
/// distances are fractions of the crop. These display gains are illustrative.
nonisolated struct RoadSteeringEstimate {
    private(set) var degrees: Double?
    private var lastTime: Double?
    private var lastMeasurement: Double?
    private var side: String?

    mutating func update(direction: String, path: [MinimapPoint], anchor: MinimapPoint?,
                         road: RoadLineObservation?, at time: Double) {
        guard time.isFinite, direction == "left" || direction == "right" else { self = Self(); return }
        if direction != side || lastTime.map({ time < $0 || time - $0 > 0.6 }) == true {
            self = Self()
        }
        guard lastTime != time else { return }
        let dt = time - (lastTime ?? time)
        lastTime = time
        side = direction
        let sign = direction == "left" ? -1.0 : 1.0
        // Compare two chords on the visible route. Interpolate by distance so
        // resampling or jitter in one skeleton pixel cannot move the target far.
        var magnitude: Double?
        if let near = RouteTurnSelector.nearRoute(path, anchor: anchor),
           let first = path.first {
            var remaining = 0.105
            var heading = near.tangent
            for (a, b) in zip(path, path.dropFirst()) {
                let length = hypot(b.x - a.x, b.y - a.y)
                guard length > 0 else { continue }
                if length >= remaining {
                    let u = remaining / length
                    let dx = a.x + u * (b.x - a.x) - first.x
                    let dy = first.y - a.y - u * (b.y - a.y)
                    heading = atan2(dx, dy) * 180 / .pi
                    break
                }
                remaining -= length
            }
            // A distant opposite bend may unwind this recommendation, never reverse it.
            let demand = sign * (0.4 * near.tangent + 0.6 * heading)
            magnitude = max(0, min(85, demand) - 3) * 0.65
        }
        if let road, road.capturedAt <= time, time - road.capturedAt <= 0.20,
           road.evidenceConfidence >= 0.65, let k = road.curvature, k.isFinite,
           road.currentBendDirection == direction, sign * k >= RoadBend.bend {
            // Blend paired road edges only when they support the same direction.
            let fromRoad = min(55, (abs(k) - RoadBend.straight) * 3500)
            magnitude = magnitude.map { 0.75 * $0 + 0.25 * fromRoad } ?? fromRoad
        }
        if let magnitude {
            lastMeasurement = time
            let target = sign * magnitude
            let gain = 1 - exp(-dt / 0.12)
            degrees = degrees.map { $0 + (target - $0) * gain } ?? target
        } else if time - (lastMeasurement ?? -.infinity) > 0.35 {
            degrees = 0
        }
    }
}
