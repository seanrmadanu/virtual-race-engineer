import Foundation

nonisolated struct LiveTurnGuidanceSnapshot: Sendable {
    let cue: TurnGuidanceSample
    let sourceFrameUptime: Double
    let expiresAt: Double
    let sourceSessionID: Int

    func isFresh(at time: Double) -> Bool {
        guard time.isFinite, sourceFrameUptime.isFinite, expiresAt.isFinite,
              sourceFrameUptime >= 0, sourceFrameUptime <= cue.time,
              time >= cue.time, time <= expiresAt, time <= (cue.validUntil ?? expiresAt),
              time - (cue.evidenceCapturedAt ?? sourceFrameUptime) <= CoachSafetyPolicy.maximumRouteAge,
              time - sourceFrameUptime <= CoachSafetyPolicy.maximumRouteAge else { return false }
        return (try? cue.validate()) != nil
    }

    /// A recent failure may explain the empty HUD without reviving a direction
    /// or extending the lifetime of its last supporting frame.
    func waitingMessage(at time: Double) -> String? {
        guard cue.stage == .unavailable, time.isFinite, time >= cue.time,
              time - cue.time <= CoachSafetyPolicy.maximumRouteAge else { return nil }
        guard cue.waitingFor != .routeBehind else { return nil }
        return cue.waitingFor?.message
    }

    func steering(at time: Double) -> SteeringGuidance {
        guard isFresh(at: time) else { return .unavailable }
        switch cue.stage {
        case .turnNow, .following: return cue.direction == "left" ? .left : .right
        case .headsUp, .preview, .straight: return .center
        case .unavailable: return .unavailable
        }
    }

    static let empty = Self(cue: TurnGuidanceSample(time: 0, stage: .unavailable, direction: "unknown",
        reason: "Waiting for gameplay"), sourceFrameUptime: 0, expiresAt: 0, sourceSessionID: -1)
}

