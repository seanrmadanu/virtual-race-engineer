import Foundation
import Vision
import CoreGraphics
import CoreVideo

/// Normalized, top-left-origin input coordinates. This detector is an optional
/// experiment for gameplay. No observation implies that an adjacent lane is clear.
nonisolated struct TrafficDetector {
    enum DetectionError: Error { case unreadablePixels }
    private static func crop(_ buffer: CVPixelBuffer, roi: CGRect) throws -> CGImage {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw DetectionError.unreadablePixels }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let row = CVPixelBufferGetHeight(buffer) - Int(roi.maxY)
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: base.advanced(by: row * stride + Int(roi.minX)*4),
                width: Int(roi.width), height: Int(roi.height), bitsPerComponent: 8, bytesPerRow: stride,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                    CGImageAlphaInfo.noneSkipFirst.rawValue), let image = context.makeImage() else {
            throw DetectionError.unreadablePixels
        }
        return image
    }
    private static let vehicles: Set<String> = ["car","automobile","truck","bus","van","motorcycle",
        "sportscar","semi_truck","police_car","firetruck","motorhome","formula_one_car","nascar"]

    static func detect(_ pixels: CVPixelBuffer, cockpit: Bool) throws -> [CGRect] {
        let w = CGFloat(CVPixelBufferGetWidth(pixels)), h = CGFloat(CVPixelBufferGetHeight(pixels))
        guard w >= 480, h >= 270, abs(w / h - 16.0 / 9.0) < 0.03 else { return [] }
        // Omit both HUD dials, the inset camera and the player's own vehicle.
        let top = 0.315, bottom = cockpit ? 0.62 : 0.495
        let roi = CGRect(x: 0.19*w, y: (1-bottom)*h, width: 0.62*w, height: (bottom-top)*h).integral
        let image = try crop(pixels, roi: roi)
        let proposal = VNGenerateObjectnessBasedSaliencyImageRequest()
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([proposal])
        let candidates = proposal.results?.first?.salientObjects ?? []
        var found = [CGRect]()
        for candidate in candidates.prefix(4) {
            let b = VNImageRectForNormalizedRect(candidate.boundingBox, image.width, image.height)
            let box = CGRect(x: (roi.minX + b.minX)/w, y: 1-(roi.minY + b.maxY)/h,
                             width: b.width/w, height: b.height/h)
            guard (0.018...0.23).contains(box.width), (0.37...bottom).contains(box.maxY),
                  (0.55...3.4).contains(b.width/max(1,b.height)), box.height > 0.018 else { continue }
            let crop = CGRect(x: b.minX, y: roi.height - b.maxY, width: b.width, height: b.height)
                .insetBy(dx: -b.width*0.1, dy: -b.height*0.1).integral
            guard let patch = image.cropping(to: crop.intersection(CGRect(origin: .zero, size: roi.size))) else { continue }
            let classification = VNClassifyImageRequest()
            try VNImageRequestHandler(cgImage: patch, options: [:]).perform([classification])
            if classification.results?.contains(where: {
                vehicles.contains($0.identifier) && $0.confidence >= 0.50
            }) == true { found.append(box) }
        }
        return found
    }
}

nonisolated struct TrafficForecast: Equatable, Sendable {
    var capturedAt: Double
    var session: Int
    var box: CGRect
    var seconds: Double
    var offset: Double
    var projectedX: Double
    var isIsolated: Bool
    var text: String {
        if seconds < 1.1 { return "Traffic close · Ease off" }
        if projectedX < 0.45 { return "Closing on traffic to the left" }
        if projectedX > 0.55 { return "Closing on traffic to the right" }
        return "Closing on traffic ahead"
    }
}

/// Estimate time to contact from the slope of inverse apparent width.
/// Reject isolated detections, sideways crossings, switches and noisy scale jumps.
nonisolated struct TrafficTracker {
    private var history: [(t: Double, box: CGRect, single: Bool)] = []
    private var session = -1
    mutating func update(_ boxes: [CGRect], at time: Double, session: Int) -> TrafficForecast? {
        let candidates = boxes.filter { b in
            b.minX >= 0 && b.maxX <= 1 && b.minY >= 0 && b.maxY <= 1 &&
            (0.018...0.23).contains(b.width) && b.height > 0 && abs(b.midX-0.5) <= 0.24
        }
        guard time.isFinite, time >= 0, !candidates.isEmpty else { history = []; return nil }
        if self.session != session || history.last.map({ time <= $0.t || time-$0.t > 0.45 }) == true {
            history = []
        }
        self.session = session
        let prior = history.last?.box
        let matched = candidates.filter { box in
            guard let prior else { return false }
            return hypot(box.midX-prior.midX, box.midY-prior.midY) < max(0.025, prior.width*0.55)
                && (0.82...1.36).contains(box.width/prior.width)
        }
        if matched.count != 1 { history = [] }
        guard let current = matched.count == 1 ? matched.first :
            candidates.min(by: { abs($0.midX-0.5) < abs($1.midX-0.5) }) else { return nil }
        history.append((time, current, boxes.count == 1))
        history.removeAll { time - $0.t > 0.95 }
        guard history.count >= 4, let first = history.first, time - first.t >= 0.42,
              current.width > first.box.width * 1.14 else { return nil }
        let count = Double(history.count)
        let meanTime = history.reduce(0.0) { $0 + ($1.t-time) } / count
        let meanInv = history.reduce(0.0) { $0 + 1.0/$1.box.width } / count
        var variance = 0.0, covariance = 0.0, lateral = 0.0
        for sample in history {
            let dt = sample.t - time - meanTime
            variance += dt*dt
            covariance += dt * (1.0/sample.box.width - meanInv)
            lateral += dt * (sample.box.midX-current.midX)
        }
        guard variance > 0, covariance < 0 else { return nil }
        let slope = covariance / variance
        let intercept = meanInv - slope * meanTime
        let eta = -intercept / slope
        let projected = current.midX + lateral / variance * min(eta, 1.0)
        guard (0.3...2.7).contains(eta), abs(projected - 0.5) <= 0.14 + current.width/2,
              history.allSatisfy({ abs((intercept + slope*($0.t-time))*$0.box.width - 1) <= 0.09 })
        else { return nil }
        return TrafficForecast(capturedAt: time, session: session, box: current, seconds: eta,
                               offset: current.midX - 0.5, projectedX: projected,
                               isIsolated: history.allSatisfy(\.single))
    }
}
