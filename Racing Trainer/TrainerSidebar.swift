import SwiftUI
import UniformTypeIdentifiers

/// Practice controls do not subscribe to the analyzer's high-frequency updates.
/// Expensive diagnostics are constructed only when their separate sheet opens.
struct TrainerSidebar: View {
    @AppStorage("coach.traffic") private var traffic = false
    @AppStorage("coach.voiceMuted") private var voiceMuted = true
    @AppStorage("coach.voiceVolume") private var voiceVolume = 0.7
    @AppStorage("coach.routeWarnings") private var routeWarnings = false
    @AppStorage("coach.voiceBends") private var voiceBends = true
    @AppStorage("practice.tune") private var tune = "Stock"
    @AppStorage("practice.observe") private var observe = false
    @AppStorage("practice.goal") private var goal = "Off"
    @AppStorage("setup.carName") private var car = ""
    @AppStorage("practice.health") private var health = false
    @State private var draft = ""
    @State private var modelMessage = ""
    #if !WHEEL_CHECKS
    private func installModel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            do {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                guard let data = try file.read(upToCount: 262145), data.count <= 262144,
                      PracticeForecast.decode(data) != nil else {
                    modelMessage = "Choose a compatible PracticeModel.json."
                    return
                }
                let root = try FileManager.default.url(for: .applicationSupportDirectory,
                    in: .userDomainMask, appropriateFor: nil, create: true)
                let folder = root.appendingPathComponent("Racing Trainer", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: folder.appendingPathComponent("PracticeModel.json"), options: .atomic)
                modelMessage = "Model installed. Restart Racing Trainer to use it."
            } catch { modelMessage = error.localizedDescription }
        }
    }
    #endif
    @Binding var gameVolume: Double
    @Binding var gameMuted: Bool
    let gameAudioAvailable: Bool
    let gameAudioStatus: String
    var onReviewTurns: () -> Void
    var onReviewTechnique: () -> Void
    var onDiagnostics: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 10) {
                Label("Practice", systemImage: "steeringwheel").font(.title2.weight(.semibold))
                Text("Watch the top bar for the next bend. Wait for the turn cue before steering.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("The wheel illustrates direction. It is not a calibrated steering angle.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Traffic alerts (experimental)", isOn: $traffic)
            if traffic {
                Text("Estimates closing traffic ahead. Side hints stay inside the current lane. Blind spots are outside the camera view.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            DisclosureGroup("Vehicle coaching") {
                VStack(alignment: .leading, spacing: 10) {
                    Text(car.isEmpty ? "Choose a car in Setup to save calibration." : car + " · " + tune)
                    TextField("Tune name", text: $draft)
                        .onAppear { draft = tune }
                    Button("Use tune") {
                        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        tune = name.isEmpty ? "Stock" : name
                        draft = tune
                    }.disabled(car.isEmpty)
                    Toggle("Observe speed changes", isOn: $observe).disabled(car.isEmpty)
                    Toggle("Guidance stats in session panel", isOn: $health)
                    if health {
                        Text("Gaps count half a second or more without a route cue while moving. Map p95 shows processing time for the slower frames.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("Focus", selection: $goal) {
                        ForEach(["Off", "Line", "Pace", "Balanced"], id: \.self) { Text($0) }
                    }
                    #if !WHEEL_CHECKS
                    Button("Import practice model…", action: installModel)
                    if !modelMessage.isEmpty { Text(modelMessage).font(.caption) }
                    #endif
                    Text("Experimental estimates from gameplay. Confirm units in Setup. No pedal or tire sensors.")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(.top, 8)
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Text("Review Your Driving").font(.headline)
                Button(action: onReviewTurns) {
                    Label("Turns & Timing", systemImage: "arrow.triangle.turn.up.right.diamond")
                }
                Button(action: onReviewTechnique) {
                    Label("Corner Technique", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
                Text("Review approach, entry, in-bend and exit estimates in recorded video.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.bordered).controlSize(.large)
            Divider()
            AudioChannelRow(title: "Game Audio", statusText: gameAudioStatus,
                            volume: $gameVolume, isMuted: $gameMuted, controlsEnabled: gameAudioAvailable)
            Divider()
            AudioChannelRow(title: "Coach Voice", statusText: voiceMuted ? "Muted" : "Local turn guidance",
                            volume: $voiceVolume, isMuted: $voiceMuted, controlsEnabled: true)
            Toggle("Speak off-route warnings", isOn: $routeWarnings)
                .disabled(voiceMuted)
            Toggle("Include gentle bends", isOn: $voiceBends)
                .disabled(voiceMuted)
            Divider()
            Button("Input Diagnostics…", systemImage: "wrench.and.screwdriver", action: onDiagnostics)
                .controlSize(.large)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

// MARK: - Audio Channel

struct AudioChannelRow: View {
    let title:
        String

    let statusText:
        String

    @Binding var volume:
        Double

    @Binding var isMuted:
        Bool

    let controlsEnabled:
        Bool

    var body: some View {
        VStack(
            alignment: .leading,
            spacing: 8
        ) {
            Text(title)
                .font(
                    .system(
                        size: 14,
                        weight: .semibold
                    )
                )

            Text(statusText)
                .font(.caption)
                .foregroundStyle(
                    controlsEnabled
                    ? .secondary
                    : .tertiary
                )
                .lineLimit(2)

            HStack(spacing: 10) {
                Button {
                    isMuted.toggle()
                } label: {
                    Image(
                        systemName:
                            isMuted
                            ? "speaker.slash.fill"
                            : "speaker.wave.2.fill"
                    )
                    .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isMuted ? "Unmute \(title)" : "Mute \(title)")
                .disabled(
                    !controlsEnabled
                )
                .help(
                    isMuted
                    ? "Unmute \(title)"
                    : "Mute \(title)"
                )

                Slider(
                    value:
                        $volume,
                    in:
                        0...1
                )
                .accessibilityLabel("\(title) volume")
                .disabled(
                    isMuted ||
                    !controlsEnabled
                )

                Text(
                    "\(Int(volume * 100))%"
                )
                .font(
                    .system(
                        size: 12,
                        design: .monospaced
                    )
                )
                .foregroundStyle(
                    .secondary
                )
                .frame(
                    width: 38,
                    alignment: .trailing
                )
            }
        }
    }
}
