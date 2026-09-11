import SwiftUI

/// Menu bar app entry point: MenuBarExtra (icon reflects the aggregate state) + a settings window opened on demand.
struct SSHTunnelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var manager: TunnelManager

    init() {
        _manager = StateObject(wrappedValue: MainActor.assumeIsolated { TunnelManager.shared })
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent().environmentObject(manager)
        } label: {
            Image(systemName: manager.aggregateIcon)
        }

        Window(String(localized: "settings.title", bundle: .module), id: "settings") {
            SettingsView().environmentObject(manager)
        }
        .windowResizability(.contentSize)
    }
}
