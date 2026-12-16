import CoreGraphics
import CoreVideo
import Foundation
import Vision

/// Raw OCR only. A successful observation is not a reviewed training label.
nonisolated struct SpeedOCRResult: Sendable {
    let speed: Int?
    /// Legacy live HUD configuration, not a unit recognized from the image.
    let unit: String?
    let confidence: Float
    let rawText: String
}

/// The same fixed Motorfest HUD crop and candidate ranking used by live capture.
/// Offline callers must validate layout and explicitly supply the source unit.
/// There is deliberately no temporal smoothing or carry-forward in this layer.
nonisolated enum MotorfestSpeedRecognizer {
    private static let speedOCREdgeTolerance: CGFloat = 0.01
    private static let maximumReasonableSpeed = 650

    static func liveReading(_ buffer: CVPixelBuffer, reference: Bool) -> SpeedOCRResult {
        let crop = reference ? CGRect(x: 0.075, y: 0.854, width: 0.070, height: 0.073)
                             : MotorfestHUDLayout.speedOCR.normalizedRect
        let vision = recognize(in: buffer, region: crop, rejectEdgePixels: true)
        guard let digits = HUDSpeedDigits.read(buffer, reference: reference) else { return vision }
        if let number = vision.speed {
            return number == digits ? vision : unknown(rawText: "Readers disagree")
        }
        // Keep uncalibrated shape matches below the coaching evidence threshold.
        return SpeedOCRResult(speed: digits, unit: MotorfestHUDLayout.speedUnit,
                              confidence: 0.25, rawText: "HUD digits \(digits)")
    }

    static func recognize(in pixelBuffer: CVPixelBuffer, region: CGRect = MotorfestHUDLayout.speedOCR.normalizedRect,
                          rejectEdgePixels: Bool = false) -> SpeedOCRResult {
        if rejectEdgePixels && cropCutsBrightPixels(pixelBuffer, region: region) {
            return unknown(rawText: "crop_edge_pixels")
        }
        return recognize(using: VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:]), region: region)
    }

    /// Vision can omit a partial digit from its text box. Check actual crop-edge pixels too.
    /// This conservative profile check can reject glare; it must never fill in a missing digit.
    static func cropCutsBrightPixels(_ buffer: CVPixelBuffer, region: CGRect) -> Bool {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              region.minX >= 0, region.minY >= 0, region.maxX <= 1, region.maxY <= 1,
              region.width > 0, region.height > 0 else { return true }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return true }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let left = Int(region.minX * Double(width)), right = min(width - 1, Int(region.maxX * Double(width)) - 1)
        let top = Int(region.minY * Double(height)), bottom = min(height, Int(region.maxY * Double(height)))
        var bright = 0
        for y in top..<bottom {
            for x in [left, min(right, left + 1), max(left, right - 1), right] {
                let offset = y * stride + x * 4
                let channels = [Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2])]
                if channels.min()! >= 190 && channels.max()! - channels.min()! <= 45 { bright += 1 }
            }
        }
        return bright >= 2
    }

    static func recognize(in image: CGImage) -> SpeedOCRResult {
        recognize(using: VNImageRequestHandler(cgImage: image, options: [:]), region: MotorfestHUDLayout.speedOCR.normalizedRect)
    }

    private static func recognize(using handler: VNImageRequestHandler, region: CGRect) -> SpeedOCRResult {
        let fast = read(handler, region: region, level: .fast)
        if fast.speed != nil && fast.confidence >= 0.5 { return fast }
        let retry = read(handler, region: region, level: .accurate)
        guard retry.confidence >= 0.7, let value = retry.speed,
              fast.speed == nil || fast.speed == value else { return unknown(rawText: fast.rawText) }
        return retry
    }

    private static func read(_ handler: VNImageRequestHandler, region: CGRect,
                             level: VNRequestTextRecognitionLevel) -> SpeedOCRResult {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.minimumTextHeight = 0.025
        request.usesLanguageCorrection = false
        request.regionOfInterest = visionRegion(
            fromTopLeftRegion: region
        )

        do {
            try handler.perform([request])
        } catch {
            return unknown()
        }

        guard let observations = request.results, !observations.isEmpty else {
            return unknown()
        }

        var displayedNumericFragments: [String] = []
        var speedCandidates: [SpeedCandidate] = []

        for observation in observations {
            let topCandidates = observation.topCandidates(3)
            // A digit cut off at the crop edge can turn 114 into 14.
            let isClippedHorizontally =
                observation.boundingBox.minX < speedOCREdgeTolerance ||
                observation.boundingBox.maxX > 1 - speedOCREdgeTolerance
            if isClippedHorizontally { continue }

            if let primaryCandidate = topCandidates.first {
                let normalizedPrimary = normalizedNumericOCRText(primaryCandidate.string)
                if !normalizedPrimary.isEmpty {
                    displayedNumericFragments.append(normalizedPrimary)
                }
            }

            for recognizedText in topCandidates {
                let normalizedText = normalizedNumericOCRText(recognizedText.string)
                guard !normalizedText.isEmpty,
                      normalizedText.count <= 3,
                      let value = Int(normalizedText),
                      value >= 0, value <= maximumReasonableSpeed else {
                    continue
                }

                let score = speedCandidateScore(
                    value: value,
                    confidence: recognizedText.confidence,
                    boundingBox: observation.boundingBox
                )
                speedCandidates.append(SpeedCandidate(
                    value: value, confidence: recognizedText.confidence, score: score
                ))
            }
        }

        let numericDebugText = displayedNumericFragments.joined(separator: " | ")
        guard let bestCandidate = speedCandidates.max(by: { $0.score < $1.score }) else {
            return unknown(rawText: numericDebugText)
        }
        return SpeedOCRResult(
            speed: bestCandidate.value,
            unit: MotorfestHUDLayout.speedUnit,
            confidence: bestCandidate.confidence,
            rawText: numericDebugText
        )
    }

    private static func unknown(rawText: String = "") -> SpeedOCRResult {
        SpeedOCRResult(
            speed: nil, unit: MotorfestHUDLayout.speedUnit,
            confidence: 0, rawText: rawText
        )
    }

    private static func normalizedNumericOCRText(_ text: String) -> String {
        var result = ""
        for character in text {
            if character.isNumber {
                result.append(character)
                continue
            }
            switch character {
            case "O", "o", "Q": result.append("0")
            case "I", "i", "l", "|": result.append("1")
            case "Z", "z": result.append("2")
            case "S", "s": result.append("5")
            case "B": result.append("8")
            default: break
            }
        }
        return result
    }

    private static func visionRegion(fromTopLeftRegion region: CGRect) -> CGRect {
        CGRect(x: region.minX, y: 1.0 - region.maxY, width: region.width, height: region.height)
    }

    private static func speedCandidateScore(
        value: Int, confidence: VNConfidence, boundingBox: CGRect
    ) -> Double {
        var score = Double(confidence) * 2.0
        score += Double(String(value).count) * 0.18
        score += Double(boundingBox.width * boundingBox.height) * 80.0
        if value < 10 { score -= 0.12 }
        return score
    }

    private struct SpeedCandidate {
        let value: Int
        let confidence: Float
        let score: Double
    }
}

