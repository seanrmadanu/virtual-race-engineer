import SwiftUI
import AppKit
import AVFoundation

// MARK: - Layout Preferences

/// Where the fitted video sits when the preview is taller than the feed.
/// Pinning it to the top leaves the spare space below for the HUD.
enum VideoPlacement: String, CaseIterable, Identifiable {
    case top
    case center
    case bottom

    static let storageKey = "video.placement"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .top: return "Top"
        case .center: return "Center"
        case .bottom: return "Bottom"
        }
    }

    var alignment: Alignment {
        switch self {
        case .top: return .top
        case .center: return .center
        case .bottom: return .bottom
        }
    }
}

/// Camera profile controls the image region searched for white road markings.
/// Whether the highlight shows at all is in the View menu.
enum PathRibbon: String, CaseIterable, Identifiable {
    case chase
    case cockpit

    static let storageKey = "hud.pathRibbonCamera"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chase: return "Chase Camera"
        case .cockpit: return "Cockpit Camera"
        }
    }

}

/// Visibility of every overlay, keyed in UserDefaults so the View menu,
/// the HUD and the preview all read the same switches.
enum OverlayVisibility {
    static let navigationCard = "view.navigationCard"
    static let sessionPanel = "view.sessionPanel"
    static let steeringWheel = "view.steeringWheel"
    static let speed = "view.speed"
    static let pathHighlight = "view.pathHighlight"
    static let analyzer = "preview.showsAnalyzerOverlay"
    static let hudRegions = "preview.showsHUDRegions"
    static let highlightItems = "view.highlightItems"
}

/// Coaching overlays that can be highlighted on screen. Each has its own
/// colour, used for the on-screen outline and the dot in the View menu.
/// The palette avoids the action colours (red, amber, green) and the cyan
/// player marker so a highlight is never mistaken for guidance.
enum OverlayItem: CaseIterable {
    case navigationCard
    case sessionPanel
    case steeringWheel
    case speed
    case pathHighlight

    var title: String {
        switch self {
        case .navigationCard: return "Navigation Card"
        case .sessionPanel: return "Session Timer"
        case .steeringWheel: return "Steering Wheel"
        case .speed: return "Speed"
        case .pathHighlight: return "Path Highlight"
        }
    }

    var nsColor: NSColor {
        switch self {
        case .navigationCard: return NSColor(srgbRed: 0.56, green: 0.66, blue: 1.00, alpha: 1) // periwinkle
        case .sessionPanel: return NSColor(srgbRed: 0.79, green: 0.64, blue: 1.00, alpha: 1)   // lilac
        case .steeringWheel: return NSColor(srgbRed: 0.37, green: 0.92, blue: 0.83, alpha: 1)  // teal
        case .speed: return NSColor(srgbRed: 1.00, green: 0.56, blue: 0.69, alpha: 1)          // rose
        case .pathHighlight: return NSColor(srgbRed: 0.85, green: 0.90, blue: 0.54, alpha: 1)  // chartreuse
        }
    }

    var color: Color { Color(nsColor: nsColor) }

    /// Coloured dot for the menu. Non-template so the menu keeps its colour.
    var menuDot: NSImage {
        let color = nsColor
        let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// Outline and name tag drawn around an overlay while Highlight Items is on.
private struct OverlayHighlight: ViewModifier {
    let item: OverlayItem
    let isOn: Bool
    var cornerRadius: CGFloat = 18
    var isCircle = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if isOn {
                    Group {
                        if isCircle {
                            Circle().strokeBorder(item.color, lineWidth: 2)
                        } else {
                            RoundedRectangle(cornerRadius: cornerRadius + 5, style: .continuous)
                                .strokeBorder(item.color, lineWidth: 2)
                        }
                    }
                    .padding(-5)
                    .shadow(color: item.color.opacity(0.6), radius: 6)
                }
            }
            .overlay(alignment: isCircle ? .top : .topLeading) {
                if isOn {
                    OverlayHighlightTag(item: item)
                        .fixedSize()
                        .offset(x: isCircle ? 0 : -5, y: -34)
                }
            }
    }
}

