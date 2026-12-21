import AVFoundation
import VideoToolbox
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

// MARK: - Capture settings

/// A resolution the camera offers.
struct VideoMode: Hashable, Identifiable {
    let width: Int32
    let height: Int32

    init(_ format: AVCaptureDevice.Format) {
        let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        width = d.width
        height = d.height
    }

    var id: String { "\(width)x\(height)" }
    var label: String { "\(width) × \(height)" }
    /// Width / height.
    var aspect: CGFloat { height > 0 ? CGFloat(width) / CGFloat(height) : 16 / 9 }
}

/// The settings chosen for one camera. The manager keeps them per camera ID so they
/// survive deselecting and reselecting the camera.
struct CameraSettings: Equatable {
    var mode: VideoMode
    var fps: Double
    var codec: AVVideoCodecType
    var focus: AVCaptureDevice.FocusMode
    var exposure: AVCaptureDevice.ExposureMode
    var whiteBalance: AVCaptureDevice.WhiteBalanceMode
}

private extension AVFrameRateRange {
    func contains(_ fps: Double) -> Bool {
        fps >= minFrameRate - 0.01 && fps <= maxFrameRate + 0.01
    }

    /// Frame duration for `fps`, using the range's own end points when they match so
    /// the device never rejects it (it throws on durations outside the range).
    func frameDuration(for fps: Double) -> CMTime {
        if abs(fps - maxFrameRate) < 0.01 { return minFrameDuration }
        if abs(fps - minFrameRate) < 0.01 { return maxFrameDuration }
        let d = CMTime(value: 1000, timescale: CMTimeScale((fps * 1000).rounded()))
        return CMTimeClampToRange(d, range: CMTimeRange(start: minFrameDuration, end: maxFrameDuration))
    }
}

// MARK: - Per-camera recorder

