import SwiftUI
import AVFoundation

struct ContentView: View {
    @ObservedObject var manager: CameraManager
    let sync: NetworkSync

    var body: some View {
        NavigationSplitView {
            SidebarView(manager: manager)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 280)
        } detail: {
            DetailView(manager: manager, sync: sync)
        }
        .alert("Recording Error", isPresented: Binding(
            get: { manager.recordingError != nil },
            set: { if !$0 { manager.recordingError = nil } }
        )) {
            Button("OK") { manager.recordingError = nil }
        } message: {
            Text(manager.recordingError ?? "")
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @ObservedObject var manager: CameraManager

    var body: some View {
        List {
            Section("Cameras") {
                ForEach(manager.cameras) { cam in
                    CameraRow(
                        camera: cam,
                        selected: manager.selectedIDs.contains(cam.id),
                        disabled: manager.isRecording
                    ) { manager.toggle(cam) }
                }

                if manager.cameras.isEmpty {
                    Text("No cameras found")
                        .foregroundColor(.secondary)
                        .font(.caption)
                }
            }
        }
        .listStyle(.sidebar)
        .toolbar {
            ToolbarItem {
                Button { manager.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh camera list")
            }
        }
    }
}

struct CameraRow: View {
    let camera: CameraDevice
    let selected: Bool
    let disabled: Bool
    let action: () -> Void

    var statusColor: Color {
        if camera.isSuspended { return .orange }
        if !camera.isConnected { return .red }
        return selected ? .accentColor : .secondary
    }

    var statusIcon: String {
        if !camera.isConnected { return "exclamationmark.circle" }
        if camera.isSuspended  { return "pause.circle" }
        return selected ? "checkmark.circle.fill" : "circle"
    }

    var statusLabel: String? {
        if !camera.isConnected { return "disconnected" }
        if camera.isSuspended  { return "in use" }
        return nil
    }

    var body: some View {
        Button(action: action) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(camera.name)
                        .fontWeight(selected ? .semibold : .regular)
                    if let status = statusLabel {
                        Text(status)
                            .font(.caption2)
                            .foregroundColor(.orange)
                    } else if let mic = camera.mic {
                        Label(mic.localizedName, systemImage: "mic.fill")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .help("Sound is recorded from this camera's microphone")
                    } else {
                        Text(camera.id)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            } icon: {
                Image(systemName: statusIcon)
                    .foregroundColor(statusColor)
                    .font(.title3)
            }
        }
        .buttonStyle(.plain)
        .opacity(disabled ? 0.5 : 1)
        .disabled(disabled || !camera.isConnected)
    }
}

// MARK: - Detail

struct DetailView: View {
    @ObservedObject var manager: CameraManager
    let sync: NetworkSync

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if manager.selectedIDs.isEmpty {
                    EmptyStateView()
                } else {
                    PreviewGrid(manager: manager)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            BottomBar(manager: manager, sync: sync)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .background(Color(NSColor.underPageBackgroundColor))
    }
}

struct EmptyStateView: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "camera.on.rectangle.fill")
                .font(.system(size: 52))
                .foregroundColor(.secondary)
            Text("No cameras selected")
                .font(.title3)
                .foregroundColor(.secondary)
            Text("Select cameras from the sidebar to see live previews.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}

// MARK: - Preview grid

struct PreviewGrid: View {
    @ObservedObject var manager: CameraManager

    private let spacing: CGFloat = 8

    /// Width / height of each selected camera's card, after rotation.
    private var aspects: [CGFloat] {
        manager.selected.map { cam in
            guard let recorder = manager.recorders[cam.id] else { return 16 / 9 }
            let aspect = recorder.settings.mode.aspect
            return recorder.rotation % 180 == 0 ? aspect : 1 / aspect
        }
    }

    /// Picks the column count (up to 4 when every video is vertical, else 3) that
    /// shows the videos as large as possible in `size`, and the card height cap
    /// that keeps every row visible.
    private func layout(in size: CGSize) -> (columns: Int, maxCardHeight: CGFloat) {
        let aspects = self.aspects
        let n = aspects.count
        guard n > 0 else { return (1, 0) }
        let maxColumns = aspects.allSatisfy { $0 < 1 } ? 4 : 3

        var best = (columns: 1, maxCardHeight: CGFloat(0), area: CGFloat(-1))
        for cols in 1...min(maxColumns, n) {
            let rows = (n + cols - 1) / cols
            let cellW = (size.width - spacing * CGFloat(cols + 1)) / CGFloat(cols)
            let cellH = (size.height - spacing * CGFloat(rows + 1)) / CGFloat(rows)
            guard cellW > 0, cellH > 0 else { continue }
            // Total on-screen video area: each card fits its cell at its own aspect ratio.
            let area = aspects.reduce(CGFloat(0)) { sum, aspect in
                let h = min(cellH, cellW / aspect)
                return sum + h * h * aspect
            }
            if area > best.area { best = (cols, cellH, area) }
        }
        return (best.columns, max(0, best.maxCardHeight))
    }

    var body: some View {
        GeometryReader { geo in
            let layout = layout(in: geo.size)
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing),
                                         count: layout.columns),
                          spacing: spacing) {
                    ForEach(manager.selected) { cam in
                        if let recorder = manager.recorders[cam.id] {
                            PreviewCard(camera: cam, recorder: recorder,
                                        maxHeight: layout.maxCardHeight,
                                        canEdit: !manager.isRecording,
                                        rotate: { manager.rotate(cam) },
                                        update: { manager.updateSettings(cam, $0) })
                        }
                    }
                }
                .padding(spacing)
            }
        }
    }
}

