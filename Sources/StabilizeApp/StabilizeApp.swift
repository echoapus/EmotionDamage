import AppKit
import SwiftUI

@main
struct StabilizeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("Stabilize", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 640, minHeight: 560)
        }
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        // VERIFY: confirm NSApplication.shared.activate() (macOS 14+) brings an unbundled SPM SwiftUI executable window to the foreground on macOS 15.
        NSApplication.shared.activate()
    }
}
