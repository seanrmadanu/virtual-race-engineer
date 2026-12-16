import AVFoundation
import Combine
import CoreGraphics
import CoreVideo
import Foundation

/// Source time stays in the analysis clock, independent of movie position.
nonisolated struct FrameEnvelope {
    enum Source: String { case capture, playback, replay }
    let frameID: UInt64
    let source: Source
    let sourcePTS: Double?
    let pixels: CVPixelBuffer
    let capturedAt: TimeInterval
    let sourceSessionID: Int
}

private struct MinimapAnalyzerSnapshot {
    let analyzedFrameCount:
        Int

    let analysisFPS:
        Double

    let analysisMilliseconds:
        Double

    let minimapVisible:
        Bool

    let minimapConfidence:
        Float

    let playerDetectionConfidence:
        Float

    let rimStructureConfidence:
        Float

    let routeDetected:
        Bool

    let routeConfidence:
        Float

    let routeSource:
        MinimapRouteSource

    let diagnostic:
        MinimapDetectionDiagnostic

    let cyanMarkerPixelCount:
        Int

    let routeMaskPixelCount:
        Int

    let yellowCandidatePixelCount:
        Int

    let learnedCandidatePixelCount:
        Int

    let shortRouteCandidateFound:
        Bool

    let shortRouteVerifierConfidence:
        Float

    let routeComponentCount:
        Int

    let ignoredYellowComponentCount:
        Int

    let routeMaskImage:
        CGImage?

    let coach:
        MinimapCoachSnapshot

    static let empty =
        MinimapAnalyzerSnapshot(
            analyzedFrameCount:
                0,
            analysisFPS:
                0,
            analysisMilliseconds:
                0,
            minimapVisible:
                false,
            minimapConfidence:
                0,
            playerDetectionConfidence:
                0,
            rimStructureConfidence:
                0,
            routeDetected:
                false,
            routeConfidence:
                0,
            routeSource:
                .none,
            diagnostic:
                .waiting,
            cyanMarkerPixelCount:
                0,
            routeMaskPixelCount:
                0,
            yellowCandidatePixelCount:
                0,
            learnedCandidatePixelCount:
                0,
            shortRouteCandidateFound:
                false,
            shortRouteVerifierConfidence:
                0,
            routeComponentCount:
                0,
            ignoredYellowComponentCount:
                0,
            routeMaskImage:
                nil,
            coach:
                .empty
        )
}