final class CameraRecorder: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    let camera: CameraDevice
    let session = AVCaptureSession()
    private let fileOutput = AVCaptureMovieFileOutput()
    let sessionQueue: DispatchQueue

    @Published var isRecording = false
    @Published var errorMessage: String?
    /// Files being turned into .mp4, for all cameras.
    static private(set) var repackaging = 0
    /// Called on the main queue when a recorded file is complete.
    var onFile: (URL) -> Void = { _ in }
    /// Clockwise rotation in degrees (0, 90, 180, 270), written into the recorded file.
    @Published private(set) var rotation = 0
    /// True when the camera's own microphone was added to the session.
    private(set) var hasAudio = false
    /// Why the camera's microphone is not being recorded, if it has one.
    private(set) var audioNote: String?
    private var deviceObservations: [NSKeyValueObservation] = []

    /// Direct USB access for controls AVFoundation lacks; nil for non-USB cameras.
    private let uvc: UVCControl?
    private let uvcQueue: DispatchQueue
    /// Manual focus range, when the camera's focus can be set over USB.
    let manualFocusRange: UVCControl.Range?
    @Published private(set) var autoFocus = true
    @Published private(set) var focusPosition = 0
    /// Manual exposure time range (0.1 ms units), when exposure can be set over USB.
    let manualExposureRange: UVCControl.Range?
    @Published private(set) var autoExposure = true
    @Published private(set) var exposureTime = 0

    // Returns a configured recorder, or nil + sets reason on failure.
    static func make(camera: CameraDevice, rotation: Int, settings: CameraSettings?,
                     onError: (String) -> Void) -> CameraRecorder? {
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
        if let settings { recorder.apply(settings) }
        return recorder
    }

    private init?(camera: CameraDevice) {
        self.camera = camera
        self.sessionQueue = DispatchQueue(label: "cam.\(camera.id)", qos: .userInitiated)
        self.uvcQueue = DispatchQueue(label: "uvc.\(camera.id)", qos: .userInitiated)
        self.uvc = UVCControl(uniqueID: camera.id)
        self.manualFocusRange = uvc?.focusRange
        self.manualExposureRange = uvc?.exposureRange
        super.init()
        if manualFocusRange != nil, let uvc {
            autoFocus = uvc.autoFocus ?? true
            focusPosition = uvc.focus ?? 0
        }
        if manualExposureRange != nil, let uvc {
            autoExposure = uvc.autoExposure ?? true
            exposureTime = uvc.exposure ?? 0
        }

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
        observeDevice()
    }

    /// Refreshes the UI whenever the device's format or modes change, including
    /// when the session picks a format on start or a new setting is accepted.
    private func observeDevice() {
        let device = camera.device
        let changed: () -> Void = { [weak self] in
            DispatchQueue.main.async { self?.objectWillChange.send() }
        }
        deviceObservations = [
            device.observe(\.activeFormat) { _, _ in changed() },
            device.observe(\.activeVideoMinFrameDuration) { _, _ in changed() },
            device.observe(\.focusMode) { _, _ in changed() },
            device.observe(\.exposureMode) { _, _ in changed() },
            device.observe(\.whiteBalanceMode) { _, _ in changed() },
        ]
    }

    // MARK: Settings

    /// The settings the camera is actually using right now.
    var settings: CameraSettings {
        let device = camera.device
        let duration = device.activeVideoMinFrameDuration
        let fps = duration.isValid && duration.seconds > 0
            ? 1 / duration.seconds
            : device.activeFormat.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
        return CameraSettings(mode: VideoMode(device.activeFormat), fps: Self.rounded(fps), codec: codec,
                              focus: device.focusMode, exposure: device.exposureMode,
                              whiteBalance: device.whiteBalanceMode)
    }

    private var codec: AVVideoCodecType {
        guard let connection = fileOutput.connection(with: .video),
              let raw = fileOutput.outputSettings(for: connection)[AVVideoCodecKey] as? String
        else { return .h264 }
        return AVVideoCodecType(rawValue: raw)
    }

    /// Resolutions the camera offers, largest first.
    var modes: [VideoMode] {
        Set(camera.device.formats.map(VideoMode.init))
            .sorted { Int($0.width) * Int($0.height) > Int($1.width) * Int($1.height) }
    }

    /// Frame rates available at `mode`, fastest first.
    func frameRates(for mode: VideoMode) -> [Double] {
        let common: [Double] = [5, 10, 15, 20, 24, 25, 30, 48, 50, 60, 90, 120, 240]
        var rates = Set<Double>()
        for range in camera.device.formats.filter({ VideoMode($0) == mode })
                                          .flatMap(\.videoSupportedFrameRateRanges) {
            rates.insert(Self.rounded(range.minFrameRate))
            rates.insert(Self.rounded(range.maxFrameRate))
            rates.formUnion(common.filter { $0 > range.minFrameRate && $0 < range.maxFrameRate })
        }
        return rates.sorted(by: >)
    }

    /// The available rate at `mode` nearest to `fps`.
    func closestRate(to fps: Double, for mode: VideoMode) -> Double {
        frameRates(for: mode).min { abs($0 - fps) < abs($1 - fps) } ?? fps
    }

    /// Codecs this Mac can encode. (macOS has no `availableVideoCodecTypes`, so ask VideoToolbox.)
    static let codecs: [AVVideoCodecType] = {
        var list: CFArray?
        guard VTCopyVideoEncoderList(nil, &list) == noErr,
              let encoders = list as? [[String: Any]] else { return [.h264] }
        let types = Set(encoders.compactMap {
            ($0[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value
        })
        return [.h264, .hevc, .proRes422LT, .proRes422, .proRes422HQ, .proRes4444].filter {
            types.contains($0.rawValue.utf8.reduce(0) { $0 << 8 | FourCharCode($1) })
        }
    }()

    var focusModes: [AVCaptureDevice.FocusMode] {
        [.continuousAutoFocus, .autoFocus, .locked].filter(camera.device.isFocusModeSupported)
    }

    var exposureModes: [AVCaptureDevice.ExposureMode] {
        [.continuousAutoExposure, .autoExpose, .locked].filter(camera.device.isExposureModeSupported)
    }

    var whiteBalanceModes: [AVCaptureDevice.WhiteBalanceMode] {
        [.continuousAutoWhiteBalance, .autoWhiteBalance, .locked].filter(camera.device.isWhiteBalanceModeSupported)
    }

    /// Applies `s` to the device. Settings the camera doesn't support are skipped,
    /// and the UI then shows what the camera kept.
    func apply(_ s: CameraSettings) {
        sessionQueue.async {
            let device = self.camera.device
            defer { DispatchQueue.main.async { self.objectWillChange.send() } }

            // On macOS a fixed preset (e.g. .hd1920x1080) makes the movie output scale every
            // frame to that size, whatever the device's format. .high records the device's
            // format as-is. Switch in its own commit so it can't undo the format set below.
            if self.session.sessionPreset != .high, self.session.canSetSessionPreset(.high) {
                self.session.beginConfiguration()
                self.session.sessionPreset = .high
                self.session.commitConfiguration()
            }

            do {
                try device.lockForConfiguration()
            } catch {
                DispatchQueue.main.async {
                    self.errorMessage = "Could not configure '\(self.camera.name)': \(error.localizedDescription)"
                }
                return
            }
            defer { device.unlockForConfiguration() }
            self.session.beginConfiguration()
            defer { self.session.commitConfiguration() }

            // Prefer staying on the current format when it already fits.
            let match = ([device.activeFormat] + device.formats).lazy
                .filter { VideoMode($0) == s.mode }
                .compactMap { f in f.videoSupportedFrameRateRanges.first { $0.contains(s.fps) }.map { (f, $0) } }
                .first
            if let (format, range) = match {
                if device.activeFormat != format { device.activeFormat = format }
                let duration = range.frameDuration(for: s.fps)
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            }

            // Only change modes the user changed: some cameras report a mode that doesn't
            // match their real state, and re-setting it could undo the USB focus controls.
            if s.focus != device.focusMode, device.isFocusModeSupported(s.focus) { device.focusMode = s.focus }
            if s.exposure != device.exposureMode, device.isExposureModeSupported(s.exposure) {
                device.exposureMode = s.exposure
            }
            if s.whiteBalance != device.whiteBalanceMode, device.isWhiteBalanceModeSupported(s.whiteBalance) {
                device.whiteBalanceMode = s.whiteBalance
            }

            if let connection = self.fileOutput.connection(with: .video),
               Self.codecs.contains(s.codec), s.codec != self.codec {
                self.fileOutput.setOutputSettings([AVVideoCodecKey: s.codec], for: connection)
            }
        }
    }

    // MARK: Manual focus (USB)

    /// Turns autofocus on or off. Off keeps the lens where autofocus left it.
    func setAutoFocus(_ on: Bool) {
        guard let uvc, manualFocusRange != nil else { return }
        autoFocus = on
        uvcQueue.async {
            uvc.setAutoFocus(on)
            let actual = (uvc.autoFocus ?? on, uvc.focus)
            DispatchQueue.main.async {
                self.autoFocus = actual.0
                if let focus = actual.1 { self.focusPosition = focus }
            }
        }
    }

    /// Moves the lens to `value`, turning autofocus off.
    func setFocusPosition(_ value: Int) {
        guard let uvc, let range = manualFocusRange else { return }
        let value = min(max(value, range.min), range.max)
        focusPosition = value
        autoFocus = false
        uvcQueue.async {
            if uvc.autoFocus != false { uvc.setAutoFocus(false) }
            uvc.setFocus(value)
        }
    }

    // MARK: Manual exposure (USB)

    /// Turns auto exposure on or off. Off keeps the exposure time auto exposure last chose.
    func setAutoExposure(_ on: Bool) {
        guard let uvc, manualExposureRange != nil else { return }
        autoExposure = on
        uvcQueue.async {
            // Reading first, so turning auto off holds the current value rather than an old one.
            let current = uvc.exposure
            uvc.setAutoExposure(on)
            if !on, let current { uvc.setExposure(current) }
            let actual = (uvc.autoExposure ?? on, uvc.exposure)
            DispatchQueue.main.async {
                self.autoExposure = actual.0
                if let exposure = actual.1 { self.exposureTime = exposure }
            }
        }
    }

    /// Sets the exposure time in 0.1 ms units, turning auto exposure off.
    func setExposureTime(_ value: Int) {
        guard let uvc, let range = manualExposureRange else { return }
        let value = min(max(value, range.min), range.max)
        exposureTime = value
        autoExposure = false
        uvcQueue.async {
            if uvc.autoExposure != false { uvc.setAutoExposure(false) }
            uvc.setExposure(value)
        }
    }

    private static func rounded(_ fps: Double) -> Double { (fps * 100).rounded() / 100 }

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
            // After most errors (disk full, unplugged) the file is still playable up to that point.
            let size = (try? outputFileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size > 0 else { return }
            let onFile = self.onFile  // the camera may be deselected meanwhile
            Self.repackaging += 1
            MP4.repackage(outputFileURL) { url in
                Self.repackaging -= 1
                onFile(url)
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
    /// Sent with the session's folder, whose name is shared with the other computers.
    let recordingStarted = PassthroughSubject<URL, Never>()
    let recordingStopped = PassthroughSubject<Void, Never>()
    /// Sent when a recorded file is complete.
    let fileReady = PassthroughSubject<URL, Never>()
    /// Clockwise rotation per camera ID, kept when a camera is deselected and reselected.
    private var rotations: [String: Int] = [:]
    /// Capture settings per camera ID, kept the same way.
    private var settings: [String: CameraSettings] = [:]
    /// Forwards each recorder's changes, since the grid layout depends on their formats.
    private var recorderChanges: [String: AnyCancellable] = [:]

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
            // For USB cameras, the system knows exactly which audio devices sit on the same USB device.
            let usbMics = UVCControl.location(uniqueID: cam.uniqueID).map(UVCControl.audioDeviceIDs) ?? []
            return mics.map {
                Candidate(cam: cam.uniqueID, mic: $0, score: micScore(camera: cam, mic: $0, usbMics: usbMics))
            }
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
    private static func micScore(camera: AVCaptureDevice, mic: AVCaptureDevice, usbMics: Set<String>) -> Int {
        // Same USB device: certain, even for two identical webcams.
        if usbMics.contains(mic.uniqueID) { return 100 }

        var score = 0
        let camID = camera.uniqueID.lowercased(), micID = mic.uniqueID.lowercased()

        // Continuity Camera: IDs differ only in the last characters
        // (…952B00000001 camera, …952B00000003 microphone).
        if camID.count >= 16, camID.count == micID.count,
           camID.commonPrefix(with: micID).count >= camID.count - 2 {
            score += 3
        }

        // USB (UVC) cameras: the audio engine ID of the same device often embeds its
        // location ID, zero-padded or not.
        if let location = UVCControl.location(uniqueID: camera.uniqueID) {
            let padded = String(format: "%08x", location), plain = String(location, radix: 16)
            if micID.contains(padded) || micID.contains("0x" + plain) || micID.contains(":" + plain + ":") {
                score += 3
            }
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
            recorderChanges[camera.id] = nil
            selectedIDs.remove(camera.id)
        } else {
            if let recorder = CameraRecorder.make(camera: camera, rotation: rotations[camera.id] ?? 0,
                                                  settings: settings[camera.id],
                                                  onError: { recordingError = $0 }) {
                recorder.onFile = { [weak self] in self?.fileReady.send($0) }
                recorders[camera.id] = recorder
                recorderChanges[camera.id] = recorder.objectWillChange.sink { [weak self] in
                    self?.objectWillChange.send()
                }
                selectedIDs.insert(camera.id)
            }
        }
    }

    /// Changes one camera's capture settings. Not allowed while recording.
    func updateSettings(_ camera: CameraDevice, _ change: (inout CameraSettings) -> Void) {
        guard !isRecording, let recorder = recorders[camera.id] else { return }
        let old = recorder.settings
        var new = old
        change(&new)
        // A new resolution may not offer the current frame rate.
        if new.mode != old.mode { new.fps = recorder.closestRate(to: new.fps, for: new.mode) }
        settings[camera.id] = new
        recorder.apply(new)
    }

    /// Rotates a camera's recording 90° clockwise. Not allowed while recording.
    func rotate(_ camera: CameraDevice) {
        guard !isRecording, let recorder = recorders[camera.id] else { return }
        let degrees = (recorder.rotation + 90) % 360
        rotations[camera.id] = degrees
        objectWillChange.send()  // the grid layout depends on each card's orientation
        recorder.setRotation(degrees)
    }

    /// Cameras in the order they appear in the discovered list (stable for file naming).
    var selected: [CameraDevice] {
        cameras.filter { selectedIDs.contains($0.id) }
    }

    // MARK: Recording

    /// True until every camera has finished its file.
    var isWritingFiles: Bool { CameraRecorder.repackaging > 0 || recorders.values.contains { $0.isRecording } }

    /// Starts every selected camera. `session` names the output folder (a server passes its
    /// own, so every computer uses the same name). With `allowEmpty`, starts the session even
    /// with no cameras selected (a sync server with no cameras of its own).
    func startRecording(session: String? = nil, allowEmpty: Bool = false) {
        guard !isRecording, allowEmpty || !selected.isEmpty else { return }

        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let dir = outputDir.appendingPathComponent(session ?? fmt.string(from: Date()))

        if !selected.isEmpty {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                recordingError = "Cannot create output folder:\n\(error.localizedDescription)"
                return
            }
            lastSessionDir = dir
        }

        var started: [CameraRecorder] = []
        for (i, cam) in selected.enumerated() {
            guard let recorder = recorders[cam.id] else { continue }

            if !recorder.session.isRunning {
                recorder.startPreview()
                recorder.waitUntilRunning(timeout: 3)
            }

            guard recorder.session.isRunning else {
                started.forEach { $0.stopRecording() }
                recordingError = "'\(cam.name)' session did not start. Try deselecting and reselecting it."
                return
            }

            let url = dir.appendingPathComponent(String(format: "cam%02d.mov", i + 1))
            recorder.startRecording(to: url)
            started.append(recorder)
        }

        isRecording = true
        startDate = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, let d = self.startDate else { return }
            self.elapsed = Date().timeIntervalSince(d)
        }
        recordingStarted.send(dir)
    }

    func stopRecording() {
        selected.forEach { recorders[$0.id]?.stopRecording() }
        timer?.invalidate(); timer = nil
        isRecording = false; elapsed = 0
        recordingStopped.send()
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
