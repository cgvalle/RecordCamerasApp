import SwiftUI

struct ContentView: View {
    @StateObject private var manager = CameraManager()

    var body: some View {
        NavigationSplitView {
            SidebarView(manager: manager)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 280)
        } detail: {
            DetailView(manager: manager)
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

            BottomBar(manager: manager)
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

    private var columns: [GridItem] {
        let n = manager.selected.count
        let cols = n <= 1 ? 1 : n <= 4 ? 2 : 3
        return Array(repeating: GridItem(.flexible(), spacing: 8), count: cols)
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(manager.selected) { cam in
                    if let recorder = manager.recorders[cam.id] {
                        PreviewCard(camera: cam, recorder: recorder,
                                    canRotate: !manager.isRecording) { manager.rotate(cam) }
                    }
                }
            }
            .padding(8)
        }
    }
}

struct PreviewCard: View {
    let camera: CameraDevice
    @ObservedObject var recorder: CameraRecorder
    let canRotate: Bool
    let rotate: () -> Void

    private var isPortrait: Bool { recorder.rotation % 180 != 0 }

    private var micHelp: String {
        if recorder.hasAudio { return "Recording sound from \(camera.mic?.localizedName ?? "camera microphone")" }
        return recorder.audioNote ?? "This camera has no microphone — video only"
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            CameraPreviewView(recorder: recorder, rotation: recorder.rotation)
                .aspectRatio(isPortrait ? 9 / 16 : 16 / 9, contentMode: .fit)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(recorder.isRecording ? Color.red : Color.clear, lineWidth: 2)
                )

            // Name + recording dot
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
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .padding(8)

            // Rotate button
            VStack {
                HStack {
                    Button(action: rotate) {
                        Label(recorder.rotation == 0 ? "Rotate" : "\(recorder.rotation)°",
                              systemImage: "rotate.right")
                            .font(.caption)
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.ultraThinMaterial)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canRotate)
                    .opacity(canRotate ? 1 : 0.5)
                    .help("Rotate this camera's video 90° clockwise")
                    Spacer()
                }
                Spacer()
            }
            .padding(8)

            // Error badge
            if let err = recorder.errorMessage {
                VStack {
                    HStack {
                        Spacer()
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.yellow)
                            .help(err)
                            .padding(8)
                    }
                    Spacer()
                }
            }
        }
    }
}

// MARK: - Bottom bar

struct BottomBar: View {
    @ObservedObject var manager: CameraManager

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
                    manager.startRecording()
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
            .disabled(manager.selectedIDs.isEmpty)
            .keyboardShortcut("r", modifiers: .command)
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
