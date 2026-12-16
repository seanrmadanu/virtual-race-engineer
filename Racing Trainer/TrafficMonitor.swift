import Foundation
import CoreGraphics
import Combine

private nonisolated struct TrafficInput: @unchecked Sendable {
    // The producer retains the buffer. All readers lock it read-only.
    let frame: FrameEnvelope
    let cockpit: Bool
}

@MainActor final class TrafficMonitor: ObservableObject {
    @Published private(set) var forecast: TrafficForecast?
    @Published private(set) var unavailable = false
    private var tracker = TrafficTracker()
    private var session: Int?
    private var lastRequest = -Double.infinity
    private var busy = false
    private var generation = 0

    func stop(_ analyzer: FrameAnalyzer) {
        _ = analyzer.takeTrafficFrame(enabled: false)
        generation += 1
        session = nil
        forecast = nil
        unavailable = false
        tracker = TrafficTracker()
        lastRequest = -.infinity
    }

    func tick(_ analyzer: FrameAnalyzer, enabled: Bool, cockpit: Bool, now: Double) {
        if session != nil && (!enabled || session != analyzer.activeSession) { stop(analyzer) }
        guard enabled else { return }
        session = analyzer.activeSession
        if let forecast, now - forecast.capturedAt > 0.4 { self.forecast = nil }
        guard !busy, now - lastRequest >= (unavailable ? 4 : 0.18),
              let frame = analyzer.takeTrafficFrame(enabled: true),
              frame.sourceSessionID == session, (0...0.2).contains(now-frame.capturedAt) else { return }
        busy = true
        lastRequest = now
        let token = generation
        let input = TrafficInput(frame: frame, cockpit: cockpit)
        Task {
            let boxes = await Task.detached(priority: .utility) {
                autoreleasepool { try? TrafficDetector.detect(input.frame.pixels, cockpit: input.cockpit) }
            }.value
            busy = false
            guard generation == token, frame.sourceSessionID == analyzer.activeSession else { return }
            unavailable = boxes == nil
            guard ProcessInfo.processInfo.systemUptime - frame.capturedAt <= 0.4, let boxes else {
                forecast = nil
                tracker = TrafficTracker()
                return
            }
            forecast = tracker.update(boxes, at: frame.capturedAt, session: frame.sourceSessionID)
        }
    }

    func advisory(_ analyzer: FrameAnalyzer, at now: Double) -> String? {
        let turn = analyzer.turnGuidance
        guard let f = forecast, turn.sourceSessionID == f.session,
              (0...0.4).contains(now-f.capturedAt), turn.isFresh(at: now), turn.cue.stage != .unavailable,
              let speed = analyzer.coachSpeed, speed.sourceSessionID == f.session, speed.value > 5,
              (0...0.5).contains(now-speed.sourceFrameUptime) else { return nil }
        let road = analyzer.roadLines
        // Never advise a lane change. A positioning hint requires two measured
        // painted boundaries at the vehicle's depth and a straight route.
        guard turn.cue.stage == .straight, analyzer.coachSnapshot.severity == .straight,
              !["left","right"].contains(turn.cue.upcomingDirection ?? ""),
              f.seconds > 1.4, f.isIsolated, road.hasCorridor, road.bend == "straight",
              road.isFresh(at: now), abs(road.capturedAt-f.capturedAt) < 0.2,
              let pair = zip(road.left,road.right).min(by: {
                  abs($0.0.y-f.box.maxY) < abs($1.0.y-f.box.maxY)
              }), abs(pair.0.y-f.box.maxY) < 0.02 else { return f.text }
        let width = pair.1.x - pair.0.x
        let clearance = max(0.55*width, 1.5*f.box.width)
        if f.offset > 0.04, f.projectedX > 0.54, f.box.minX < pair.1.x,
           min(f.box.minX, f.projectedX-f.box.width/2) - pair.0.x > clearance {
            return "Traffic right · Keep left in lane"
        }
        if f.offset < -0.04, f.projectedX < 0.46, f.box.maxX > pair.0.x,
           pair.1.x - max(f.box.maxX, f.projectedX+f.box.width/2) > clearance {
            return "Traffic left · Keep right in lane"
        }
        return f.text
    }
}
