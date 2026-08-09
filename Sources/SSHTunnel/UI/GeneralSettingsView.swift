import ServiceManagement
import SwiftUI

/// 通用设置：开机自启（SMAppService.mainApp）。
/// 注意：`swift run` 直跑可执行文件时 register 会失败（无 .app 包装），
/// 属预期行为——提示需安装打包后的 .app，不崩溃。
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
            // 每次展示时重读系统状态：外部（系统设置里）改动也能反映到开关
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private func setLaunchAtLogin(_ enable: Bool) {
        let currentlyEnabled = SMAppService.mainApp.status == .enabled
        guard enable != currentlyEnabled else { return }  // 防错误回滚时递归触发
        do {
            if enable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            errorText = nil
        } catch {
            errorText = L("general.launchAtLogin.error")
            launchAtLogin = currentlyEnabled  // 回滚开关显示
        }
    }
}