final class FrameAnalyzer:
    ObservableObject {

    // MARK: - Frame Information

    @Published private(set)
    var frameWidth = 0

    @Published private(set)
    var frameHeight = 0

    @Published private(set)
    var capturedFrameCount = 0

    @Published private(set)
    var lastFrameDate: Date?

    // MARK: - Speed Analyzer Statistics

    @Published private(set)
    var speedAnalyzedFrameCount = 0

    @Published private(set)
    var speedAnalysisFPS = 0.0

    // Backwards compatibility.
    @Published private(set)
    var analyzedFrameCount = 0

    @Published private(set)
    var analysisFPS = 0.0

    // MARK: - Minimap Analyzer Statistics

    @Published private var minimapSnapshot =
        MinimapAnalyzerSnapshot.empty

    /// Lane lines with paint support in their own frame (smoothed). Used by guidance.
    private(set) var modelSupportsLine: Bool?
    @Published private(set) var roadLines = RoadLineObservation.empty
    /// Lane lines for drawing: also holds a line briefly through a dropout.
    @Published private(set) var roadDisplay = RoadLineObservation.empty
    @Published private(set) var turnGuidance = LiveTurnGuidanceSnapshot.empty
    private var liveTurnPipeline = LiveTurnGuidancePipeline()
    /// Touched only on `roadAnalysisQueue`.
    private var roadTracker = RoadLineTracker()
    /// Guarded by `stateLock`.
    private var roadAnalysisInProgress = false
    /// Guarded by `stateLock`: recent lane observations, oldest first, so guidance
    /// can use the one from the same (or an earlier) frame as its minimap result.
    private var recentRoadObservations: [RoadLineObservation] = []

    var minimapAnalyzedFrameCount:
        Int {

        minimapSnapshot
            .analyzedFrameCount
    }

    var minimapAnalysisFPS:
        Double {

        minimapSnapshot
            .analysisFPS
    }

    var minimapAnalysisMilliseconds:
        Double {

        minimapSnapshot
            .analysisMilliseconds
    }

    // MARK: - Minimap Detection

    var minimapVisible:
        Bool {

        minimapSnapshot
            .minimapVisible
    }

    var minimapConfidence:
        Float {

        minimapSnapshot
            .minimapConfidence
    }

    var yellowRouteDetected:
        Bool {

        minimapSnapshot
            .routeDetected
    }

    var yellowRouteConfidence:
        Float {

        minimapSnapshot
            .routeConfidence
    }

    var playerDetectionConfidence:
        Float {

        minimapSnapshot
            .playerDetectionConfidence
    }

    var rimStructureConfidence:
        Float {

        minimapSnapshot
            .rimStructureConfidence
    }

    var minimapRouteSource:
        MinimapRouteSource {

        minimapSnapshot
            .routeSource
    }

    var minimapDiagnostic:
        MinimapDetectionDiagnostic {

        minimapSnapshot
            .diagnostic
    }

    var cyanMarkerPixelCount:
        Int {

        minimapSnapshot
            .cyanMarkerPixelCount
    }

    var yellowRoutePixelCount:
        Int {

        minimapSnapshot
            .routeMaskPixelCount
    }

    var yellowCandidatePixelCount:
        Int {

        minimapSnapshot
            .yellowCandidatePixelCount
    }

    var learnedCandidatePixelCount:
        Int {

        minimapSnapshot
            .learnedCandidatePixelCount
    }

    var shortRouteCandidateFound:
        Bool {

        minimapSnapshot
            .shortRouteCandidateFound
    }

    var shortRouteVerifierConfidence:
        Float {

        minimapSnapshot
            .shortRouteVerifierConfidence
    }

    var routeComponentCount:
        Int {

        minimapSnapshot
            .routeComponentCount
    }

    var ignoredYellowComponentCount:
        Int {

        minimapSnapshot
            .ignoredYellowComponentCount
    }

    var routeMaskImage:
        CGImage? {

        minimapSnapshot
            .routeMaskImage
    }

    var coachSnapshot:
        MinimapCoachSnapshot {

        minimapSnapshot
            .coach
    }

    // MARK: - Speed OCR

    @Published private(set)
    var detectedSpeed: Int?

    @Published private(set)
    var rawDetectedSpeed: Int?

    @Published private(set)
    var detectedSpeedUnit: String?

    @Published private(set)
    var speedConfidence: Float = 0

    @Published private(set)
    var rawSpeedOCRText = ""

    @Published private(set)
    var speedOCRMilliseconds = 0.0

    // MARK: - Analyzer Rates

    let targetSpeedAnalysisFPS:
        Double

    let targetMinimapAnalysisFPS:
        Double

    var targetAnalysisFPS:
        Double {

        targetSpeedAnalysisFPS
    }

    // MARK: - Queues

    private let speedAnalysisQueue =
        DispatchQueue(
            label:
                "com.racingtrainer.speed-analysis",
            qos:
                .userInitiated
        )

    private let minimapAnalysisQueue =
        DispatchQueue(
            label:
                "com.racingtrainer.minimap-analysis",
            qos:
                .userInitiated
        )

    // Road lines run on every incoming frame (skipping only while the previous
    // frame is still being processed), independent of the slower minimap work.
    private let roadAnalysisQueue =
        DispatchQueue(
            label:
                "com.racingtrainer.road-analysis",
            qos:
                .userInitiated
        )

    private let minimapRouteDetector =
        MinimapRouteDetector()

    private let minimapCoachEngine =
        MinimapDrivingCoachEngine()

    // MARK: - Shared State

    private let stateLock =
        NSLock()

    private var capturedFrameCountStorage =
        0

    private var generation =
        0

    // MARK: - Speed Scheduler

    private var speedAnalyzedFrameCountStorage =
        0

    private var speedAnalysisInProgress =
        false

    private var lastSpeedAcceptedFrameUptime =
        0.0

    private var speedCompletionTimes:
        [TimeInterval] = []

    private var recentSpeedSamples:
        [MinimapSpeedSample] = []

    // MARK: - Minimap Scheduler

    private var minimapAnalyzedFrameCountStorage =
        0

    private var minimapAnalysisInProgress =
        false

    private var lastMinimapAcceptedFrameUptime =
        0.0

    private var minimapCompletionTimes:
        [TimeInterval] = []

    private var latestCompletedMinimapResultSequence =
        0

    // While the full detector is busy, retain only the newest frame. After
    // detection finishes, the lightweight tracker aligns the verified path
    // to this frame instead of processing a queue of stale video frames.
    private var pendingTrackingPixelBuffer:
        CVPixelBuffer?

    private var pendingTrackingFrameUptime =
        0.0

    // A small tolerance prevents 30 FPS input timestamps that arrive a
    // fraction early from being needlessly cut down to 15 FPS.
    private let schedulerIntervalTolerance =
        0.90

    // MARK: - Speed Filter

    private(set) var coachSpeed: MinimapSpeedSample?
    var activeSession: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation
    }
    private(set) var speedTrace: [(time: Double, value: Int)] = []
    private var speedFilter = SpeedReadingFilter()

    private var detectedSpeedUnitStorage:
        String? =
            MotorfestHUDLayout.speedUnit

    // MARK: - Init

    init(
        targetSpeedAnalysisFPS:
            Double = 15.0,
        targetMinimapAnalysisFPS:
            Double = 30.0
    ) {
        self.targetSpeedAnalysisFPS =
            max(
                targetSpeedAnalysisFPS,
                0.5
            )

        self.targetMinimapAnalysisFPS =
            max(
                targetMinimapAnalysisFPS,
                0.5
            )
        detectedSpeedUnitStorage = confirmedGuidanceSpeedUnit()?.uppercased()
    }

    // MARK: - Receive Frame

    func receive(
        _ sampleBuffer:
            CMSampleBuffer
    ) {
        guard let pixelBuffer =
                CMSampleBufferGetImageBuffer(
                    sampleBuffer
                ) else {
            return
        }

        receive(envelope(for: pixelBuffer, source: .capture,
                         pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds))
    }

    func receive(_ pixelBuffer: CVPixelBuffer, pts: Double? = nil) {
        receive(envelope(for: pixelBuffer, source: .playback, pts: pts))
    }

    private var nextFrameID: UInt64 = 0

    func envelope(for pixels: CVPixelBuffer, source: FrameEnvelope.Source, pts: Double?) -> FrameEnvelope {
        stateLock.lock()
        defer { stateLock.unlock() }
        nextFrameID &+= 1
        return FrameEnvelope(frameID: nextFrameID, source: source, sourcePTS: pts?.isFinite == true ? pts : nil,
                             pixels: pixels, capturedAt: ProcessInfo.processInfo.systemUptime,
                             sourceSessionID: generation)
    }

    private var lastEnvelopeTime = -Double.infinity

    func receive(_ frame: FrameEnvelope) {
        let pixelBuffer = frame.pixels
        let currentUptime = frame.capturedAt
        let speedMinimumInterval =
            1.0 /
            targetSpeedAnalysisFPS *
            schedulerIntervalTolerance

        let minimapMinimumInterval =
            1.0 /
            targetMinimapAnalysisFPS *
            schedulerIntervalTolerance

        stateLock.lock()

        guard generation == frame.sourceSessionID, currentUptime.isFinite,
              currentUptime > lastEnvelopeTime, currentUptime <= ProcessInfo.processInfo.systemUptime else {
            stateLock.unlock()
            return
        }
        lastEnvelopeTime = currentUptime
        if keepsLatestFrame { latestFrameStorage = pixelBuffer }
        if wantsTrafficFrame { trafficFrame = frame }

        capturedFrameCountStorage +=
            1

        let currentCapturedFrameCount =
            capturedFrameCountStorage

        let currentGeneration =
            generation

        // MARK: Speed Scheduling

        let speedTimePassed =
            currentUptime -
            lastSpeedAcceptedFrameUptime >=
            speedMinimumInterval

        let shouldAnalyzeSpeed =
            speedTimePassed &&
            !speedAnalysisInProgress

        if shouldAnalyzeSpeed {
            lastSpeedAcceptedFrameUptime =
                currentUptime

            speedAnalysisInProgress =
                true
        }

        // MARK: Minimap Scheduling

        let minimapTimePassed =
            currentUptime -
            lastMinimapAcceptedFrameUptime >=
            minimapMinimumInterval

        let shouldAnalyzeMinimap =
            minimapTimePassed &&
            !minimapAnalysisInProgress

        if shouldAnalyzeMinimap {
            lastMinimapAcceptedFrameUptime =
                currentUptime

            minimapAnalysisInProgress =
                true

            pendingTrackingPixelBuffer =
                nil

            pendingTrackingFrameUptime =
                0

        } else if minimapAnalysisInProgress {
            pendingTrackingPixelBuffer =
                pixelBuffer

            pendingTrackingFrameUptime =
                currentUptime
        }

        let shouldAnalyzeRoad = !roadAnalysisInProgress
        if shouldAnalyzeRoad { roadAnalysisInProgress = true }

        stateLock.unlock()

        if shouldAnalyzeRoad {
            roadAnalysisQueue.async {
                [weak self, pixelBuffer] in

                self?.analyzeRoad(
                    pixelBuffer: pixelBuffer,
                    sourceFrameUptime: currentUptime,
                    generation: currentGeneration
                )
            }
        }

        if shouldAnalyzeSpeed {
            speedAnalysisQueue.async {
                [weak self, pixelBuffer] in

                self?.analyzeSpeed(
                    pixelBuffer:
                        pixelBuffer,
                    capturedFrameCount:
                        currentCapturedFrameCount,
                    sourceFrameUptime:
                        currentUptime,
                    generation:
                        currentGeneration
                )
            }
        }

        if shouldAnalyzeMinimap {
            minimapAnalysisQueue.async {
                [weak self, pixelBuffer] in

                self?.analyzeMinimap(
                    pixelBuffer:
                        pixelBuffer,
                    sourceFrameUptime:
                        currentUptime,
                    generation:
                        currentGeneration
                )
            }
        }
    }

    // MARK: - Setup screen reading

    // The newest frame, kept only while the setup checklist is reading the
    // screen. It is never guidance evidence.
    private var wantsTrafficFrame = false
    private var trafficFrame: FrameEnvelope?

    // One pending frame, independent of menu OCR. A slow worker skips frames.
    func takeTrafficFrame(enabled: Bool) -> FrameEnvelope? {
        stateLock.lock()
        defer { stateLock.unlock() }
        wantsTrafficFrame = enabled
        defer { trafficFrame = nil }
        return enabled ? trafficFrame : nil
    }

    private var keepsLatestFrame = false
    private var latestFrameStorage: CVPixelBuffer?

    func setKeepsLatestFrame(_ keep: Bool) {
        stateLock.lock()
        keepsLatestFrame = keep
        if !keep { latestFrameStorage = nil }
        stateLock.unlock()
    }

    func latestFrame() -> CVPixelBuffer? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return latestFrameStorage
    }

    // MARK: - Reset

    func reset() {
        stateLock.lock()

        latestFrameStorage = nil
        trafficFrame = nil

        lastEnvelopeTime = -.infinity
        generation +=
            1

        let currentGeneration =
            generation

        capturedFrameCountStorage =
            0

        speedAnalyzedFrameCountStorage =
            0

        speedAnalysisInProgress =
            false

        lastSpeedAcceptedFrameUptime =
            0

        speedCompletionTimes =
            []

        recentSpeedSamples =
            []

        minimapAnalyzedFrameCountStorage =
            0

        minimapAnalysisInProgress =
            false

        lastMinimapAcceptedFrameUptime =
            0

        minimapCompletionTimes =
            []

        latestCompletedMinimapResultSequence =
            0

        pendingTrackingPixelBuffer =
            nil

        pendingTrackingFrameUptime =
            0

        roadAnalysisInProgress = false
        recentRoadObservations = []

        speedFilter = SpeedReadingFilter()
        detectedSpeedUnitStorage = confirmedGuidanceSpeedUnit()?.uppercased()

        stateLock.unlock()

        minimapAnalysisQueue.async {
            [weak self] in

            self?.minimapCoachEngine.reset()
            self?.liveTurnPipeline.reset()
        }

        roadAnalysisQueue.async {
            [weak self] in

            self?.roadTracker.reset()
        }

        DispatchQueue.main.async {
            [weak self] in

            guard let self,
                  self.isCurrentGeneration(
                    currentGeneration
                  ) else {
                return
            }

            self.frameWidth = 0
            self.frameHeight = 0

            self.capturedFrameCount = 0

            self.lastFrameDate = nil

            self.speedAnalyzedFrameCount = 0
            self.speedAnalysisFPS = 0

            self.analyzedFrameCount = 0
            self.analysisFPS = 0

            self.minimapSnapshot =
                .empty

            self.modelSupportsLine = nil
            self.roadLines = .empty
            self.roadDisplay = .empty
            self.turnGuidance = .empty

            self.coachSpeed = nil
            self.speedTrace.removeAll()
            self.detectedSpeed = nil
            self.rawDetectedSpeed = nil
            self.detectedSpeedUnit = nil

            self.speedConfidence = 0

            self.rawSpeedOCRText = ""

            self.speedOCRMilliseconds = 0
        }
    }

    // MARK: - Speed Analysis

    private func analyzeSpeed(
        pixelBuffer:
            CVPixelBuffer,
        capturedFrameCount:
            Int,
        sourceFrameUptime:
            TimeInterval,
        generation currentGeneration:
            Int
    ) {
        autoreleasepool {
            let width =
                CVPixelBufferGetWidth(
                    pixelBuffer
                )

            let height =
                CVPixelBufferGetHeight(
                    pixelBuffer
                )

            let startUptime =
                ProcessInfo
                    .processInfo
                    .systemUptime

            let speedOCRResult =
                recognizeSpeed(
                    in:
                        pixelBuffer
                )

            let completionUptime =
                ProcessInfo
                    .processInfo
                    .systemUptime

            let speedOCRMilliseconds =
                (completionUptime -
                 startUptime) *
                1000.0

            let frameDate =
                Date()

            stateLock.lock()

            guard currentGeneration ==
                    generation else {

                stateLock.unlock()
                return
            }

            speedAnalyzedFrameCountStorage +=
                1

            let analyzedCount =
                speedAnalyzedFrameCountStorage

            let measuredFPS =
                rollingFPS(
                    completionTime:
                        completionUptime,
                    times:
                        &speedCompletionTimes
                )

            let accepted = speedFilter.accept(speedOCRResult.speed, at: sourceFrameUptime)
            let stabilizedSpeed = speedFilter.display(at: sourceFrameUptime)

            let stabilizedUnit =
                detectedSpeedUnitStorage

            // A rejected jump retains the display value, but must not renew
            // the timestamp of that old value as fresh coaching evidence.
            if accepted, speedOCRResult.confidence >= 0.30, let stabilizedSpeed {

                recentSpeedSamples.append(
                    MinimapSpeedSample(
                        value:
                            stabilizedSpeed,
                        confidence:
                            speedOCRResult.confidence,
                        sourceFrameUptime:
                            sourceFrameUptime,
                        completionUptime: completionUptime,
                        sourceSessionID: currentGeneration
                    )
                )

                recentSpeedSamples.removeAll {
                    sourceFrameUptime -
                    $0.sourceFrameUptime >
                    2.0
                }

                if recentSpeedSamples.count > 24 {
                    recentSpeedSamples.removeFirst(
                        recentSpeedSamples.count - 24
                    )
                }
            }

            speedAnalysisInProgress =
                false

            stateLock.unlock()

            DispatchQueue.main.async {
                [weak self] in

                guard let self,
                      self.isCurrentGeneration(
                        currentGeneration
                      ) else {
                    return
                }

                self.frameWidth =
                    width

                self.frameHeight =
                    height

                self.capturedFrameCount =
                    capturedFrameCount

                self.lastFrameDate =
                    frameDate

                self.speedAnalyzedFrameCount =
                    analyzedCount

                self.speedAnalysisFPS =
                    measuredFPS

                self.analyzedFrameCount =
                    analyzedCount

                self.analysisFPS =
                    measuredFPS

                if self.detectedSpeedUnit != stabilizedUnit { self.speedTrace.removeAll() }
                if accepted, speedOCRResult.speed != nil, speedOCRResult.confidence >= 0.30,
                   stabilizedUnit != nil, let stabilizedSpeed {
                    self.coachSpeed = MinimapSpeedSample(value: stabilizedSpeed,
                        confidence: speedOCRResult.confidence, sourceFrameUptime: sourceFrameUptime,
                        completionUptime: completionUptime, sourceSessionID: currentGeneration)
                } else { self.coachSpeed = nil }
                if accepted, let stabilizedSpeed {
                    self.speedTrace.removeAll { sourceFrameUptime - $0.time > 6 }
                    self.speedTrace.append((sourceFrameUptime, stabilizedSpeed))
                }
                self.detectedSpeed = stabilizedSpeed

                self.rawDetectedSpeed =
                    speedOCRResult.speed

                self.detectedSpeedUnit =
                    stabilizedUnit

                self.speedConfidence =
                    speedOCRResult.confidence

                self.rawSpeedOCRText =
                    speedOCRResult.rawText

                self.speedOCRMilliseconds =
                    speedOCRMilliseconds
            }
        }
    }

    // MARK: - Road Analysis

    private func analyzeRoad(
        pixelBuffer: CVPixelBuffer,
        sourceFrameUptime: TimeInterval,
        generation currentGeneration: Int
    ) {
        autoreleasepool {
            let camera = RoadCameraMode(rawValue: UserDefaults.standard.string(forKey: "hud.pathRibbonCamera") ?? "chase") ?? .chase
            let result = roadTracker.update(pixelBuffer, at: sourceFrameUptime, camera: camera)
            let focus = UserDefaults.standard.string(forKey: "practice.goal") ?? "Off"
            let support = focus == "Off" ? nil : PracticeForecast.shared?.supports(result.observation, pixels: pixelBuffer)
            let completed = ProcessInfo.processInfo.systemUptime
            var observation = result.observation, display = result.display
            observation.availableAt = completed
            display.availableAt = completed

            stateLock.lock()
            let current = currentGeneration == generation
            if current {
                roadAnalysisInProgress = false
                recentRoadObservations.append(observation)
                if recentRoadObservations.count > 30 { recentRoadObservations.removeFirst(recentRoadObservations.count - 30) }
            }
            stateLock.unlock()
            guard current else { return }

            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentGeneration(currentGeneration) else { return }
                guard observation.capturedAt >= self.roadLines.capturedAt else { return }
                self.modelSupportsLine = support
                self.roadLines = observation
                self.roadDisplay = display
            }
        }
    }

    /// Newest lane observation from this frame or an earlier one. Caller holds `stateLock`.
    private func roadObservationLocked(atOrBefore time: TimeInterval) -> RoadLineObservation? {
        recentRoadObservations.last { $0.capturedAt <= time }
    }

    // MARK: - Minimap Analysis

    private func analyzeMinimap(
        pixelBuffer:
            CVPixelBuffer,
        sourceFrameUptime:
            TimeInterval,
        generation currentGeneration:
            Int
    ) {
        autoreleasepool {
            let startUptime =
                ProcessInfo
                    .processInfo
                    .systemUptime

            let result =
                detectMinimapElements(
                    in:
                        pixelBuffer
                )

            let detectionCompletionUptime =
                ProcessInfo
                    .processInfo
                    .systemUptime

            stateLock.lock()

            guard currentGeneration ==
                    generation else {

                stateLock.unlock()
                return
            }

            let fullSpeedSample =
                closestSpeedSampleLocked(
                    to:
                        sourceFrameUptime
                )

            stateLock.unlock()

            var coachResult =
                minimapCoachEngine
                    .processFullDetection(
                        result,
                        sourceFrameUptime:
                            sourceFrameUptime,
                        completionUptime:
                            detectionCompletionUptime,
                        speedSample:
                            fullSpeedSample,
                        sourceSessionID: currentGeneration
                    )

            // Pull the newest frame only after the expensive detector and
            // centerline work finish. This skips every stale frame in between.
            stateLock.lock()

            guard currentGeneration ==
                    generation else {

                stateLock.unlock()
                return
            }

            let trackingPixelBuffer =
                pendingTrackingFrameUptime >
                    sourceFrameUptime
                ? pendingTrackingPixelBuffer
                : nil

            let trackingFrameUptime =
                pendingTrackingFrameUptime

            let trackingSpeedSample =
                closestSpeedSampleLocked(
                    to:
                        trackingFrameUptime
                )

            pendingTrackingPixelBuffer =
                nil

            pendingTrackingFrameUptime =
                0

            stateLock.unlock()

            if let trackingPixelBuffer,
               trackingFrameUptime >
                sourceFrameUptime {

                let trackedResult =
                    minimapCoachEngine
                        .processTrackedFrame(
                            pixelBuffer:
                                trackingPixelBuffer,
                            sourceFrameUptime:
                                trackingFrameUptime,
                            completionUptime:
                                ProcessInfo
                                    .processInfo
                                    .systemUptime,
                            speedSample:
                                trackingSpeedSample,
                            sourceSessionID: currentGeneration
                        )

                if let trackedResult {
                    coachResult =
                        trackedResult

                } else if coachResult.state ==
                            .ready {

                    coachResult =
                        minimapCoachEngine
                            .suppressGuidanceAfterTrackingFailure(
                                coachResult,
                                latestFrameUptime:
                                    trackingFrameUptime
                            )
                }
            }

            let completionUptime =
                ProcessInfo
                    .processInfo
                    .systemUptime

            let milliseconds =
                (completionUptime -
                 startUptime) *
                1000.0

            stateLock.lock()

            guard currentGeneration ==
                    generation else {

                stateLock.unlock()
                return
            }

            minimapAnalyzedFrameCountStorage +=
                1

            let analyzedCount =
                minimapAnalyzedFrameCountStorage

            let measuredFPS =
                rollingFPS(
                    completionTime:
                        completionUptime,
                    times:
                        &minimapCompletionTimes
                )

            latestCompletedMinimapResultSequence +=
                1

            let currentSpeed = closestSpeedSampleLocked(to: coachResult.sourceFrameUptime)
            let road = roadObservationLocked(atOrBefore: coachResult.sourceFrameUptime)
            let confirmedUnit = detectedSpeedUnitStorage?.lowercased()
            liveTurnPipeline.rule = LiveTurnGuidancePipeline.rule(turnNowFromMinimap:
                TurnInRule.enabled)
            let liveGuidance = liveTurnPipeline.process(coach: coachResult,
                minimapVisible: result.minimapVisible, minimapConfidence: result.minimapConfidence,
                speed: currentSpeed, speedUnit: confirmedUnit, session: currentGeneration, completedAt: completionUptime,
                road: road)
            coachResult = coachResult.applying(liveGuidance, at: completionUptime)

            let resultSequence =
                latestCompletedMinimapResultSequence

            minimapAnalysisInProgress =
                false

            // A frame may have arrived during the very short tracking pass.
            // It is intentionally discarded; the next accepted frame starts a
            // fresh full detection rather than extending a stale work queue.
            pendingTrackingPixelBuffer =
                nil

            pendingTrackingFrameUptime =
                0

            stateLock.unlock()

            DispatchQueue.main.async {
                [weak self] in

                guard let self,
                      self.shouldPublishMinimapResult(
                        sequence:
                            resultSequence,
                        generation:
                            currentGeneration
                      ) else {
                    return
                }

                // One published assignment keeps the badge, confidence,
                // statistics, and image in sync and avoids a burst of
                // separate SwiftUI redraws for every analyzed frame.
                self.minimapSnapshot =
                    MinimapAnalyzerSnapshot(
                        analyzedFrameCount:
                            analyzedCount,
                        analysisFPS:
                            measuredFPS,
                        analysisMilliseconds:
                            milliseconds,
                        minimapVisible:
                            result.minimapVisible,
                        minimapConfidence:
                            result.minimapConfidence,
                        playerDetectionConfidence:
                            result.playerDetectionConfidence,
                        rimStructureConfidence:
                            result.rimStructureConfidence,
                        routeDetected:
                            result.routeDetected,
                        routeConfidence:
                            result.routeConfidence,
                        routeSource:
                            result.routeSource,
                        diagnostic:
                            result.diagnostic,
                        cyanMarkerPixelCount:
                            result.cyanPlayerPixelCount,
                        routeMaskPixelCount:
                            result.routeMaskPixelCount,
                        yellowCandidatePixelCount:
                            result.yellowCandidatePixelCount,
                        learnedCandidatePixelCount:
                            result.learnedCandidatePixelCount,
                        shortRouteCandidateFound:
                            result.shortRouteCandidateFound,
                        shortRouteVerifierConfidence:
                            result.shortRouteVerifierConfidence,
                        routeComponentCount:
                            result.routeComponentCount,
                        ignoredYellowComponentCount:
                            result.ignoredYellowComponentCount,
                        routeMaskImage:
                            result.routeMaskImage,
                        coach:
                            coachResult
                    )
                self.turnGuidance = liveGuidance
            }
        }
    }

    private func detectMinimapElements(
        in pixelBuffer:
            CVPixelBuffer
    ) -> MinimapRouteAnalysis {

        minimapRouteDetector.analyze(
            pixelBuffer:
                pixelBuffer,
            normalizedCropRect:
                MotorfestHUDLayout
                    .minimapAnalysisRect,
            includeTrainingMask:
                true
        )
    }

    /// Call only while `stateLock` is held.
    private func closestSpeedSampleLocked(
        to sourceFrameUptime:
            TimeInterval
    ) -> MinimapSpeedSample? {

        recentSpeedSamples.min {
            abs(
                $0.sourceFrameUptime -
                sourceFrameUptime
            ) <
            abs(
                $1.sourceFrameUptime -
                sourceFrameUptime
            )
        }
    }

    // MARK: - Rolling FPS

    private func rollingFPS(
        completionTime:
            TimeInterval,
        times:
            inout [TimeInterval]
    ) -> Double {

        times.append(
            completionTime
        )

        let windowStart =
            completionTime -
            2.0

        times.removeAll {
            $0 < windowStart
        }

        guard let firstTime =
                times.first,
              let lastTime =
                times.last,
              times.count > 1,
              lastTime > firstTime else {

            return 0
        }

        return Double(
            times.count -
            1
        ) /
        (lastTime -
         firstTime)
    }

    // MARK: - Vision Speed OCR

    private func recognizeSpeed(in pixelBuffer: CVPixelBuffer) -> SpeedOCRResult {
        let reference = UserDefaults.standard.string(forKey: "guidance.hudProfile") == "reference-video2-v1"
        return MotorfestSpeedRecognizer.liveReading(pixelBuffer, reference: reference)
    }

    private func confirmedGuidanceSpeedUnit() -> String? {
        guard UserDefaults.standard.bool(forKey: "setup.speedUnitConfirmed"),
              let unit = UserDefaults.standard.string(forKey: "guidance.speedUnit") else { return nil }
        return ["km/h", "mph"].contains(unit) ? unit : nil
    }

    // MARK: - Generation

    private func isCurrentGeneration(
        _ expectedGeneration:
            Int
    ) -> Bool {

        stateLock.lock()

        let isCurrent =
            generation ==
            expectedGeneration

        stateLock.unlock()

        return isCurrent
    }

    private func shouldPublishMinimapResult(
        sequence:
            Int,
        generation expectedGeneration:
            Int
    ) -> Bool {

        stateLock.lock()

        let shouldPublish =
            generation ==
                expectedGeneration &&
            latestCompletedMinimapResultSequence ==
                sequence

        stateLock.unlock()

        return shouldPublish
    }
}

