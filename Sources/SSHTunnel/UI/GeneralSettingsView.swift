import ServiceManagement
import SwiftUI

/// General settings: launch at login (SMAppService.mainApp).
/// Note: register fails when the executable is run directly via `swift run` (no .app wrapper);
/// this is expected -- we show a hint to install the packaged .app instead of crashing.
struct GeneralSettingsView: View {
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var errorText: String?

    var body: some View {
        Form {
            Section {
                Toggle(L("general.launchAtLogin"), isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { newValue in
                        setLaunchAtLogin(newValue)
                    }
                if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            // Re-read the system state on every appearance so external changes (in System Settings) are reflected in the toggle
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private func setLaunchAtLogin(_ enable: Bool) {
        let currentlyEnabled = SMAppService.mainApp.status == .enabled
        guard enable != currentlyEnabled else { return }  // Prevent recursive triggering when rolling back after an error
        do {
            if enable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            errorText = nil
        } catch {
            errorText = L("general.launchAtLogin.error")
            launchAtLogin = currentlyEnabled  // Roll back the toggle display
        }
    }
}
