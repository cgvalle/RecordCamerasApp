import SwiftUI
import AVFoundation

struct CameraPreviewView: NSViewRepresentable {
    let recorder: CameraRecorder
    /// Clockwise rotation in degrees, matching what gets written to the file.
    let rotation: Int

    func makeNSView(context: Context) -> PreviewNSView {
        let view = PreviewNSView()
        view.attach(recorder)
        view.setRotation(rotation)
        return view
    }

    func updateNSView(_ nsView: PreviewNSView, context: Context) {
        nsView.attach(recorder)
        nsView.setRotation(rotation)
    }
}

final class PreviewNSView: NSView {
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var attachedID: String?
    private var rotation = 0

    override func layout() {
        super.layout()
        previewLayer?.frame = bounds
    }

    func attach(_ recorder: CameraRecorder) {
        guard recorder.camera.id != attachedID else { return }
        attachedID = recorder.camera.id

        previewLayer?.removeFromSuperlayer()
        previewLayer = nil
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        // Both AVCaptureVideoPreviewLayer(session:) and startRunning() must run
        // on the same session queue — running them concurrently from different
        // threads causes NSFastEnumerationMutationHandler → SIGABRT.
        recorder.sessionQueue.async { [weak self, weak recorder] in
            guard let self, let recorder else { return }

            let layer = AVCaptureVideoPreviewLayer(session: recorder.session)
            layer.videoGravity = .resizeAspectFill

            if !recorder.session.isRunning {
                recorder.session.startRunning()
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                layer.frame = self.bounds
                self.layer?.addSublayer(layer)
                self.previewLayer = layer
                self.applyRotation()
            }
        }
    }

    func setRotation(_ degrees: Int) {
        rotation = degrees
        applyRotation()
    }

    private func applyRotation() {
        guard let connection = previewLayer?.connection,
              connection.isVideoRotationAngleSupported(CGFloat(rotation)) else { return }
        connection.videoRotationAngle = CGFloat(rotation)
    }

    func detach() {
        attachedID = nil
        previewLayer?.removeFromSuperlayer()
        previewLayer = nil
    }
}
