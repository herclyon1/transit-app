import SwiftUI
#if os(macOS)
import AppKit
#endif

@main
struct ChizuApp: App {
    init() {
        #if os(macOS)
        Self.quitIfAlreadyRunning()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }

    #if os(macOS)
    /// Only one Chizu at a time. With two copies of the same bundle running,
    /// the Dock gives every transit query helper the second one starts its
    /// own "Chizu" tile and never removes it after the helper exits
    /// (10-03: +40 tiles per query; 242 overnight). One copy alone leaves
    /// none. Helper-side fixes (activation policy .prohibited,
    /// TransformProcessType to background) did not stop it, so the second
    /// copy hands over to the first and quits; a -probe run refuses to start.
    static func quitIfAlreadyRunning() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != me && !$0.isTerminated }
        guard let other = others.first else { return }
        if CommandLine.arguments.contains("-probe") {
            print("probe: another Chizu is running (pid \(other.processIdentifier)); quit it first. Two at once leave Chizu tiles in the Dock.")
            exit(2)
        }
        other.activate()
        exit(0)
    }
    #endif
}