/// Optional private model. Absent or incompatible files leave geometric coaching intact.
nonisolated struct PracticeForecast: Decodable, Sendable {
    let version: Int
    let pixels: [[Int]]
    let motion: [String: [Double]]

    static func decode(_ data: Data) -> Self? {
        guard let model = try? JSONDecoder().decode(Self.self, from: data),
              model.version == 1, model.pixels.count == 256,
              model.pixels.allSatisfy({ $0.count == 3 && $0.allSatisfy { (0...100_000_000).contains($0) } })
        else { return nil }
        return model
    }

    static let shared: Self? = {
        guard let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let data = try? Data(contentsOf: folder.appendingPathComponent("Racing Trainer/PracticeModel.json")) else { return nil }
        return Self.decode(data)
    }()

    func forecast(mps: Double, curvature: Double) -> (slowing: Double, speeding: Double, bend: Double)? {
        guard (0...200).contains(mps), abs(curvature) <= 1 else { return nil }
        let bin = min(5, Int(mps / 10)) * 9 + max(-4, min(4, Int((curvature / 0.004).rounded(.toNearestOrEven)))) + 4
        guard let values = motion[String(bin)], values.count == 4, values[0] >= 20,
              (0...1).contains(values[1]), (0...1).contains(values[2]), abs(values[3]) <= 1 else { return nil }
        return (values[1], values[2], values[3])
    }

    /// Sample known line locations and adjacent pavement in the road worker.
    /// A veto affects only the experimental line overlay, never GPS.
    func supports(_ road: RoadLineObservation, pixels buffer: CVPixelBuffer) -> Bool? {
        guard road.hasCorridor, CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer), dx = max(1, w / 80)
        var lines = 0, pavement = 0, samples = 0
        for (l, r) in zip(road.left, road.right) where (0.44...0.77).contains(l.y) {
            let row = base.advanced(by: Int(l.y * Double(h)) * stride).assumingMemoryBound(to: UInt8.self)
            for (x, paint) in [(l.x,true),(r.x,true),(l.x * 0.8 + r.x * 0.2,false),(l.x * 0.2 + r.x * 0.8,false)] {
                guard (0.04...0.96).contains(x), l.y < 0.5 || !(0.31...0.69).contains(x) else { continue }
                let col = Int(x * Double(w))
                guard col >= dx, col + dx < w else { continue }
                let p = row + col * 4
                let red = Int(p[2]), green = Int(p[1]), blue = Int(p[0])
                let luma = (red + 2 * green + blue) / 4
                let chroma = max(red,green,blue) - min(red,green,blue)
                let contrast = abs(green - (Int(p[1 - dx * 4]) + Int(p[1 + dx * 4])) / 2)
                let cell = pixels[luma / 32 * 32 + min(3, chroma / 20) * 8 + min(7, contrast / 10)]
                let total = cell.reduce(0,+)
                guard total >= 20 else { continue }
                samples += 1
                if paint && cell[2] * 10 >= total { lines += 1 }
                if !paint && cell[1] > cell[0] { pavement += 1 }
            }
        }
        return samples >= 8 ? lines >= 2 && pavement >= 2 : nil
    }
}