/// Reuses the main app's existing perception results. No second OCR or minimap
/// detector is run. One instance belongs to the serial minimap analysis queue.
nonisolated struct LiveTurnGuidancePipeline {
    private var tracker = TurnGuidanceTracker()
    private var rearRoute: (session: Int, first: Double, last: Double, frames: Int)?

    // A wrong turn is distinct from a missing waypoint or one noisy map read.
    private mutating func confirmsRearRoute(_ coach: MinimapCoachSnapshot, session: Int,
                                            speed: MinimapSpeedSample?, now: Double) -> Bool {
        let capture = coach.sourceFrameUptime
        let scores = [coach.confidence.minimap, coach.confidence.playerAnchor, coach.confidence.routeMask]
        guard capture.isFinite, capture >= 0,
              now >= capture, now - capture <= CoachSafetyPolicy.maximumRouteAge,
              scores.allSatisfy({ (0.52...1).contains($0) }) else {
            rearRoute = nil
            return false
        }
        if let speed, speed.sourceSessionID == session, speed.confidence >= 0.30,
           speed.sourceFrameUptime <= speed.completionUptime, speed.completionUptime <= now,
           now - speed.sourceFrameUptime <= CoachSafetyPolicy.maximumSpeedAge, speed.value <= 3 {
            rearRoute = nil
            return false
        }
        // A short or broken centerline may bridge a brief dropout. It cannot
        // start a warning or refresh the last confirmed rear-only frame.
        if coach.reason != "route_behind_player" {
            guard let prior = rearRoute, prior.session == session,
                  prior.frames >= 3, prior.last - prior.first >= 0.5,
                  capture >= prior.last, now - prior.last <= 0.25 else {
                rearRoute = nil
                return false
            }
            return true
        }
        guard var prior = rearRoute, prior.session == session,
              capture >= prior.last, capture - prior.last <= 0.35 else {
            rearRoute = (session, capture, capture, 1)
            return false
        }
        if capture > prior.last {
            prior.frames += 1
            prior.last = capture
            rearRoute = prior
        }
        return prior.frames >= 3 && capture - prior.first >= 0.5
    }

    static func rule(turnNowFromMinimap: Bool) -> TurnInRule { .configured(turnNowFromMinimap) }
    var rule: TurnInRule {
        get { tracker.rule }
        set {
            if newValue != tracker.rule { reset(); tracker.rule = newValue }
        }
    }
    mutating func reset() { tracker.reset(); rearRoute = nil }

    mutating func process(coach: MinimapCoachSnapshot, minimapVisible: Bool, minimapConfidence: Float,
                          speed: MinimapSpeedSample?, speedUnit: String?, session: Int,
                          completedAt time: Double, road: RoadLineObservation? = nil) -> LiveTurnGuidanceSnapshot {
        let capture = coach.sourceFrameUptime
        let selected = RouteTurnSelector.select(coach.orderedPath)
        func observation(_ name: String, value: CoachModuleValue, confidence: Float,
                         fresh: Bool, units: String? = nil) -> CoachModuleObservation {
            CoachModuleObservation(value: value, state: fresh ? .fresh : .uncertain, confidence: confidence,
                capturedAt: capture, completedAt: time, sourceSessionID: session, implementation: name,
                version: "live-turn-guidance-v6", failureReason: fresh ? nil : coach.reason, units: units)
        }
        // The legacy engine's temporal score describes a different, farther
        // turn. Confirm current/Next once, in the shared tracker, while retaining
        // every pixel-evidence and age gate used by the engine.
        let routeScores = [coach.confidence.minimap, coach.confidence.playerAnchor,
                           coach.confidence.routeMask, coach.confidence.forwardPath,
                           coach.confidence.geometry, coach.confidence.freshness]
        let routeFresh = [.ready, .routeUncertain].contains(coach.state)
            && time >= capture && time - capture <= CoachSafetyPolicy.maximumRouteAge
            && routeScores.allSatisfy { $0.isFinite && $0 >= 0.52 }
        var observations: [String: CoachModuleObservation] = [
            "validity": observation("live-input", value: CoachModuleValue(flag: routeFresh), confidence: routeFresh ? 1 : 0,
                                     fresh: routeFresh),
            "minimap": observation("live-minimap", value: CoachModuleValue(flag: minimapVisible),
                                    confidence: minimapConfidence, fresh: minimapVisible),
            "geometry": observation("live-route", value: CoachModuleValue(direction: selected.direction,
                severity: selected.severity, turnDistance: selected.distance,
                path: coach.orderedPath.map { [$0.x, $0.y] }, target: selected.target,
                playerAnchor: coach.playerAnchor.map { [$0.x, $0.y] }),
                confidence: min(coach.confidence.geometry, coach.confidence.forwardPath), fresh: routeFresh,
                units: "normalized_map")
        ]
        if let speed {
            observations["speed"] = CoachModuleObservation(value: CoachModuleValue(number: Double(speed.value)),
                state: .fresh, confidence: speed.confidence, capturedAt: speed.sourceFrameUptime,
                completedAt: speed.completionUptime, sourceSessionID: speed.sourceSessionID,
                implementation: "live-speed-ocr", version: "1", failureReason: nil, units: speedUnit)
        }
        if let road {
            observations["road"] = CoachModuleObservation(value: CoachModuleValue(direction: road.roadDirection,
                flag: road.hasCorridor, road: road), state: road.hasBendEvidence ? .fresh : .uncertain,
                confidence: Float(road.evidenceConfidence), capturedAt: road.capturedAt,
                completedAt: road.availableAt ?? time, sourceSessionID: session,
                implementation: "live-road", version: "1", failureReason: nil, units: "normalized_frame")
        }
        var cue = tracker.update(row: CoachHistoryRow(time: time, observations: observations, ages: [:]), session: session)
        let uncertainPath = cue.waitingFor == .route && coach.state == .routeUncertain
            && coach.orderedPath.isEmpty && coach.confidence.routeMask >= 0.52
        if (cue.waitingFor == .routeBehind || uncertainPath), minimapVisible,
           (0.52...1).contains(minimapConfidence) {
            if confirmsRearRoute(coach, session: session, speed: speed, now: time), let rearRoute {
                cue.waitingFor = .routeBehind
                cue.evidenceCapturedAt = rearRoute.last
                cue.validUntil = rearRoute.last + (uncertainPath ? 0.25 : CoachSafetyPolicy.maximumRouteAge)
            } else {
                cue.waitingFor = .route
            }
        } else {
            rearRoute = nil
            if cue.waitingFor == .routeBehind { cue.waitingFor = .route }
        }
        let evidence = cue.evidenceCapturedAt ?? capture
        return LiveTurnGuidanceSnapshot(cue: cue, sourceFrameUptime: evidence,
            expiresAt: min(evidence + CoachSafetyPolicy.maximumRouteAge, cue.validUntil ?? .infinity), sourceSessionID: session)
    }
}

