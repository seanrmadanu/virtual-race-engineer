import AVFoundation
import Foundation

/// Replay real 1080p BGRA frames when the command-line AVAssetReader is unavailable.
/// The wheel is sampled on a synthetic 60 Hz display clock between 10 Hz inputs.
@main struct RawGuidanceCheck {
    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 5, let first = Double(args[1]), first.isFinite, first >= 0,
              let frames = Int(args[2]), frames > 0,
              ["motorfest-standard-v1", "reference-video2-v1"].contains(args[3]),
              ["km/h", "mph"].contains(args[4]) else {
            throw ModelReviewError.invalid("Use check-raw-guidance.sh VIDEO START SECONDS PROFILE UNIT")
        }
        UserDefaults.standard.setVolatileDomain([
            "guidance.hudProfile": args[3], "guidance.speedUnit": args[4],
            "setup.speedUnitConfirmed": true, "practice.goal": "Balanced"
        ], forName: UserDefaults.argumentDomain)
        let analyzer = FrameAnalyzer(targetSpeedAnalysisFPS: 15, targetMinimapAnalysisFPS: 30)
        analyzer.reset()
        var practice = PracticeState()
        let motion = SteeringWheelMotion()
        var accepted = 0, brakeHints = 0, conflicts = 0, warnings = 0
        var previous = 0.0, peakStep = 0.0
        let start = ProcessInfo.processInfo.systemUptime
        print("seconds,stage,direction,waiting,displaySpeed,coachSpeed,targetDegrees,drawnDegrees,mapMs,hint,instruction")
        for i in 0..<frames {
            let buffer = try readFrame()
            let pts = first + Double(i) / 10
            analyzer.receive(buffer, pts: pts)
            let wait = max(0.065, start + Double(i + 1) / 10 - ProcessInfo.processInfo.systemUptime)
            try await Task.sleep(nanoseconds: UInt64(wait * 1e9))
            let now = ProcessInfo.processInfo.systemUptime
            let turn = analyzer.turnGuidance
            practice.update(analyzer, car: "", tune: "", observe: false, goal: "Balanced", now: now)
            let target = SteeringWheelTarget.degrees(turn: turn, at: now)
            if analyzer.coachSpeed != nil { accepted += 1 }
            if practice.hint?.hasPrefix("Brake") == true { brakeHints += 1 }
            if turn.cue.waitingFor == .routeBehind && turn.isFresh(at: now) {
                warnings += 1
                if target != nil || practice.hint != nil { conflicts += 1 }
            }
            if let target, target != 0 {
                if ![.following, .turnNow].contains(turn.cue.stage) ||
                    (target < 0 ? "left" : "right") != turn.cue.direction { conflicts += 1 }
            }
            for tick in 0..<6 {
                let angle = motion.advance(toward: target, at: Double(i * 6 + tick) / 60,
                                           reduceMotion: false, session: turn.sourceSessionID)
                peakStep = max(peakStep, abs(angle - previous))
                previous = angle
            }
            let speed = analyzer.detectedSpeed.map(String.init) ?? ""
            let trusted = analyzer.coachSpeed.map { String($0.value) } ?? ""
            let degrees = target.map { String($0) } ?? ""
            let hint = (practice.hint ?? "").replacingOccurrences(of: ",", with: " ")
            print([String(format: "%.1f", pts), turn.cue.stage.rawValue, turn.cue.direction,
                   turn.cue.waitingFor?.rawValue ?? "", speed, trusted, degrees, String(previous),
                   String(analyzer.coachSnapshot.processingLatencyMilliseconds), hint, turn.cue.instruction.replacingOccurrences(of: ",", with: " ")].joined(separator: ","))
        }
        let braking = accepted == 0 ? "unverified (no trusted speed)" : "\(brakeHints) brake samples, timing unverified"
        let summary = "samples=\(frames) trustedSpeed=\(accepted) offRoute=\(warnings) conflicts=\(conflicts) peakDegreesPerTick=\(peakStep) braking=\(braking)\n"
        FileHandle.standardError.write(Data(summary.utf8))
        if conflicts > 0 { throw ModelReviewError.invalid("Contradictory steering or route cue") }
    }

    private static func readFrame() throws -> CVPixelBuffer {
        let width = 1920, height = 1080, rowBytes = 1920 * 4
        var raw: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &raw) == kCVReturnSuccess,
              let buffer = raw, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess
        else { throw ModelReviewError.invalid("Cannot allocate frame") }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let dst = CVPixelBufferGetBaseAddress(buffer) else { throw ModelReviewError.invalid("No pixels") }
        var data = Data()
        while data.count < rowBytes * height {
            guard let chunk = try FileHandle.standardInput.read(upToCount: rowBytes * height - data.count),
                  !chunk.isEmpty else { throw ModelReviewError.invalid("Clip ended before requested duration") }
            data.append(chunk)
        }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        data.withUnsafeBytes { source in
            for y in 0..<height {
                memcpy(dst + y * stride, source.baseAddress! + y * rowBytes, rowBytes)
            }
        }
        return buffer
    }
}
