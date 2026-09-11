import AppKit
import Foundation

/// App lifecycle: bootstrap on launch (adopt / auto-connect); every quit path goes through shutdownAll to clean up ssh child processes.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var sigtermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu bar app: stay out of the Dock (fallback in addition to LSUIElement in Info.plist)
        NSApp.setActivationPolicy(.accessory)
        TunnelManager.shared.bootstrap()

        // SIGTERM (logout / shutdown / launchd termination) takes the same cleanup path as the Quit menu item
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated {
                NSApp.terminate(nil)  // Triggers applicationShouldTerminate -> shutdownAll
            }
        }
        source.resume()
        sigtermSource = source
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        TunnelManager.shared.shutdownAll()
        return .terminateNow
    }
}