/// Three fixed-width digits. Each UInt32 stores one row of a 20 by 32 mask
/// sampled from the development clip. A marginal match cannot fill in a digit.
nonisolated enum HUDSpeedDigits {
    private static let masks: [[UInt32]] = [
        [8064, 32704, 65264, 123000, 114744, 229432, 229404, 229404, 229404, 229404, 229404, 229404, 229404, 229404, 229404, 229404, 229404, 229404, 229404, 229404, 229404, 229404, 229404, 229404, 229404, 98364, 114744, 57456, 65504, 8128, 0, 0], // 0
        [6144, 7680, 7936, 8128, 7648, 7392, 7264, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 7168, 0, 0], // 1
        [16256, 32704, 65504, 114800, 229432, 196664, 458776, 458776, 458752, 458752, 229376, 229376, 114688, 114688, 57344, 28672, 14336, 15360, 7168, 3584, 1792, 896, 896, 448, 224, 240, 56, 56, 524284, 524284, 0, 0], // 2
        [8064, 32736, 63984, 122936, 114716, 229404, 229404, 229376, 229376, 229376, 229376, 114688, 114688, 61440, 32256, 65024, 61440, 114688, 229376, 229376, 196608, 458752, 458752, 458766, 229390, 229404, 245788, 122936, 65392, 32736, 8064, 0], // 3
        [12288, 14336, 14336, 7168, 7168, 3584, 3584, 1792, 1792, 896, 896, 896, 448, 480, 224, 57568, 57456, 57400, 57400, 57400, 57372, 57372, 57358, 524286, 1048574, 524284, 57344, 57344, 57344, 57344, 0, 0], // 4
        [131056, 131064, 131064, 24, 24, 24, 24, 24, 24, 24, 24, 32664, 65528, 123000, 114744, 229400, 229376, 196608, 196608, 196608, 196608, 196608, 196608, 229376, 229404, 229404, 114744, 123000, 65520, 32736, 3840, 0], // 5
        [0, 6144, 7168, 3584, 3584, 1536, 1792, 768, 384, 384, 448, 192, 224, 4064, 32752, 65520, 123000, 114744, 229400, 229404, 196636, 196636, 229404, 229404, 229404, 229432, 114744, 57456, 32736, 16320, 0, 0], // 6
        [262104, 524280, 524280, 491544, 229400, 229400, 98328, 114688, 49152, 49152, 57344, 57344, 28672, 28672, 12288, 14336, 14336, 7168, 7168, 3072, 3584, 3584, 3584, 1792, 1792, 896, 896, 384, 448, 448, 0, 0], // 7
        [8064, 32736, 65520, 123000, 229432, 229404, 196636, 196636, 196636, 229404, 229404, 245816, 114808, 63984, 65504, 65504, 122992, 245816, 229404, 458764, 458766, 458766, 393230, 458766, 458766, 229404, 229436, 114808, 65520, 16320, 0, 0], // 8
        [8064, 32704, 65520, 123000, 229432, 229436, 458780, 458780, 458780, 458780, 458780, 229404, 229436, 245880, 123120, 131040, 65472, 61440, 28672, 28672, 14336, 14336, 7168, 7168, 3584, 3584, 1792, 1792, 896, 896, 0, 0], // 9
    ]

    static func read(reference: Bool, pixel: (Int, Int) -> Int) -> Int? {
        let centers = reference ? [168, 212, 257] : [125, 171, 218]
        var value = 0
        for center in centers {
            var rows = [UInt32](repeating: 0, count: 32)
            for y in 0..<32 {
                let py = reference ? 936 + 2*y : 932 + (y*65 + 15)/31
                for x in 0..<20 {
                    let px = center + (reference ? 2*x-19 : (x*40+9)/19-20)
                    if pixel(px, py) >= 213 { rows[y] |= 1 << x }
                }
            }
            let distances = masks.enumerated().map { digit, mask in
                var best = 640
                for dy in -1...1 {
                    for dx in -1...1 {
                        var cost = 0
                        for y in 0..<32 {
                            let pos = dy + y
                            let bits: UInt32 = (0..<32).contains(pos) ? rows[pos] << dx : 0
                            cost += (bits ^ mask[y]).nonzeroBitCount
                        }
                        best = min(cost, best)
                    }
                }
                return (digit, best)
            }.sorted { $0.1 < $1.1 }
            guard distances[0].1 <= 94, distances[1].1 - distances[0].1 >= 24 else { return nil }
            value = value * 10 + distances[0].0
        }
        return value <= 500 ? value : nil
    }

    static func read(_ buffer: CVPixelBuffer, reference: Bool) -> Int? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(buffer) == 1920, CVPixelBufferGetHeight(buffer) == 1080,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let bytes = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        return read(reference: reference) { x, y in
            let offset = y * stride + 4*x
            return Int(min(bytes[offset], bytes[offset+1], bytes[offset+2]))
        }
    }
}