private struct OverlayHighlightTag: View {
    let item: OverlayItem

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(item.color)
                .frame(width: 8, height: 8)
            Text(item.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.82), in: Capsule())
        .overlay(Capsule().strokeBorder(item.color.opacity(0.7), lineWidth: 1))
    }
}

private extension View {
    func overlayHighlight(
        _ item: OverlayItem,
        _ isOn: Bool,
        cornerRadius: CGFloat = 18,
        isCircle: Bool = false
    ) -> some View {
        modifier(OverlayHighlight(item: item, isOn: isOn, cornerRadius: cornerRadius, isCircle: isCircle))
    }
}

/// One menu for every overlay, with a single Show All / Hide All at the top.
struct OverlayViewMenu<MenuLabel: View>: View {
    @AppStorage(OverlayVisibility.navigationCard) private var navigationCard = true
    @AppStorage(OverlayVisibility.sessionPanel) private var sessionPanel = true
    @AppStorage(OverlayVisibility.steeringWheel) private var steeringWheel = true
    @AppStorage(OverlayVisibility.speed) private var speed = true
    @AppStorage(OverlayVisibility.pathHighlight) private var pathHighlight = true
    @AppStorage(OverlayVisibility.analyzer) private var analyzer = false
    @AppStorage(OverlayVisibility.hudRegions) private var hudRegions = false
    @AppStorage(OverlayVisibility.highlightItems) private var highlightItems = false

    @ViewBuilder let label: () -> MenuLabel

    private var switches: [Binding<Bool>] {
        [$navigationCard, $sessionPanel, $steeringWheel, $speed,
         $pathHighlight, $analyzer, $hudRegions]
    }

    private var allVisible: Bool {
        switches.allSatisfy(\.wrappedValue)
    }

    var body: some View {
        Menu {
            Button(allVisible ? "Hide All" : "Show All") {
                let visible = !allVisible
                switches.forEach { $0.wrappedValue = visible }
            }

            Toggle("Highlight Items", isOn: $highlightItems)

            Divider()

            Section("Coaching") {
                itemToggle(.navigationCard, $navigationCard)
                itemToggle(.sessionPanel, $sessionPanel)
                itemToggle(.steeringWheel, $steeringWheel)
                itemToggle(.speed, $speed)
                itemToggle(.pathHighlight, $pathHighlight)
            }

            Section("Debug") {
                Toggle("Analyzer Overlay", isOn: $analyzer)
                Toggle("HUD Region Boxes", isOn: $hudRegions)
            }
        } label: {
            label()
        }
        .help("Show or Hide Overlays")
    }

    private func itemToggle(_ item: OverlayItem, _ isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Label {
                Text(item.title)
            } icon: {
                Image(nsImage: item.menuDot)
            }
            .labelStyle(.titleAndIcon)
        }
    }
}

/// Session-only state for the on-screen wheel editor.
@Observable
final class HUDLayoutEditor {
    static let shared = HUDLayoutEditor()

    var isAdjustingWheel = false
    /// Rotation shown while adjusting, to check a full turn stays on screen.
    var testRotation = 0.0
}

/// Stored wheel placement, as fractions of the preview: hub position
/// (x of width, y of height) and rim diameter (of height).
enum WheelPlacement {
    static let centerXKey = "hud.wheel.centerX"
    static let hubYKey = "hud.wheel.hubY"
    static let sizeKey = "hud.wheel.size"

    static let defaultCenterX = WheelArtworkLayout.centerX
    static let defaultSize = WheelArtworkLayout.diameter
    static let defaultHubY = WheelArtworkLayout.hubY

    static let sizeRange = 0.12...0.9
}

/// Video position and wheel adjustment, shared by the window toolbar and
/// the full-screen control row.
struct HUDLayoutMenu<MenuLabel: View>: View {
    @AppStorage(VideoPlacement.storageKey)
    private var placement = VideoPlacement.center

    @AppStorage(PathRibbon.storageKey)
    private var pathRibbon = PathRibbon.chase
    @AppStorage(TurnInRule.preferenceKey) private var turnNowFromMinimap = true

