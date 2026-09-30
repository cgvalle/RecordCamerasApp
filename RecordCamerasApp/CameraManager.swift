import AVFoundation
import AppKit
import Combine

// MARK: - Model

struct CameraDevice: Identifiable, Hashable {
    let id: String
    let device: AVCaptureDevice
    /// The microphone built into the same physical device, if one was identified.
    let mic: AVCaptureDevice?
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
    /// Clockwise rotation in degrees (0, 90, 180, 270), written into the recorded file.
    @Published private(set) var rotation = 0
    /// True when the camera's own microphone was added to the session.
    private(set) var hasAudio = false
    /// Why the camera's microphone is not being recorded, if it has one.
    private(set) var audioNote: String?

    // Returns a configured recorder, or nil + sets reason on failure.
    static func make(camera: CameraDevice, rotation: Int, onError: (String) -> Void) -> CameraRecorder? {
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
        recorder.setRotation(rotation)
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
            addAudioInput()
            session.addOutput(fileOutput)
            session.commitConfiguration()
        } catch {
            return nil
        }
    }

    /// Adds the camera's own microphone. Never falls back to another mic, so each
    /// file only ever contains sound from the device that recorded its video.
    private func addAudioInput() {
        guard let mic = camera.mic else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            audioNote = "Microphone access not granted. Allow it in System Settings → Privacy & Security → Microphone, then reselect the camera."
            return
        }
        guard let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) else {
            audioNote = "'\(mic.localizedName)' could not be opened"
            return
        }
        session.addInput(input)
        hasAudio = true
    }

    /// Sets the clockwise rotation stored in the recorded file (metadata only, no re-encode).
    func setRotation(_ degrees: Int) {
        rotation = degrees
        sessionQueue.async {
            guard let connection = self.fileOutput.connection(with: .video),
                  connection.isVideoRotationAngleSupported(CGFloat(degrees)) else { return }
            connection.videoRotationAngle = CGFloat(degrees)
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
    /// Clockwise rotation per camera ID, kept when a camera is deselected and reselected.
    private var rotations: [String: Int] = [:]

    private var timer: Timer?
    private var startDate: Date?

    init() {
        // Request access first; refresh after grant so the UI isn't empty during the prompt.
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            DispatchQueue.main.async { self?.refresh() }
        }
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }

    // MARK: Discovery

    func refresh() {
        let videoDevices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
            mediaType: .video, position: .unspecified
        ).devices
        let audioDevices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio, position: .unspecified
        ).devices

        let mics = Self.matchMics(cameras: videoDevices, mics: audioDevices)
        cameras = videoDevices.map { CameraDevice(id: $0.uniqueID, device: $0, mic: mics[$0.uniqueID]) }
    }

    // MARK: Microphone matching

    /// Pairs each camera with the microphone built into the same device.
    /// A camera without a confident, unambiguous match gets no microphone, and
    /// each microphone is given to at most one camera.
    static func matchMics(cameras: [AVCaptureDevice], mics: [AVCaptureDevice]) -> [String: AVCaptureDevice] {
        struct Candidate { let cam: String; let mic: AVCaptureDevice; let score: Int }

        let candidates = cameras.flatMap { cam in
            mics.map { Candidate(cam: cam.uniqueID, mic: $0, score: micScore(camera: cam, mic: $0)) }
        }.filter { $0.score > 0 }

        var result: [String: AVCaptureDevice] = [:]
        var usedCams = Set<String>(), usedMics = Set<String>()

        for score in Set(candidates.map(\.score)).sorted(by: >) {
            let level = candidates.filter {
                $0.score == score && !usedCams.contains($0.cam) && !usedMics.contains($0.mic.uniqueID)
            }
            for c in level {
                // Only accept a pair when neither side has an equally good alternative
                // (e.g. two identical webcams) — guessing could mix sources.
                let camTies = level.filter { $0.cam == c.cam }.count
                let micTies = level.filter { $0.mic.uniqueID == c.mic.uniqueID }.count
                if camTies == 1 && micTies == 1 { result[c.cam] = c.mic }
            }
            // Tied candidates are ambiguous; don't let them fall through to weaker matches.
            for c in level { usedCams.insert(c.cam); usedMics.insert(c.mic.uniqueID) }
        }
        return result
    }

    /// How strongly a microphone appears to belong to the same device as a camera (0 = unrelated).
    private static func micScore(camera: AVCaptureDevice, mic: AVCaptureDevice) -> Int {
        var score = 0
        let camID = camera.uniqueID.lowercased(), micID = mic.uniqueID.lowercased()

        // Continuity Camera: IDs differ only in the last characters
        // (…952B00000001 camera, …952B00000003 microphone).
        if camID.count >= 16, camID.count == micID.count,
           camID.commonPrefix(with: micID).count >= camID.count - 2 {
            score += 3
        }

        // USB (UVC) cameras: "0x<8-hex location ID><vendor><product>"; the USB
        // audio engine ID of the same device often embeds that location ID.
        if camID.hasPrefix("0x"), camID.count == 18 {
            let location = String(camID.dropFirst(2).prefix(8))
            if location != "00000000", micID.contains(location) { score += 3 }
        }

        // Names: "Logitech BRIO" / "Logitech BRIO", "iPhone Camera" / "iPhone Microphone".
        let camName = baseName(camera.localizedName), micName = baseName(mic.localizedName)
        if camName.count >= 3, micName.count >= 3 {
            if camName == micName {
                score += 2
            } else if camName.hasPrefix(micName) || micName.hasPrefix(camName) {
                score += 1
            }
        }
        return score
    }

    /// Lowercased device name without generic words like "camera" or "microphone".
    private static func baseName(_ name: String) -> String {
        let generic: Set<String> = ["camera", "microphone", "mic", "audio", "video", "webcam", "hd"]
        return name.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !generic.contains($0) }
            .joined(separator: " ")
    }

    // MARK: Selection

    func toggle(_ camera: CameraDevice) {
        guard !isRecording else { return }

        if selectedIDs.contains(camera.id) {
            recorders[camera.id]?.stopPreview()
            recorders[camera.id] = nil
            selectedIDs.remove(camera.id)
        } else {
            if let recorder = CameraRecorder.make(camera: camera, rotation: rotations[camera.id] ?? 0,
                                                  onError: { recordingError = $0 }) {
                recorders[camera.id] = recorder
                selectedIDs.insert(camera.id)
            }
        }
    }

    /// Rotates a camera's recording 90° clockwise. Not allowed while recording.
    func rotate(_ camera: CameraDevice) {
        guard !isRecording, let recorder = recorders[camera.id] else { return }
        let degrees = (recorder.rotation + 90) % 360
        rotations[camera.id] = degrees
        recorder.setRotation(degrees)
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
