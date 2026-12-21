import SwiftUI
import AVFoundation

@main
struct RecordCamerasApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        AVCaptureDevice.requestAccess(for: .video) { _ in }
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }

    var body: some Scene {
        // A single window: two would compete for the cameras and the network ports.
        Window("Record Cameras", id: "main") {
            ContentView(manager: appDelegate.manager, sync: appDelegate.sync)
                .frame(minWidth: 920, minHeight: 580)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let manager = CameraManager()
    lazy var sync = NetworkSync(manager: manager)

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let n = sync.filesToCopy
        if n > 0 {
            let alert = NSAlert()
            alert.messageText = "\(n) recording\(n == 1 ? " has" : "s have") not been copied to the server yet"
            alert.informativeText = "The originals stay on the client computers, but may have to be copied by hand."
            alert.addButton(withTitle: "Don't Quit")
            alert.addButton(withTitle: "Quit Anyway")
            if alert.runModal() == .alertFirstButtonReturn {
                // Quitting may have started by closing the window, so bring it back.
                sender.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
                return .terminateCancel
            }
        }
        if manager.isRecording { manager.stopRecording() }  // a server tells its clients to stop too
        finishQuitting(deadline: Date().addingTimeInterval(60))
        return .terminateLater
    }

    /// Quits once the video files are complete and the last messages have left.
    private func finishQuitting(deadline: Date) {
        if manager.isWritingFiles, Date() < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.finishQuitting(deadline: deadline) }
            return
        }
        sync.close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.reply(toApplicationShouldTerminate: true) }
    }
}