    @ViewBuilder let label: () -> MenuLabel

    var body: some View {
        let editor = HUDLayoutEditor.shared

        Menu {
            Picker("Video Position", selection: $placement) {
                ForEach(VideoPlacement.allCases) { placement in
                    Text(placement.title).tag(placement)
                }
            }
            .pickerStyle(.inline)

            Divider()

            Picker("Path Highlight Camera", selection: $pathRibbon) {
                ForEach(PathRibbon.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.inline)

            Divider()

            Toggle("Turn Now Cues (Experimental)", isOn: $turnNowFromMinimap)
            Divider()
            Button(editor.isAdjustingWheel ? "Finish Adjusting Wheel" : "Adjust Steering Wheel…") {
                editor.isAdjustingWheel.toggle()
                editor.testRotation = 0
            }
        } label: {
            label()
        }
        .help("Video Position and Steering Wheel Layout")
    }
}

// MARK: - Coach HUD

/// Full-preview coaching overlay: turn banner (top), session panel
/// (top right), steering wheel target (bottom center), speed (bottom
/// left). The wheel follows the same confirmed live cue as the navigation card.
struct TrainerCoachHUD: View {
    @ObservedObject var analyzer: FrameAnalyzer

    let containerSize: CGSize
    /// Where the video sits in the container. The wheel is clipped to it so
    /// nothing of the wheel shows in the letterbox strip.
    let videoRect: CGRect
    var isPaused = false

    @State private var sessionStart = Date()
    @StateObject private var traffic = TrafficMonitor()
    @AppStorage("coach.traffic") private var showTraffic = false
    @State private var practice = PracticeState()
    @State private var health = GuidanceHealth()
    @AppStorage("practice.health") private var showHealth = false
    @AppStorage("practice.goal") private var goal = "Off"
    @AppStorage("practice.observe") private var observe = false
    @AppStorage("practice.tune") private var tune = "Stock"
    @AppStorage("setup.carName") private var car = ""
    @AppStorage("setup.steeringRange") private var wheelRange = ""
    @State private var voice = TurnSpeaker()

    private func scaledDegrees(_ target: Double?) -> Double? {
        guard let target, let lock = Int(wheelRange), SetupChecklist.isValidSteeringAngle(lock) else { return target }
        let half = Double(lock) * 0.5
        let limit = min(180.0, half)
        return max(-limit, min(limit, target * Double(lock) / 540.0))
    }
    @AppStorage("coach.voiceMuted") private var voiceMuted = true
    @AppStorage("coach.voiceVolume") private var voiceVolume = 0.7
    @AppStorage("coach.routeWarnings") private var routeWarnings = false
    @AppStorage("coach.voiceBends") private var voiceBends = true

    @AppStorage(WheelPlacement.centerXKey) private var wheelCenterX = WheelPlacement.defaultCenterX
    @AppStorage(WheelPlacement.hubYKey) private var wheelHubY = WheelPlacement.defaultHubY
    @AppStorage(WheelPlacement.sizeKey) private var wheelSize = WheelPlacement.defaultSize
    @AppStorage(PathRibbon.storageKey) private var pathRibbon = PathRibbon.chase
    @AppStorage(OverlayVisibility.navigationCard) private var showsNavigationCard = true
    @AppStorage(OverlayVisibility.sessionPanel) private var showsSessionPanel = true
    @AppStorage(OverlayVisibility.steeringWheel) private var showsSteeringWheel = true
    @AppStorage(OverlayVisibility.speed) private var showsSpeed = true
    @AppStorage(OverlayVisibility.pathHighlight) private var showsPathHighlight = true
    @AppStorage(OverlayVisibility.highlightItems) private var highlightsItems = false

    /// Layout is authored against a 1440×810 canvas and scaled to the preview.
    static let referenceSize = CGSize(width: 1440, height: 810)
    static let bannerTopInset: CGFloat = 36
    static let bannerHeight: CGFloat = 80

    static func layoutScale(for size: CGSize) -> CGFloat {
        let scale = min(
            size.width / referenceSize.width,
            size.height / referenceSize.height
        )
        return min(max(scale, 0.45), 1.4)
    }