struct PreviewCard: View {
    let camera: CameraDevice
    @ObservedObject var recorder: CameraRecorder
    /// Height cap so the card fits in the window; width follows from the aspect ratio.
    let maxHeight: CGFloat
    /// Rotation and capture settings can't change while recording.
    let canEdit: Bool
    let rotate: () -> Void
    let update: ((inout CameraSettings) -> Void) -> Void

    @State private var showSettings = false

    private var aspect: CGFloat {
        let aspect = recorder.settings.mode.aspect
        return recorder.rotation % 180 == 0 ? aspect : 1 / aspect
    }

    private var formatLabel: String {
        let s = recorder.settings
        return "\(s.mode.width)×\(s.mode.height) · \(fpsLabel(s.fps))"
    }

    private var micHelp: String {
        if recorder.hasAudio { return "Recording sound from \(camera.mic?.localizedName ?? "camera microphone")" }
        return recorder.audioNote ?? "This camera has no microphone — video only"
    }

    var body: some View {
        // Labels are overlays so they're laid out against the card itself,
        // not the (possibly wider) grid cell around a portrait card.
        CameraPreviewView(recorder: recorder, rotation: recorder.rotation)
            .aspectRatio(aspect, contentMode: .fit)
            .frame(maxHeight: maxHeight)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(recorder.isRecording ? Color.red : Color.clear, lineWidth: 2)
            )
            .overlay(alignment: .bottomLeading) {
                // Name + recording dot + mic status
                HStack(spacing: 5) {
                    if recorder.isRecording {
                        Circle()
                            .fill(.red)
                            .frame(width: 7, height: 7)
                    }
                    Text(camera.name)
                        .font(.caption)
                        .foregroundColor(.white)
                        .lineLimit(1)
                    Image(systemName: recorder.hasAudio ? "mic.fill" : "mic.slash")
                        .font(.caption)
                        .foregroundColor(recorder.hasAudio ? .white : .white.opacity(0.5))
                        .help(micHelp)
                    Text(formatLabel)
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundColor(.white.opacity(0.7))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(8)
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 6) {
                    Button(action: rotate) {
                        CardButtonLabel(title: recorder.rotation == 0 ? "Rotate" : "\(recorder.rotation)°",
                                        systemImage: "rotate.right")
                    }
                    .help("Rotate this camera's video 90° clockwise")

                    Button { showSettings.toggle() } label: {
                        CardButtonLabel(title: "Settings", systemImage: "slider.horizontal.3")
                    }
                    .help("Resolution, frame rate, codec, focus, exposure and white balance")
                    .popover(isPresented: $showSettings, arrowEdge: .bottom) {
                        CameraSettingsView(recorder: recorder, update: update)
                    }
                }
                .buttonStyle(.plain)
                .disabled(!canEdit)
                .opacity(canEdit ? 1 : 0.5)
                .padding(8)
            }
            .overlay(alignment: .topTrailing) {
                if let err = recorder.errorMessage {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.yellow)
                        .help(err)
                        .padding(8)
                }
            }
    }
}

struct CardButtonLabel: View {
    let title: String
    let systemImage: String

    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.caption)
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Camera settings

struct CameraSettingsView: View {
    @ObservedObject var recorder: CameraRecorder
    let update: ((inout CameraSettings) -> Void) -> Void

    /// Reads what the camera is using; writes go through the manager so they're remembered.
    private func binding<T>(_ keyPath: WritableKeyPath<CameraSettings, T>) -> Binding<T> {
        Binding(get: { recorder.settings[keyPath: keyPath] },
                set: { value in update { $0[keyPath: keyPath] = value } })
    }

