import SwiftUI

/// 菜单栏应用入口：MenuBarExtra（图标随聚合状态变化）+ 按需打开的设置窗口。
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
