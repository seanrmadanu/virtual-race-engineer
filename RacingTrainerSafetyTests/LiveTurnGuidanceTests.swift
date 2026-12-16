import XCTest

final class LiveTurnGuidanceTests: XCTestCase {
    func testFailureExplanationDoesNotReviveSteeringOrRenewEvidence() {
        var pipeline = LiveTurnGuidancePipeline()
        let result = pipeline.process(coach: coach(10, steps: 12, anchorConfidence: 0.2),
            minimapVisible: true, minimapConfidence: 0.9, speed: speed(10), speedUnit: "km/h",
            session: 1, completedAt: 10.02)
        XCTAssertEqual(result.waitingMessage(at: 10.1), "Waiting for a clear route ahead")
        XCTAssertEqual(result.steering(at: 10.1), .unavailable)
        XCTAssertNil(result.waitingMessage(at: 9))
        XCTAssertNil(result.waitingMessage(at: 11))
        XCTAssertLessThanOrEqual(result.expiresAt, 10.02)
    }
    private func coach(_ time: Double, steps: Int, left: Bool = false,
                       legacyUncertain: Bool = false, anchorConfidence: Float = 0.9, rear: Bool = false, short: Bool = false) -> MinimapCoachSnapshot {
        let path = (0..<26).map { i in MinimapPoint(x: 0.5 + (left ? -1 : 1) * Double(max(0, i - steps)) * 0.018,
                                                  y: 0.85 - Double(min(i, steps)) * 0.018) }
        let scores = MinimapConfidenceBreakdown(minimap: 0.9, playerAnchor: anchorConfidence, routeMask: 0.9,
            forwardPath: rear ? 0 : 0.9, geometry: rear ? 0 : 0.9, temporalStability: legacyUncertain ? 0.2 : 0.9, freshness: 1, motionTracking: 0.9)
        return MinimapCoachSnapshot(state: legacyUncertain || rear ? .routeUncertain : .ready, confidence: scores, direction: left ? .left : .right,
            severity: .medium, timing: .later, action: .brake, steering: left ? .hardLeft : .hardRight,
            orderedPath: rear ? [] : path, turnStartPoint: nil, turnStartNormalizedDistance: nil, pathPointCount: path.count,
            branchPointCount: 0, speedUsed: 100, speedAgeMilliseconds: 0, sourceFrameUptime: time,
            processingLatencyMilliseconds: 20, trackingApplied: false, reason: short ? "short path" : rear ? "route_behind_player" : "fixture", playerAnchor: MinimapPoint(x: 0.5, y: 0.85))
    }
    private func speed(_ time: Double, session: Int = 1, value: Int = 100) -> MinimapSpeedSample {
        MinimapSpeedSample(value: value, confidence: 0.9, sourceFrameUptime: time,
                          completionUptime: time + 0.01, sourceSessionID: session)
    }
    func testFollowRouteBannerRequiresPersistentEvidenceAndClearsOnRejoin() {
        var pipeline = LiveTurnGuidancePipeline()
        func frame(_ t: Double, rear: Bool = true) -> LiveTurnGuidanceSnapshot {
            pipeline.process(coach: coach(t, steps: 12, rear: rear), minimapVisible: true,
                minimapConfidence: 0.9, speed: speed(t), speedUnit: "km/h", session: 1, completedAt: t + 0.02)
        }
        for t in [10.0, 10.25] { XCTAssertNotEqual(frame(t).cue.waitingFor, .routeBehind) }
        let banner = frame(10.5)
        XCTAssertEqual(banner.cue.title, "Please follow the route")
        XCTAssertTrue(banner.isFresh(at: 10.6))
        XCTAssertFalse(banner.isFresh(at: 11.2))
        XCTAssertNil(banner.waitingMessage(at: 10.6))
        XCTAssertEqual(banner.steering(at: 10.6), .unavailable)
        var voice = SpokenTurnGate()
        XCTAssertFalse(voice.update(banner, at: 10.6, includeBends: true).active)
        XCTAssertEqual(voice.update(banner, at: 10.6, includeBends: true, includeRouteWarnings: true).phrase,
                       "Please follow the route")
        XCTAssertNil(voice.update(banner, at: 10.7, includeBends: true, includeRouteWarnings: true).phrase)
        XCTAssertFalse(voice.update(banner, at: 11.2, includeBends: true, includeRouteWarnings: true).active)
        XCTAssertNotEqual(frame(10.6, rear: false).cue.waitingFor, .routeBehind)
        XCTAssertNotEqual(frame(10.7).cue.waitingFor, .routeBehind)
    }

