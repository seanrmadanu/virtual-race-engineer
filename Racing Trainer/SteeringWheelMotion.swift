import Foundation

/// Shared geometry for the SwiftUI wheel and video renderer.
nonisolated enum WheelArtworkLayout {
    static let centerX = 0.5
    static let hubY = 0.925
    static let diameter = 0.56
    static let rimFraction = 1158.0 / 1254.0
    static let hubFraction = 678.0 / 1254.0
    static let rimTopFraction = 95.0 / 1254.0
}

/// Legacy snapshots without road estimates keep their original illustrative poses.
nonisolated enum SteeringWheelTarget {
    static let bend = 45.0
    static let turn = 120.0

    /// Negative = left; nil = unavailable. Upcoming turns never steer early.
    static func degrees(turn guidance: LiveTurnGuidanceSnapshot, at time: Double) -> Double? {
        guard guidance.isFresh(at: time) else { return nil }
        switch guidance.cue.stage {
        case .unavailable: return nil
        case .straight, .preview, .headsUp: return 0
        case .following, .turnNow:
            guard ["left", "right"].contains(guidance.cue.direction) else { return nil }
            if let estimate = guidance.cue.steeringDegrees {
                guard estimate.isFinite, estimate == 0 || (estimate < 0) == (guidance.cue.direction == "left") else { return nil }
                return estimate
            }
            let magnitude = guidance.cue.stage == .turnNow || guidance.cue.currentManeuver == "turn"
                ? turn : bend
            return guidance.cue.direction == "left" ? -magnitude : magnitude
        }
    }
}

/// Display-only, critically damped motion. A lost cue freezes the drawn angle
/// briefly (while the view dims), then returns to centre. No new instruction is
/// inferred from that hold. Exact spring integration is independent of redraw
/// rate; body evaluation itself must never advance this state.
nonisolated final class SteeringWheelMotion {
    static let holdAfterDropout = 0.4
    static let maximumSpeed = 360.0
    static let responsiveness = 11.5

    private(set) var angle = 0.0
    private var springTarget = 0.0
    private var velocity = 0.0
    private var lastUpdate: TimeInterval?
    private var missingSince: TimeInterval?
    private var sessionID: Int?

    func advance(toward target: Double?, at now: TimeInterval, reduceMotion: Bool,
                 session: Int = 0) -> Double {
        guard now.isFinite else { return angle }
        if sessionID != session {
            angle = 0; springTarget = 0; velocity = 0; lastUpdate = nil; missingSince = nil
            sessionID = session
        }
        // Duplicate/backward display timestamps must not rewind the integrator.
        if let lastUpdate, now <= lastUpdate { return angle }
        // The display clock sleeps at rest. Never spend the idle interval
        // moving toward an instruction that only just appeared.
        let elapsed = now - (lastUpdate ?? now)
        let dt = elapsed > 0.05 ? 1.0 / 60 : elapsed
        lastUpdate = now
        let goal: Double
        if let target, target.isFinite {
            missingSince = nil
            goal = min(max(target, -180), 180)
        } else {
            if missingSince == nil { missingSince = now }
            if now - missingSince! < Self.holdAfterDropout {
                springTarget = angle
                velocity = 0
                return angle
            }
            goal = 0
        }
        guard !reduceMotion else {
            angle = goal; springTarget = goal; velocity = 0
            return angle
        }
        // Limit the input speed instead of clipping the drawn angle. This
        // keeps velocity and acceleration continuous even on a reversal.
        let distance = goal - springTarget
        let travel = min(dt, abs(distance) / Self.maximumSpeed)
        let speed = distance < 0 ? -Self.maximumSpeed : Self.maximumSpeed
        if travel > 0 { follow(speed: speed, duration: travel) }
        if travel < dt {
            springTarget = goal
            follow(speed: 0, duration: dt - travel)
        }
        if springTarget == goal && abs(goal - angle) < 0.05 && abs(velocity) < 0.5 {
            angle = goal; velocity = 0
        }
        return angle
    }

    /// Exact critically damped spring in a frame moving with the target.
    /// At constant speed its steady-state lag is twice the speed / omega.
    private func follow(speed: Double, duration dt: Double) {
        let omega = Self.responsiveness
        let lag = 2 * speed / omega
        let displacement = angle - springTarget + lag
        let relativeVelocity = velocity - speed
        let coefficient = relativeVelocity + omega * displacement
        let decay = exp(-omega * dt)
        springTarget += speed * dt
        angle = springTarget - lag + (displacement + coefficient * dt) * decay
        velocity = speed + (relativeVelocity - omega * coefficient * dt) * decay
    }
}

/// The clock the HUD judges a cue against. A paused recording sends no frames,
/// so the wall clock would expire the last cue within a second. While paused,
/// the cue is judged at the moment it was produced, which keeps the paused
/// frame's instruction on screen. Live capture is never paused, so a frozen
/// capture feed still clears its guidance.
nonisolated enum GuidanceDisplayClock {
    static func time(now: Double, guidance: LiveTurnGuidanceSnapshot, isPaused: Bool) -> Double {
        isPaused ? max(guidance.cue.time, guidance.sourceFrameUptime) : now
    }
}