    var body: some View {
        Form {
            videoSection
            imageSection
        }
        .formStyle(.grouped)
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var videoSection: some View {
        Section("Video") {
            Picker("Resolution", selection: binding(\.mode)) {
                ForEach(recorder.modes) { mode in Text(mode.label).tag(mode) }
            }
            Picker("Frame rate", selection: binding(\.fps)) {
                ForEach(recorder.frameRates(for: recorder.settings.mode), id: \.self) { fps in
                    Text(fpsLabel(fps)).tag(fps)
                }
            }
            if CameraRecorder.codecs.count > 1 {
                Picker("Codec", selection: binding(\.codec)) {
                    ForEach(CameraRecorder.codecs, id: \.self) { codec in Text(codec.label).tag(codec) }
                }
            }
        }
    }

    private var imageSection: some View {
        let focusModes = recorder.focusModes
        let exposureModes = recorder.exposureModes
        let whiteBalanceModes = recorder.whiteBalanceModes
        let manualFocus = recorder.manualFocusRange
        let manualExposure = recorder.manualExposureRange
        let noControls = manualFocus == nil && manualExposure == nil && focusModes.count <= 1
            && exposureModes.count <= 1 && whiteBalanceModes.count <= 1

        return Section {
            if let range = manualFocus {
                // USB control reports the real state; prefer it over AVFoundation's focus mode.
                Toggle("Autofocus", isOn: Binding(get: { recorder.autoFocus },
                                                  set: { recorder.setAutoFocus($0) }))
                LabeledContent("Focus") {
                    HStack {
                        Slider(value: Binding(get: { Double(recorder.focusPosition) },
                                              set: { recorder.setFocusPosition(Int($0)) }),
                               in: Double(range.min)...Double(range.max),
                               step: Double(range.step))
                        Text("\(recorder.focusPosition)")
                            .monospacedDigit()
                            .frame(width: 32, alignment: .trailing)
                    }
                }
                .opacity(recorder.autoFocus ? 0.5 : 1)
                .help("Dragging the slider turns autofocus off")
            } else if focusModes.count > 1 {
                Picker("Focus", selection: binding(\.focus)) {
                    ForEach(focusModes, id: \.self) { mode in Text(mode.label).tag(mode) }
                }
            }
            if let range = manualExposure {
                Toggle("Auto exposure", isOn: Binding(get: { recorder.autoExposure },
                                                      set: { recorder.setAutoExposure($0) }))
                LabeledContent("Exposure") {
                    HStack {
                        // Logarithmic: short exposures need fine steps, long ones don't.
                        Slider(value: Binding(get: { log(Double(max(recorder.exposureTime, range.min, 1))) },
                                              set: { recorder.setExposureTime(Int(exp($0).rounded())) }),
                               in: log(Double(max(range.min, 1)))...log(Double(range.max)))
                        Text(exposureLabel(recorder.exposureTime))
                            .monospacedDigit()
                            .frame(width: 56, alignment: .trailing)
                    }
                }
                .opacity(recorder.autoExposure ? 0.5 : 1)
                .help("Dragging the slider turns auto exposure off. Long exposures can lower the frame rate.")
            } else if exposureModes.count > 1 {
                Picker("Exposure", selection: binding(\.exposure)) {
                    ForEach(exposureModes, id: \.self) { mode in Text(mode.label).tag(mode) }
                }
            }
            if whiteBalanceModes.count > 1 {
                Picker("White balance", selection: binding(\.whiteBalance)) {
                    ForEach(whiteBalanceModes, id: \.self) { mode in Text(mode.label).tag(mode) }
                }
            }
            if noControls {
                Text("This camera doesn't let apps change focus, exposure or white balance.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("Image")
        } footer: {
            if !noControls {
                Text("Locked keeps the value the camera had when you locked it. Manual focus and exposure stay set until the camera is unplugged.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}

/// Exposure time given in 0.1 ms units, as a shutter speed.
private func exposureLabel(_ time: Int) -> String {
    let seconds = Double(time) / 10_000
    guard seconds > 0 else { return "—" }
    return seconds >= 0.5 ? String(format: "%.1f s", seconds) : "1/\(Int((1 / seconds).rounded())) s"
}

private func fpsLabel(_ fps: Double) -> String {
    String(format: "%g fps", fps)
}

private extension AVVideoCodecType {
    var label: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC (H.265)"
        case .proRes422LT: return "ProRes 422 LT"
        case .proRes422: return "ProRes 422"
        case .proRes422HQ: return "ProRes 422 HQ"
        case .proRes4444: return "ProRes 4444"
        default: return rawValue
        }
    }
}

private extension AVCaptureDevice.FocusMode {
    var label: String {
        switch self {
        case .continuousAutoFocus: return "Continuous auto"
        case .autoFocus: return "Auto once, then hold"
        case .locked: return "Locked"
        @unknown default: return "Other"
        }
    }
}

private extension AVCaptureDevice.ExposureMode {
    var label: String {
        switch self {
        case .continuousAutoExposure: return "Continuous auto"
        case .autoExpose: return "Auto once, then hold"
        case .locked: return "Locked"
        default: return "Other"
        }
    }
}

private extension AVCaptureDevice.WhiteBalanceMode {
    var label: String {
        switch self {
        case .continuousAutoWhiteBalance: return "Continuous auto"
        case .autoWhiteBalance: return "Auto once, then hold"
        case .locked: return "Locked"
        @unknown default: return "Other"
        }
    }
}

// MARK: - Bottom bar

struct BottomBar: View {
    @ObservedObject var manager: CameraManager
    @ObservedObject var sync: NetworkSync
    @State private var showSync = false

    private var timerText: String {
        let t = Int(manager.elapsed)
        return String(format: "%02d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
    }

    var body: some View {
        HStack(spacing: 10) {
            // Output folder picker
            Button { manager.pickOutputDir() } label: {
                Image(systemName: "folder")
            }
            .help("Choose output folder")

            Text(manager.outputDir.abbreviatingWithTildeInPath)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            // Reveal last session
            if manager.lastSessionDir != nil, !manager.isRecording {
                Button { manager.revealLastSession() } label: {
                    Label("Show in Finder", systemImage: "magnifyingglass")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }

            // Network sync
            Button { showSync = true } label: {
                Label(sync.summary, systemImage: "network")
                    .font(.caption)
                    .monospacedDigit()
            }
            .buttonStyle(.borderless)
            .disabled(manager.isRecording)
            .help(sync.details)
            .sheet(isPresented: $showSync) { SyncSettingsView(sync: sync) }

            // Elapsed timer
            if manager.isRecording {
                Text(timerText)
                    .monospacedDigit()
                    .foregroundColor(.red)
                    .fontWeight(.semibold)
                    .frame(width: 72, alignment: .trailing)
            }

            // Record / Stop button
            Button {
                if manager.isRecording {
                    manager.stopRecording()
                } else {
                    manager.startRecording(allowEmpty: sync.hasClients)
                }
            } label: {
                Label(
                    manager.isRecording ? "Stop" : "Record",
                    systemImage: manager.isRecording ? "stop.fill" : "record.circle"
                )
                .frame(width: 90)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(manager.isRecording ? .red : .accentColor)
            .disabled(!manager.isRecording && manager.selectedIDs.isEmpty && !sync.hasClients)
            .keyboardShortcut("r", modifiers: .command)
        }
    }
}

// MARK: - Network sync

struct SyncSettingsView: View {
    @ObservedObject var sync: NetworkSync
    @Environment(\.dismiss) private var dismiss
    @State private var mode: NetworkSync.Mode
    @State private var host: String
    @State private var copyFiles: Bool

    init(sync: NetworkSync) {
        self.sync = sync
        _mode = State(initialValue: sync.mode)
        _host = State(initialValue: sync.host)
        _copyFiles = State(initialValue: sync.copyFiles)
    }

    private var hasChanges: Bool {
        mode != sync.mode || host != sync.host || copyFiles != sync.copyFiles || sync.failed
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("This Mac", selection: $mode) {
                        Text("Off: records on its own").tag(NetworkSync.Mode.off)
                        Text("Server: its Record button controls every client").tag(NetworkSync.Mode.server)
                        Text("Client: records when the server does").tag(NetworkSync.Mode.client)
                    }
                    .pickerStyle(.radioGroup)
                    if mode == .server {
                        Toggle("Copy the clients' recordings to this Mac", isOn: $copyFiles)
                    }
                    if mode == .client {
                        TextField("Server address", text: $host, prompt: Text("Find automatically"))
                    }
                } header: {
                    Text("Start and stop recording on several computers at the same time (Mac, Windows and Linux). Choose cameras and settings on each one.")
                        .font(.callout)
                        .fontWeight(.regular)
                } footer: {
                    Text(hint)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if sync.mode != .off {
                    Section("Status") { Text(sync.details).textSelection(.enabled) }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("OK") {
                    if hasChanges { sync.apply(mode: mode, host: host, copyFiles: copyFiles) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var hint: String {
        let ports = "Uses UDP port \(SyncProtocol.discoveryPort) and TCP ports \(SyncProtocol.controlPort) and \(SyncProtocol.copyPort). If macOS asks, allow access to the local network."
        switch mode {
        case .off: return ""
        case .server: return "When copying, each client sends its videos after every recording to a folder with its name inside this Mac's session folder, and keeps its own copies.\n" + ports
        case .client: return "Leave the address empty to find the server on the local network. Enter its IP address if it isn't found.\n" + ports
        }
    }
}

// MARK: - Helpers

private extension URL {
    var abbreviatingWithTildeInPath: String {
        path.replacingOccurrences(
            of: FileManager.default.homeDirectoryForCurrentUser.path,
            with: "~"
        )
    }
}