    func testShortPathCanOnlyBridgeConfirmedRearEvidence() {
        var pipeline = LiveTurnGuidancePipeline()
        func frame(_ t: Double, short: Bool) -> LiveTurnGuidanceSnapshot {
            pipeline.process(coach: coach(t, steps: 12, rear: true, short: short), minimapVisible: true,
                minimapConfidence: 0.9, speed: nil, speedUnit: nil, session: 1, completedAt: t + 0.02)
        }
        XCTAssertNotEqual(frame(9.9, short: true).cue.waitingFor, .routeBehind)
        for t in [10.0, 10.25, 10.5] { _ = frame(t, short: false) }
        let held = frame(10.6, short: true)
        XCTAssertEqual(held.cue.waitingFor, .routeBehind)
        XCTAssertEqual(held.sourceFrameUptime, 10.5)
        XCTAssertFalse(held.isFresh(at: 10.76))
        XCTAssertNotEqual(frame(10.8, short: true).cue.waitingFor, .routeBehind)
    }

    func testRearRouteDoesNotCarryAcrossSessionStopOrMissingMinimap() {
        for scenario in ["session", "stop", "missing", "confidence", "reset", "duplicate"] {
            var pipeline = LiveTurnGuidancePipeline()
            for index in 0...2 {
                let t = 10 + Double(index) * 0.25
                let session = scenario == "session" && index == 2 ? 2 : 1
                if scenario == "reset" && index == 2 { pipeline.reset() }
                let sample = pipeline.process(coach: coach(scenario == "duplicate" ? 10 : t, steps: 12, rear: true),
                    minimapVisible: scenario != "missing" || index != 1,
                    minimapConfidence: scenario == "confidence" ? 0.2 : 0.9,
                    speed: speed(t, session: session, value: scenario == "stop" ? 0 : 90),
                    speedUnit: "km/h", session: session, completedAt: t + 0.02)
                XCTAssertNotEqual(sample.cue.waitingFor, .routeBehind, scenario)
            }
        }
    }