    /// Y coordinate just below the turn banner, for stacking extra badges.
    static func bannerBottom(for size: CGSize) -> CGFloat {
        (bannerTopInset + bannerHeight) * layoutScale(for: size)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.10)) { context in
            content(
                currentUptime: ProcessInfo.processInfo.systemUptime,
                now: context.date
            )
            .onChange(of: context.date, initial: true) { _, _ in
                traffic.tick(analyzer, enabled: showTraffic && !isPaused && showsNavigationCard,
                             cockpit: pathRibbon == .cockpit, now: ProcessInfo.processInfo.systemUptime)
                if showHealth {
                    health.sample(analyzer, at: ProcessInfo.processInfo.systemUptime, paused: isPaused)
                }
                if !isPaused && (goal != "Off" || observe) {
                    practice.update(analyzer, car: car, tune: tune, observe: observe,
                                    goal: goal, now: ProcessInfo.processInfo.systemUptime)
                } else if practice.session >= 0 { practice = PracticeState() }
                let enabled = !voiceMuted && !isPaused && showsNavigationCard && voiceVolume > 0
                voice.tick(analyzer.turnGuidance, volume: enabled ? voiceVolume : 0, bends: voiceBends, routeWarnings: routeWarnings)
            }
            .onChange(of: voiceMuted || isPaused || !showsNavigationCard || voiceVolume <= 0) { _, disabled in
                if disabled { voice.stop() }
            }
            .onChange(of: pathRibbon) { _, _ in analyzer.reset() }
            .onChange(of: showHealth) { _, _ in health = GuidanceHealth() }
            .onDisappear { voice.stop(); traffic.stop(analyzer) }
        }
    }

    @ViewBuilder
    private func content(currentUptime: TimeInterval, now: Date) -> some View {
        let liveTurn = analyzer.turnGuidance
        let guidanceTime = GuidanceDisplayClock.time(now: currentUptime, guidance: liveTurn, isPaused: isPaused)
        let turnIsFresh = liveTurn.isFresh(at: guidanceTime)
        let advisory = showTraffic && !isPaused ? traffic.advisory(analyzer, at: currentUptime) : nil
        let trafficError = showTraffic && traffic.unavailable && !isPaused
        let scale = Self.layoutScale(for: containerSize)
        let width = containerSize.width
        let height = containerSize.height
        let editor = HUDLayoutEditor.shared
        let wheelDiameter = videoRect.height * wheelSize
        let wheelHub = CGPoint(x: videoRect.minX + videoRect.width * wheelCenterX, y: videoRect.minY + videoRect.height * wheelHubY)

        ZStack {
            if showsPathHighlight {
                RoadLineOverlay(observation: analyzer.roadDisplay, time: currentUptime, videoRect: videoRect,
                                camera: RoadCameraMode(rawValue: pathRibbon.rawValue) ?? .chase, isPaused: isPaused)
                .mask(alignment: .topLeading) {
                    Rectangle()
                        .frame(width: videoRect.width, height: videoRect.height)
                        .offset(x: videoRect.minX, y: videoRect.minY)
                }
                .allowsHitTesting(false)
            }

            if showsSteeringWheel || editor.isAdjustingWheel {
                SteeringWheelTargetView(
                    targetDegrees: scaledDegrees(SteeringWheelTarget.degrees(
                        turn: liveTurn, at: guidanceTime)),
                    sourceSessionID: liveTurn.sourceSessionID,
                    accent: turnIsFresh && liveTurn.cue.stage != .unavailable ? HUDPalette.amber : HUDPalette.inactive,
                    diameter: wheelDiameter,
                    rotationOverride: editor.isAdjustingWheel ? editor.testRotation : nil
                )
                .id(liveTurn.sourceSessionID)
                .overlay {
                    if highlightsItems {
                        Color.clear
                            .frame(width: wheelDiameter * 1.12, height: wheelDiameter * 1.12)
                            .overlayHighlight(.steeringWheel, true, isCircle: true)
                    }
                }
                .position(wheelHub)
                .frame(width: width, height: height)
                .mask(alignment: .topLeading) {
                    Rectangle()
                        .frame(width: videoRect.width, height: videoRect.height)
                        .offset(x: videoRect.minX, y: videoRect.minY)
                }
                .allowsHitTesting(false)
            }

            let mayCoach = !isPaused && practice.session == liveTurn.sourceSessionID
                && liveTurn.cue.waitingFor != .routeBehind && analyzer.roadLines.isFresh(at: currentUptime)
                && (turnIsFresh || practice.centerOnly)
            if advisory == nil && mayCoach && showsPathHighlight && goal != "Off" && !practice.line.isEmpty {
                Path { path in
                    for (index, point) in practice.line.enumerated() {
                        let p = CGPoint(x: videoRect.minX + videoRect.width * point.x,
                                        y: videoRect.minY + videoRect.height * point.y)
                        if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
                    }
                }
                .stroke(practice.centerOnly ? Color.white.opacity(0.8) : Color.mint, style: StrokeStyle(lineWidth: 5 * scale, lineCap: .round, dash: [12, 8]))
                .mask { Rectangle().frame(width: videoRect.width, height: videoRect.height)
                        .position(x: videoRect.midX, y: videoRect.midY) }
                .allowsHitTesting(false)
            }

            if showsNavigationCard {
                VStack(spacing: 5) {
                    if let advisory {
                        Text(advisory).font(.headline).foregroundStyle(HUDPalette.amber)
                    } else if mayCoach && goal != "Off", let hint = practice.hint {
                        Text(hint).font(.headline)
                    }
                    if trafficError { Text("Traffic detection unavailable").font(.caption) }
                    if observe && !practice.status.isEmpty { Text(practice.status).font(.caption.monospacedDigit()) }
                }
                .foregroundStyle(.white)
                .background { if trafficError || advisory != nil || (mayCoach && practice.hint != nil) || !practice.status.isEmpty {
                    RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.82)).padding(-7)
                } }
                .scaleEffect(scale, anchor: .top)
                .padding(.top, Self.bannerBottom(for: containerSize) + 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(false)
                NavigationCardView(turnCue: turnIsFresh ? liveTurn.cue : nil,
                    waitingDetail: liveTurn.waitingMessage(at: guidanceTime), isPaused: isPaused)
                    .fixedSize()
                    .overlayHighlight(.navigationCard, highlightsItems)
                    .scaleEffect(scale, anchor: .top)
                    .padding(.top, Self.bannerTopInset * scale)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .allowsHitTesting(false)
            }

            if showsSessionPanel {
                SessionPanelView(elapsed: now.timeIntervalSince(sessionStart), health: showHealth ? health.summary : nil)
                .fixedSize()
                .overlayHighlight(.sessionPanel, highlightsItems, cornerRadius: 24)
                .scaleEffect(scale, anchor: .topTrailing)
                .padding(.top, Self.bannerTopInset * scale)
                .padding(.trailing, 34 * scale)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .allowsHitTesting(false)
            }

            if showsSpeed {
                SpeedCardView(points: analyzer.speedTrace, unit: analyzer.detectedSpeedUnit,
                              now: isPaused ? (analyzer.speedTrace.last?.time ?? currentUptime) : currentUptime)
                    .fixedSize()
                    .overlayHighlight(.speed, highlightsItems)
                    .scaleEffect(videoRect.width / 1440)
                    .position(x: videoRect.minX + videoRect.width * 0.737,
                              y: videoRect.minY + videoRect.height * 0.88)
                    .allowsHitTesting(false)
            }

            if editor.isAdjustingWheel {
                WheelAdjustOverlay(
                    containerSize: containerSize,
                    videoRect: videoRect,
                    centerX: $wheelCenterX,
                    hubY: $wheelHubY,
                    size: $wheelSize
                )
            }
        }
        .frame(width: width, height: height)
    }

}

