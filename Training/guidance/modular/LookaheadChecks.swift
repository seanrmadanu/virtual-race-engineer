import Foundation

@main
struct LookaheadChecks {
    static func main() {
        var estimate = TurnLookahead()
        for t in [10.0, 10.0, 10.1, 10.2] {
            let reading = estimate.read(side: "left", severity: "sharp", eta: 12.4-t, capture: t, now: t)
            precondition(reading.seconds == (t < 10.2 ? nil : 2))
        }
        precondition(estimate.read(side: "right", severity: "sharp", eta: 2, capture: 10.3, now: 10.3).seconds == nil)
        let cue = TurnGuidanceSample(time: 10.2, stage: .headsUp, direction: "left", reason: "fixture",
            secondsToTurn: 2.2, currentDirection: "straight", upcomingDirection: "left",
            advanceSeconds: 2, advanceSeverity: "sharp")
        let snapshot = LiveTurnGuidanceSnapshot(cue: cue, sourceFrameUptime: 10.2, expiresAt: 10.8, sourceSessionID: 1)
        precondition(cue.instruction == "Sharp left in ~2 s")
        precondition(SteeringWheelTarget.degrees(turn: snapshot, at: 10.2) == 0)
        var voice = SpokenTurnGate()
        precondition(voice.update(snapshot, at: 10.2, includeBends: true).phrase == "Sharp left in about 2 seconds")
        precondition(voice.update(snapshot, at: 10.3, includeBends: true).phrase == nil)
        precondition(!voice.update(snapshot, at: 11, includeBends: true).active)

        func box(_ width: Double) -> CGRect {
            CGRect(x: 0.5-width/2, y: 0.4, width: width, height: width)
        }
        var closing = TrafficTracker(), receding = TrafficTracker(), stationary = TrafficTracker()
        var result: TrafficForecast?
        for t in [0.0, 0.2, 0.4, 0.6] {
            result = closing.update([box(0.12/(2.6-t))], at: t, session: 1)
            if t < 0.6 { precondition(result == nil) }
            precondition(receding.update([box(0.12/(2+t))], at: t, session: 1) == nil)
            precondition(stationary.update([box(0.05)], at: t, session: 1) == nil)
        }
        precondition(abs((result?.seconds ?? 0)-2) < 0.01)
        precondition(closing.update([box(0.066)], at: 0.8, session: 2) == nil)
        precondition(closing.update([], at: 1, session: 2) == nil)
        print("Passed turn timing, voice, wheel and synthetic traffic checks")
    }
}