    func testBothDirectionsRotateOnlyAtTurnInAndSuppressLegacyPedalCommands() {
        for left in [true, false] {
            var pipeline = LiveTurnGuidancePipeline()
            var outputs: [LiveTurnGuidanceSnapshot] = []
            for i in 0...16 {
                let time = 10 + Double(i) / 10, input = coach(time, steps: max(2, 14 - i), left: left)
                let edges = (0..<16).map { index -> RoadPoint in
                    let y = 0.45 + Double(index) * 0.02
                    return RoadPoint(x: 0.5 + (left ? -1 : 1) * pow(0.75 - y, 2) - 0.15, y: y)
                }
                let road = RoadLineObservation(capturedAt: time, left: edges,
                    right: edges.map { RoadPoint(x: $0.x + 0.3, y: $0.y) }, confidence: 0.9, reason: "fixture")
                let result = pipeline.process(coach: input, minimapVisible: true, minimapConfidence: 0.9,
                    speed: speed(time), speedUnit: "km/h", session: 1, completedAt: time + 0.02, road: road)
                outputs.append(result)
                if [.preview, .headsUp].contains(result.cue.stage) { XCTAssertEqual(result.steering(at: time + 0.02), .center) }
                XCTAssertNotEqual(input.applying(result, at: time + 0.02).action, .brake)
                XCTAssertNotEqual(input.applying(result, at: time + 0.02).action, .accelerateIfClear)
            }
            guard let now = outputs.first(where: { $0.cue.stage == .turnNow }) else { return XCTFail("No turn-in cue") }
            XCTAssertEqual(now.steering(at: now.cue.time), left ? .left : .right)
            XCTAssertEqual(now.steering(at: now.expiresAt + 0.01), .unavailable)
            XCTAssertEqual(now.steering(at: now.cue.time - 0.01), .unavailable)
        }
    }
    func testSpeedAndRouteGatesPreventTurnIn() {
        for failure in ["missing_speed", "stale_speed", "source", "unit", "stopped", "route"] {
            var pipeline = LiveTurnGuidancePipeline()
            for i in 0...12 {
                let time = 10 + Double(i) / 10
                let value = failure == "missing_speed" ? nil : speed(failure == "stale_speed" ? time - 1 : time,
                    session: failure == "source" ? 2 : 1, value: failure == "stopped" ? 0 : 100)
                let result = pipeline.process(coach: coach(failure == "route" ? time - 1 : time, steps: 14 - i),
                    minimapVisible: true, minimapConfidence: 0.9, speed: value,
                    speedUnit: failure == "unit" ? nil : "km/h", session: 1, completedAt: time + 0.02)
                XCTAssertNotEqual(result.cue.stage, .turnNow, failure)
            }
        }
    }
    func testSourceResetClearsPreviousTurnApproach() {
        var pipeline = LiveTurnGuidancePipeline()
        for i in 0..<8 {
            let time = 10 + Double(i) / 10
            _ = pipeline.process(coach: coach(time, steps: 14 - i), minimapVisible: true, minimapConfidence: 0.9,
                speed: speed(time), speedUnit: "mph", session: 1, completedAt: time + 0.02)
        }
        pipeline.reset()
        let result = pipeline.process(coach: coach(10.8, steps: 2), minimapVisible: true, minimapConfidence: 0.9,
            speed: speed(10.8, session: 2), speedUnit: "mph", session: 2, completedAt: 10.82)
        XCTAssertNotEqual(result.cue.stage, .turnNow)
    }

    func testLegacyFarTurnUncertaintyDoesNotDiscardUsableCurrentRoad() {
        for anchorConfidence: Float in [0.9, 0.4] {
            var pipeline = LiveTurnGuidancePipeline()
            var result: LiveTurnGuidanceSnapshot?
            for i in 0..<8 {
                let time = 10 + Double(i) / 10
                result = pipeline.process(coach: coach(time, steps: 12, legacyUncertain: true, anchorConfidence: anchorConfidence),
                    minimapVisible: true, minimapConfidence: 0.9, speed: speed(time), speedUnit: "km/h",
                    session: 1, completedAt: time + 0.02)
            }
            if anchorConfidence > 0.52 {
                XCTAssertEqual(result?.cue.title, "Go straight")
                XCTAssertEqual(result?.cue.upcomingTitle, "Next: Right")
            } else { XCTAssertEqual(result?.cue.stage, .unavailable) }
        }
    }

    func testBriefRetentionExpiresFromOriginalEvidenceAndDoesNotRenewItself() {
        var pipeline = LiveTurnGuidancePipeline()
        for i in 0..<8 {
            let time = 10 + Double(i) / 10
            _ = pipeline.process(coach: coach(time, steps: 12), minimapVisible: true, minimapConfidence: 0.9,
                speed: speed(time), speedUnit: "km/h", session: 1, completedAt: time + 0.02)
        }
        let retained = pipeline.process(coach: coach(10.8, steps: 12, legacyUncertain: true, anchorConfidence: 0.4),
            minimapVisible: true, minimapConfidence: 0.9, speed: speed(10.8), speedUnit: "km/h", session: 1, completedAt: 10.82)
        XCTAssertEqual(retained.cue.title, "Go straight")
        XCTAssertEqual(retained.sourceFrameUptime, 10.7, accuracy: 1e-9)
        XCTAssertLessThanOrEqual(retained.expiresAt, 10.97 + 1e-9)
        XCTAssertEqual(retained.steering(at: 10.98), .unavailable)
        let expired = pipeline.process(coach: coach(11, steps: 12, legacyUncertain: true, anchorConfidence: 0.4),
            minimapVisible: true, minimapConfidence: 0.9, speed: speed(11), speedUnit: "km/h", session: 1, completedAt: 11.02)
        XCTAssertEqual(expired.cue.stage, .unavailable)
    }
}