// MARK: - Palette

private enum HUDPalette {
    static let panel = Color(red: 0.075, green: 0.075, blue: 0.08).opacity(0.90)
    static let tile = Color(white: 0.13)
    static let stroke = Color.white.opacity(0.09)
    static let label = Color.white.opacity(0.66)
    static let faint = Color.white.opacity(0.55)
    static let track = Color.white.opacity(0.10)
    static let amber = Color(red: 0.98, green: 0.66, blue: 0.10)
    static let green = Color(red: 0.24, green: 0.84, blue: 0.40)
    static let red = Color(red: 1.00, green: 0.30, blue: 0.25)
    static let blue = Color(red: 0.30, green: 0.62, blue: 1.00)
    static let cyan = Color(red: 0.25, green: 0.78, blue: 1.00)
    static let inactive = Color.white.opacity(0.35)

    static func status(_ state: MinimapCoachState) -> Color {
        switch state {
        case .ready: return green
        case .noWaypoint: return .orange
        case .routeUncertain, .stale: return amber
        case .analyzing: return blue
        case .minimapUnavailable: return inactive
        }
    }


}

private extension Font {
    static func hudLabel(_ size: CGFloat = 12) -> Font {
        .system(size: size, weight: .medium, design: .monospaced)
    }
}

private struct HUDPanelBackground: ViewModifier {
    var cornerRadius: CGFloat = 22

