import AVFoundation
import AppKit
import Combine

// MARK: - Model

struct CameraDevice: Identifiable, Hashable {
    let id: String
    let device: AVCaptureDevice
    var name: String { device.localizedName }
    var isConnected: Bool { device.isConnected }
    var isSuspended: Bool { device.isSuspended }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

// MARK: - Per-camera recorder

final class CameraRecorder: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    let camera: CameraDevice
    let session = AVCaptureSession()
    private let fileOutput = AVCaptureMovieFileOutput()
    let sessionQueue: DispatchQueue

    @Published var isRecording = false
    @Published var errorMessage: String?

    // Returns a configured recorder, or nil + sets reason on failure.
    static func make(camera: CameraDevice, onError: (String) -> Void) -> CameraRecorder? {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        guard status == .authorized else {
            onError("Camera access not authorized (status: \(status.rawValue)).\nCheck System Settings → Privacy & Security → Camera.")
            return nil
        }
        guard camera.isConnected else {
            onError("'\(camera.name)' is not connected.")
            return nil
        }
        guard !camera.isSuspended else {
            onError("'\(camera.name)' is suspended — it may be in use by another app.")
            return nil
        }
        guard let recorder = CameraRecorder(camera: camera) else {
            onError("Could not configure a capture session for '\(camera.name)'.\nThe device may not support the required format.")
            return nil
        }
        return recorder
    }

    private init?(camera: CameraDevice) {
        self.camera = camera
        self.sessionQueue = DispatchQueue(label: "cam.\(camera.id)", qos: .userInitiated)
        super.init()

        do {
            let input = try AVCaptureDeviceInput(device: camera.device)
            session.beginConfiguration()

            // Try presets from best to most compatible
            var added = false
            for preset: AVCaptureSession.Preset in [.hd1920x1080, .hd1280x720, .high, .medium] {
                session.sessionPreset = preset
                if session.canAddInput(input) {
                    session.addInput(input)
                    added = true
                    break
                }
            }

            guard added, session.canAddOutput(fileOutput) else {
                session.commitConfiguration()
                return nil
            }
            session.addOutput(fileOutput)
            session.commitConfiguration()
        } catch {
            return nil
        }
    }

    func startPreview() {
        sessionQueue.async { if !self.session.isRunning { self.session.startRunning() } }
    }

    func stopPreview() {
        sessionQueue.async { self.session.stopRunning() }
    }

    /// Blocks the calling thread until the session is running or the timeout elapses.
    func waitUntilRunning(timeout seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while !session.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    func startRecording(to url: URL) {
        fileOutput.startRecording(to: url, recordingDelegate: self)
    }

    func stopRecording() { fileOutput.stopRecording() }

    // MARK: AVCaptureFileOutputRecordingDelegate

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection]) {
        DispatchQueue.main.async { self.isRecording = true }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        DispatchQueue.main.async {
            self.isRecording = false
            if let error {
                // Code -11849 means "session not running" — surface it clearly
                self.errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Session manager

final class CameraManager: ObservableObject {
    @Published var cameras: [CameraDevice] = []
    @Published var selectedIDs: Set<String> = []
    @Published var recorders: [String: CameraRecorder] = [:]
    @Published var isRecording = false
    @Published var elapsed: TimeInterval = 0
    @Published var outputDir: URL = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
    @Published var lastSessionDir: URL?
    @Published var recordingError: String?

    private var timer: Timer?
    private var startDate: Date?

    init() {
        // Request access first; refresh after grant so the UI isn't empty during the prompt.
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            DispatchQueue.main.async { self?.refresh() }
        }
    }

    // MARK: Discovery

    func refresh() {
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) {
            types = [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera]
        } else {
            types = [.builtInWideAngleCamera, .externalUnknown]
        }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: types, mediaType: .video, position: .unspecified
        )
        cameras = discovery.devices.map { CameraDevice(id: $0.uniqueID, device: $0) }
    }

    // MARK: Selection

    func toggle(_ camera: CameraDevice) {
        guard !isRecording else { return }

        if selectedIDs.contains(camera.id) {
            recorders[camera.id]?.stopPreview()
            recorders[camera.id] = nil
            selectedIDs.remove(camera.id)
        } else {
            if let recorder = CameraRecorder.make(camera: camera, onError: { recordingError = $0 }) {
                recorders[camera.id] = recorder
                selectedIDs.insert(camera.id)
            }
        }
    }

    /// Cameras in the order they appear in the discovered list (stable for file naming).
    var selected: [CameraDevice] {
        cameras.filter { selectedIDs.contains($0.id) }
    }

    // MARK: Recording

    func startRecording() {
        guard !selected.isEmpty else { return }

        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let dir = outputDir.appendingPathComponent(fmt.string(from: Date()))

        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            recordingError = "Cannot create output folder:\n\(error.localizedDescription)"
            return
        }

        lastSessionDir = dir

        for (i, cam) in selected.enumerated() {
            guard let recorder = recorders[cam.id] else { continue }

            if !recorder.session.isRunning {
                recorder.startPreview()
                recorder.waitUntilRunning(timeout: 3)
            }

            guard recorder.session.isRunning else {
                recordingError = "'\(cam.name)' session did not start. Try deselecting and reselecting it."
                return
            }

            let url = dir.appendingPathComponent(String(format: "cam%02d.mov", i + 1))
            recorder.startRecording(to: url)
        }

        isRecording = true
        startDate = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, let d = self.startDate else { return }
            self.elapsed = Date().timeIntervalSince(d)
        }
    }

    func stopRecording() {
        selected.forEach { recorders[$0.id]?.stopRecording() }
        timer?.invalidate(); timer = nil
        isRecording = false; elapsed = 0
    }

    // MARK: Output folder

    func pickOutputDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Output Folder"
        if panel.runModal() == .OK, let url = panel.url {
            outputDir = url
        }
    }

    func revealLastSession() {
        guard let url = lastSessionDir else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