final class SpokenTurnTests: XCTestCase {
    private func sample(_ stage: TurnGuidanceStage, side: String = "right",
                        session: Int = 1, time: Double = 10) -> LiveTurnGuidanceSnapshot {
        LiveTurnGuidanceSnapshot(cue: TurnGuidanceSample(time: time, stage: stage,
            direction: side, reason: "fixture"), sourceFrameUptime: time,
            expiresAt: time + 0.6, sourceSessionID: session)
    }

    func testOnePhrasePerTurnWithOneEscalation() {
        var gate = SpokenTurnGate()
        let bend = sample(.following)
        XCTAssertEqual(gate.update(bend, at: 10, includeBends: true).phrase, bend.cue.title)
        XCTAssertNil(gate.update(bend, at: 10.1, includeBends: true).phrase)
        XCTAssertEqual(gate.update(sample(.turnNow), at: 10.2, includeBends: true).phrase, "Turn right")
        XCTAssertNil(gate.update(bend, at: 10.3, includeBends: true).phrase)
        XCTAssertNil(gate.update(sample(.turnNow), at: 10.4, includeBends: true).phrase)
        XCTAssertEqual(gate.update(sample(.turnNow, side: "left"), at: 10.5, includeBends: true).phrase, "Turn left")
    }

    func testStalePreviewAndVerbositySuppressSpeechAndSessionRearms() {
        var gate = SpokenTurnGate()
        for stage in [TurnGuidanceStage.unavailable, .preview, .headsUp, .straight, .following] {
            XCTAssertFalse(gate.update(sample(stage), at: 10, includeBends: false).active)
        }
        XCTAssertNotNil(gate.update(sample(.turnNow), at: 10.1, includeBends: false).phrase)
        XCTAssertNotNil(gate.update(sample(.turnNow, session: 2), at: 10.2, includeBends: false).phrase)
        XCTAssertFalse(gate.update(sample(.turnNow, session: 2), at: 10.61, includeBends: false).active)
    }
}

final class TurnIntegrityTests: XCTestCase {
    func testMalformedCueCannotReachVoiceOrSteering() {
        for (side, angle) in [("unknown", 12.0), ("left", 12), ("right", -3), ("right", .infinity), ("left", .nan)] {
            let cue = TurnGuidanceSample(time: 1, stage: .turnNow, direction: side, reason: "test", steeringDegrees: angle)
            XCTAssertThrowsError(try cue.validate())
            let snapshot = LiveTurnGuidanceSnapshot(cue: cue, sourceFrameUptime: 1, expiresAt: 1.6, sourceSessionID: 2)
            var gate = SpokenTurnGate()
            XCTAssertEqual(snapshot.steering(at: 1.1), .unavailable)
            XCTAssertFalse(gate.update(snapshot, at: 1.1, includeBends: true).active)
        }
    }

    func testOuterExpiryCannotExtendEvidenceOrInnerDeadline() {
        for deadline in [1.05, 5.0] {
            let cue = TurnGuidanceSample(time: 1, stage: .turnNow, direction: "right", reason: "test",
                evidenceCapturedAt: 0.5, validUntil: deadline)
            let snapshot = LiveTurnGuidanceSnapshot(cue: cue, sourceFrameUptime: 1, expiresAt: 5, sourceSessionID: 2)
            XCTAssertTrue(snapshot.isFresh(at: 1))
            XCTAssertFalse(snapshot.isFresh(at: deadline == 5 ? 1.2 : 1.06))
        }
    }
}

final class UrgentTurnTests: XCTestCase {
    func testOppositeUrgencyCooldownUsesLastPublishedCommand() {
        var gate = UrgentTurnGate()
        XCTAssertTrue(gate.allow("left", at: 2))
        XCTAssertTrue(gate.allow("left", at: 2.5))
        XCTAssertFalse(gate.allow("right", at: 3.5))
        XCTAssertTrue(gate.allow("right", at: 3.51))
        XCTAssertFalse(gate.allow("left", at: 3.49))
        XCTAssertFalse(gate.allow("unknown", at: 6))
        XCTAssertFalse(gate.allow("left", at: .nan))
    }
}