    func body(content: Content) -> some View {
        content
            .background(HUDPalette.panel, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(HUDPalette.stroke, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
    }
}

private extension View {
    func hudPanel(cornerRadius: CGFloat = 22) -> some View {
        modifier(HUDPanelBackground(cornerRadius: cornerRadius))
    }
}

// MARK: - Navigation Card

/// One instruction from the same fresh cue that drives the steering target.
/// Preview and heads-up share wording; their internal distinction stays in review.
private struct NavigationCardView: View {
    let turnCue: TurnGuidanceSample?
    let waitingDetail: String?
    var isPaused = false

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var instruction: String { turnCue?.instruction ?? "Guidance unavailable" }
    private var isAvailable: Bool { turnCue.map { $0.stage != .unavailable } ?? false }
    private var isTurnNow: Bool { turnCue?.stage == .turnNow }
    private var needsRoute: Bool { turnCue?.waitingFor == .routeBehind }
    private var highlighted: Bool { isTurnNow || needsRoute }
    private var symbol: String {
        if needsRoute { return "exclamationmark.triangle.fill" }
        guard let turnCue, isAvailable else { return "ellipsis" }
        switch turnCue.advanceDirection ?? turnCue.primaryDirection {
        case "straight": return "arrow.up"
        case "left": return "arrow.turn.up.left"
        case "right": return "arrow.turn.up.right"
        default: return "ellipsis"
        }
    }
    private var foreground: Color {
        highlighted ? HUDPalette.amber : Color.white.opacity(isAvailable ? 1 : 0.75)
    }

    var body: some View {
        HStack(spacing: 18) {
            Image(systemName: symbol)
                .font(.system(size: 36, weight: .semibold))
                .frame(width: 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(instruction)
                    .font(.system(size: 28, weight: highlighted ? .bold : .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let upcoming = turnCue?.detail {
                    Text(upcoming)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(HUDPalette.label)
                } else if !isAvailable, let waitingDetail {
                    Text(waitingDetail)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(HUDPalette.label)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if isPaused {
                Label("Paused", systemImage: "pause.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HUDPalette.label)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(HUDPalette.tile, in: Capsule())
                    .fixedSize()
            }
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 22)
        .frame(width: 440, height: TrainerCoachHUD.bannerHeight)
        .background(reduceTransparency ? Color(white: 0.08) : HUDPalette.panel)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(highlighted ? HUDPalette.amber : HUDPalette.stroke,
                              lineWidth: highlighted ? 2 : 1)
        }
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
        .accessibilityElement(children: .combine)
    }
}

// Road highlights come from RoadLineDetector in input-frame coordinates.
// No minimap-to-ground projection is used.

// MARK: - Session Timer

/// Session information is separate from turn guidance. The removed Upcoming
/// list used a different bend selector and could contradict the navigation card.
private struct SessionPanelView: View {
    let elapsed: TimeInterval
    let health: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            HStack(spacing: 10) {
            Text("Session")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(HUDPalette.label)
            Text(Self.format(elapsed))
                .font(.system(size: 17, weight: .medium, design: .monospaced))
                .foregroundStyle(.white)
                .monospacedDigit()
            }
            if let health {
                Text(health).font(.caption.monospacedDigit()).foregroundStyle(.white)
                    .multilineTextAlignment(.trailing)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .hudPanel(cornerRadius: 16)
        .accessibilityElement(children: .combine)
    }

    private static func format(_ interval: TimeInterval) -> String {
        let total = max(interval, 0)
        let minutes = Int(total) / 60
        let seconds = Int(total) % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

// MARK: - Speed Card

@MainActor private final class TurnSpeaker {
    private let synth = AVSpeechSynthesizer()
    private var gate = SpokenTurnGate()
    private var session: Int?
    private var expiration: Task<Void, Never>?
    func stop() {
        expiration?.cancel()
        expiration = nil
        if synth.isSpeaking || synth.isPaused { synth.stopSpeaking(at: .immediate) }
    }
    func tick(_ snapshot: LiveTurnGuidanceSnapshot, volume: Double, bends: Bool, routeWarnings: Bool) {
        if session != snapshot.sourceSessionID { stop(); session = snapshot.sourceSessionID }
        guard volume > 0 else { stop(); return }
        let result = gate.update(snapshot, at: ProcessInfo.processInfo.systemUptime, includeBends: bends, includeRouteWarnings: routeWarnings)
        guard result.active else { stop(); return }
        if result.phrase != nil { stop() }
        guard result.phrase != nil || expiration != nil else { return }
        expiration?.cancel()
        let deadline = min(snapshot.expiresAt, snapshot.cue.validUntil ?? snapshot.expiresAt,
                           min(snapshot.sourceFrameUptime, snapshot.cue.evidenceCapturedAt ?? snapshot.sourceFrameUptime) + CoachSafetyPolicy.maximumRouteAge)
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { stop(); return }
        expiration = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(remaining * 1e9)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.stop()
        }
        guard let phrase = result.phrase else { return }
        let utterance = AVSpeechUtterance(string: phrase)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        utterance.volume = Float(min(1,volume))
        synth.speak(utterance)
    }
}

private struct SpeedCardView: View {
    let points: [(time: Double, value: Int)]
    let unit: String?
    let now: Double
    var body: some View {
        let samples = points.filter { now >= $0.time && now - $0.time <= 6 }
        let speed = samples.last.flatMap { now - $0.time <= 0.30 ? $0.value : nil }
        VStack(spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(speed.map(String.init) ?? "–")
                    .font(.system(size: 38, weight: .semibold).monospacedDigit())
                Text(unit?.uppercased() ?? "—").font(.hudLabel(12)).foregroundStyle(.secondary)
            }.foregroundStyle(.white)
            Canvas { context, size in
                let values = samples.map { Double($0.value) }
                let low = max(0, (values.min() ?? 0) - 5)
                let span = max(30, (values.max() ?? 0) + 5 - low)
                var path = Path()
                var previous = -Double.infinity
                for sample in samples {
                    let point = CGPoint(x: size.width * (1 - (now - sample.time) / 6),
                                        y: size.height * (1 - (Double(sample.value) - low) / span))
                    if sample.time - previous > 0.3 { path.move(to: point) }
                    else { path.addLine(to: point) }
                    previous = sample.time
                }
                context.stroke(path, with: .color(.mint), lineWidth: 2.5)
            }.frame(width: 132, height: 35)
            .accessibilityLabel("Speed over six seconds")
        }
        .padding(14)
        .hudPanel(cornerRadius: 18)
    }
}

// MARK: - Wheel Editor

/// Drag the wheel to move it, drag the handle (or pinch) to resize it, and
/// spin the test slider to check a full turn stays on screen. Values are
/// stored as fractions of the preview so they survive window resizes.
private struct WheelAdjustOverlay: View {
    let containerSize: CGSize
    let videoRect: CGRect
    @Binding var centerX: Double
    @Binding var hubY: Double
    @Binding var size: Double

    @State private var dragStart: (x: Double, y: Double)?
    @State private var pinchStart: Double?

    private var width: CGFloat { videoRect.width }
    private var height: CGFloat { videoRect.height }

    var body: some View {
        @Bindable var editor = HUDLayoutEditor.shared
        let hub = CGPoint(x: videoRect.minX + width * centerX, y: videoRect.minY + height * hubY)
        let turnRadius = height * size * SteeringWheelShape.turningRadius
        // The bottom of the wheel is meant to run off the video; only the
        // sides and top would look chopped mid-turn.
        let fits = hub.x - turnRadius >= videoRect.minX
            && hub.x + turnRadius <= videoRect.maxX
            && hub.y - turnRadius >= videoRect.minY
        let outline = fits ? Color.white : HUDPalette.red

        ZStack {
            // Area swept by the wheel at any rotation.
            Circle()
                .strokeBorder(outline, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                .background(Circle().fill(Color.white.opacity(0.06)))
                .frame(width: turnRadius * 2, height: turnRadius * 2)
                .contentShape(Circle())
                .position(hub)
                .gesture(moveGesture)
                .simultaneousGesture(pinchGesture)

            // Resize handle on the right of the swept circle.
            Circle()
                .fill(Color.white)
                .overlay(Circle().strokeBorder(Color.black.opacity(0.4), lineWidth: 1))
                .frame(width: 16, height: 16)
                .position(x: hub.x + turnRadius, y: hub.y)
                .gesture(resizeGesture(hub: hub))
                .help("Drag to resize the wheel")

            panel(editor: $editor, fits: fits)
                .padding(.leading, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(width: width, height: height)
        .coordinateSpace(.named(Self.space))
    }

    private var moveGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                let start = dragStart ?? (centerX, hubY)
                dragStart = start
                centerX = clamp(start.x + value.translation.width / width, 0...1)
                hubY = clamp(start.y + value.translation.height / height, 0...1)
            }
            .onEnded { _ in dragStart = nil }
    }

    private var pinchGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let start = pinchStart ?? size
                pinchStart = start
                size = clamp(start * value.magnification, WheelPlacement.sizeRange)
            }
            .onEnded { _ in pinchStart = nil }
    }

    private func resizeGesture(hub: CGPoint) -> some Gesture {
        DragGesture(coordinateSpace: .named(WheelAdjustOverlay.space))
            .onChanged { value in
                let radius = hypot(value.location.x - hub.x, value.location.y - hub.y)
                size = clamp(radius / SteeringWheelShape.turningRadius / height, WheelPlacement.sizeRange)
            }
    }

    static let space = "wheelAdjust"

    private func panel(editor: Bindable<HUDLayoutEditor>, fits: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Adjust Steering Wheel")
                .font(.system(size: 14, weight: .semibold))
            Text("Drag the wheel to move it. Drag the white handle or pinch to resize.")
                .font(.system(size: 12))
                .foregroundStyle(HUDPalette.label)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Text("Test turn")
                    .font(.system(size: 12))
                Slider(value: editor.testRotation, in: -360...360)
                Text("\(Int(editor.wrappedValue.testRotation))°")
                    .font(.hudLabel(12))
                    .frame(width: 44, alignment: .trailing)
            }

            Text(String(format: "X %.3f · Y %.3f · SIZE %.3f", centerX, hubY, size))
                .font(.hudLabel(12))
                .foregroundStyle(HUDPalette.label)
                .textSelection(.enabled)

            if !fits {
                Label("The wheel's side or top leaves the video when it turns.", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HUDPalette.red)
            }

            HStack {
                Button("Reset") {
                    centerX = WheelPlacement.defaultCenterX
                    hubY = WheelPlacement.defaultHubY
                    size = WheelPlacement.defaultSize
                    editor.wrappedValue.testRotation = 0
                }
                Spacer()
                Button("Done") {
                    editor.wrappedValue.isAdjustingWheel = false
                    editor.wrappedValue.testRotation = 0
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .foregroundStyle(.white)
        .padding(16)
        .frame(width: 320)
        .hudPanel(cornerRadius: 16)
        .environment(\.colorScheme, .dark)
    }

    private func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
