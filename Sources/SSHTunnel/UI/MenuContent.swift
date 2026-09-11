import AppKit
import SwiftUI

/// Menu bar dropdown content (design doc §8):
/// one row per tunnel (status dot + name + state text; click toggles connect/disconnect; error adds a reason line),
/// bottom: Disconnect All / Settings… / Quit.
/// Only Button/Text/Divider are used in the default menu style so items render as native menu items.
struct MenuContent: View {
    @EnvironmentObject private var manager: TunnelManager
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if manager.controllers.isEmpty {
            Text(L("menu.empty"))
        }
        ForEach(manager.controllers, id: \.config.id) { controller in
            TunnelMenuRow(controller: controller)
        }
        Divider()
        Button(L("menu.disconnectAll")) {
            manager.disconnectAll()
        }
        Button(L("menu.settings")) {
            openWindow(id: "settings")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        Button(L("menu.quit")) {
            NSApp.terminate(nil)
        }
    }
}

/// Menu row for a single tunnel; @ObservedObject refreshes the menu immediately on state changes
private struct TunnelMenuRow: View {
    @ObservedObject var controller: TunnelController
    @EnvironmentObject private var manager: TunnelManager

    var body: some View {
        Button(action: toggle) {
            Text("\(dot) \(displayName) — \(stateText)")
        }
        if case .error(let kind) = controller.state {
            Text("      \(failureText(kind))")
        }
    }

    private var displayName: String {
        let name = controller.config.name
        return name.isEmpty ? L("tunnel.unnamed") : name
    }

    /// Status dot: gray = disconnected / yellow = connecting or reconnecting / green = connected / red = error
    private var dot: String {
        switch controller.state {
        case .disconnected: return "⚪"
        case .connecting, .reconnecting: return "🟡"
        case .connected: return "🟢"
        case .error: return "🔴"
        }
    }

    private var stateText: String {
        switch controller.state {
        case .disconnected: return L("state.disconnected")
        case .connecting: return L("state.connecting")
        case .connected: return L("state.connected")
        case .reconnecting(let attempt): return L("state.reconnecting", attempt)
        case .error: return L("state.error")
        }
    }

    private func failureText(_ kind: FailureKind) -> String {
        switch kind {
        case .authFailed: return L("error.authFailed")
        case .portInUse: return L("error.portInUse")
        case .hostKeyChanged: return L("error.hostKeyChanged")
        case .launchFailed: return L("error.launchFailed")
        case .transient: return L("error.transient")
        }
    }

    private func toggle() {
        switch controller.state {
        case .disconnected, .error:
            manager.connect(id: controller.config.id)
        default:
            manager.disconnect(id: controller.config.id)
        }
    }
}
