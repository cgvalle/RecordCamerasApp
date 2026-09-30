import SwiftUI
import AVFoundation

@main
struct RecordCamerasApp: App {
    init() {
        AVCaptureDevice.requestAccess(for: .video) { _ in }
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }

    var body: some Scene {
        WindowGroup("Record Cameras") {
            ContentView()
                .frame(minWidth: 920, minHeight: 580)
        }
    }
}