nonisolated extension MinimapCoachSnapshot {
    /// Keep perception diagnostics while replacing the legacy timing/steering
    /// actions with Category 1 navigation. No uncalibrated pedal command escapes.
    func applying(_ guidance: LiveTurnGuidanceSnapshot, at time: Double) -> Self {
        let steering = guidance.steering(at: time)
        var timing: TurnTiming
        switch guidance.cue.stage {
        case .turnNow: timing = .now
        case .headsUp: timing = .soon
        case .preview: timing = .later
        case .straight, .following: timing = .none
        case .unavailable: timing = .unknown
        }
        if steering == .unavailable { timing = .unknown }
        let selected = RouteTurnSelector.select(orderedPath)
        return Self(state: state, confidence: confidence,
            direction: RouteTurnDirection(rawValue: selected.direction) ?? .unknown,
            severity: TurnSeverity(rawValue: selected.severity) ?? .unknown,
            timing: timing, action: steering == .unavailable ? .unavailable : .hold, steering: steering,
            orderedPath: orderedPath, turnStartPoint: turnStartPoint, turnStartNormalizedDistance: turnStartNormalizedDistance,
            pathPointCount: pathPointCount, branchPointCount: branchPointCount, speedUsed: speedUsed,
            speedAgeMilliseconds: speedAgeMilliseconds, sourceFrameUptime: sourceFrameUptime,
            processingLatencyMilliseconds: processingLatencyMilliseconds, trackingApplied: trackingApplied,
            reason: guidance.cue.stage == .unavailable ? "\(guidance.cue.reason) · \(reason)" : guidance.cue.reason,
            guidanceExpiresAt: min(guidanceExpiresAt ?? .infinity, guidance.expiresAt),
            playerAnchor: playerAnchor)
    }
}

/// Deduplicate a continuous side, allowing one escalation from bend to turn.
/// A brief dropout stops audio without rearming the same event.
nonisolated struct SpokenTurnGate {
    private var session: Int?
    private var side: String?
    private var priority = 0
    private var lastActive = -Double.infinity
    private var warnedAt = -Double.infinity
    private var lastPreview: (side: String, time: Double)?

    mutating func update(_ snapshot: LiveTurnGuidanceSnapshot, at now: Double,
                         includeBends: Bool, includeRouteWarnings: Bool = false) -> (active: Bool, phrase: String?) {
        if session != snapshot.sourceSessionID || now < lastActive || now - lastActive > 0.65 {
            let sameSession = session == snapshot.sourceSessionID && now >= lastActive
            let preview = lastPreview, warning = warnedAt
            self = Self()
            if sameSession { lastPreview = preview; warnedAt = warning }
            session = snapshot.sourceSessionID
        }
        let cue = snapshot.cue
        if includeRouteWarnings, snapshot.isFresh(at: now), cue.waitingFor == .routeBehind {
            let announce = now - warnedAt >= 8
            if announce { warnedAt = now }
            side = nil
            priority = 0
            lastActive = now
            return (true, announce ? "Please follow the route" : nil)
        }
        if snapshot.isFresh(at: now), cue.stage == .headsUp, cue.advanceDirection == cue.direction,
           let seconds = cue.advanceSeconds, (2...3).contains(seconds),
           includeBends || ["medium", "sharp", "uTurn"].contains(cue.advanceSeverity ?? "") {
            if let prior = lastPreview, prior.side == cue.direction, now - prior.time < 5 {
                return (now - prior.time < 1.5, nil)
            }
            lastPreview = (cue.direction, now)
            lastActive = now
            return (true, "\(cue.advanceName) in about \(seconds) seconds")
        }
        if snapshot.isFresh(at: now), cue.stage == .headsUp, let prior = lastPreview,
           cue.advanceDirection == prior.side, now - prior.time < 1.5 { return (true,nil) }
        guard snapshot.isFresh(at: now), [.turnNow, .following].contains(cue.stage),
              ["left","right"].contains(cue.direction) else { return (false,nil) }
        if side != cue.direction { side = cue.direction; priority = 0 }
        lastActive = now
        let level = cue.stage == .turnNow || cue.currentManeuver == "turn" ? 2 : 1
        guard level == 2 || includeBends else { return (false,nil) }
        guard level > priority else { return (level == priority,nil) }
        priority = level
        return (true, cue.title)
    }
}
