import AVFoundation
import Combine
import Foundation

/// Feeds the real FrameAnalyzer at the video's own frame rate and measures how
/// often road lines are published and how old each one is when it arrives.
/// Usage: road-lag-benchmark VIDEO START SECONDS
@main struct RoadLagBenchmark {
    @MainActor static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 3, let start = Double(args[1]), let seconds = Double(args[2]) else {
            print("Usage: road-lag-benchmark VIDEO START SECONDS"); exit(2)
        }
        UserDefaults.standard.setVolatileDomain(["guidance.hudProfile": "reference-video2-v1", "guidance.speedUnit": "km/h", "setup.speedUnitConfirmed": true],
                                               forName: UserDefaults.argumentDomain)
        let analyzer = FrameAnalyzer(targetSpeedAnalysisFPS: 15, targetMinimapAnalysisFPS: 30)
        analyzer.reset()
        var roadArrivals: [(arrived: Double, captured: Double)] = []
        var guidanceArrivals = 0
        let roadSink = analyzer.$roadLines.sink { road in
            guard road.capturedAt > 0 else { return }
            roadArrivals.append((ProcessInfo.processInfo.systemUptime, road.capturedAt))
        }
        let guidanceSink = analyzer.$turnGuidance.sink { _ in guidanceArrivals += 1 }
        defer { roadSink.cancel(); guidanceSink.cancel() }

        // Keep one decoded frame at a time and report scheduling delays.
        let asset = AVURLAsset(url: URL(fileURLWithPath: args[0]))
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            print("No video track"); exit(2)
        }
        let fps = Double(try await track.load(.nominalFrameRate))
        guard fps > 0, fps.isFinite, seconds.isFinite, seconds > 0, start.isFinite, start >= 0 else { exit(2) }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60000),
                                       duration: CMTime(seconds: seconds, preferredTimescale: 60000))
        let output = AVAssetReaderTrackOutput(track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { exit(2) }
        reader.add(output)
        guard reader.startReading() else { exit(2) }
        var frameCount = 0, lateFrames = 0
        var began = 0.0, origin = 0.0
        while let sample = output.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard pts.isFinite else { continue }
            if frameCount == 0 {
                began = ProcessInfo.processInfo.systemUptime
                origin = pts
            }
            let wait = began + pts - origin - ProcessInfo.processInfo.systemUptime
            if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            if ProcessInfo.processInfo.systemUptime > began + pts - origin + 1 / fps { lateFrames += 1 }
            analyzer.receive(pixels)
            frameCount += 1
        }
        guard reader.status == .completed, frameCount > 0 else { exit(2) }
        let elapsed = ProcessInfo.processInfo.systemUptime - began + 1 / fps
        print("Frames over one interval late: \(lateFrames)")
        try await Task.sleep(nanoseconds: 300_000_000)
        let ages = roadArrivals.map { ($0.arrived - $0.captured) * 1000 }.sorted()
        let gaps = zip(roadArrivals, roadArrivals.dropFirst()).map { ($1.arrived - $0.arrived) * 1000 }.sorted()
        func pct(_ v: [Double], _ p: Double) -> Double { v.isEmpty ? .nan : v[min(v.count - 1, Int(Double(v.count) * p))] }
        print(String(format: "input %.0f fps, %d frames | road updates %.1f/s, age ms median %.0f p95 %.0f, gap ms median %.0f p95 %.0f max %.0f | guidance updates %.1f/s",
                     fps, frameCount, Double(roadArrivals.count) / elapsed, pct(ages, 0.5), pct(ages, 0.95),
                     pct(gaps, 0.5), pct(gaps, 0.95), gaps.last ?? .nan, Double(guidanceArrivals) / elapsed))
    }
}
