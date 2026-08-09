import SwiftUI

/// 设置窗口占位（Task 9 实现完整表单）
struct SettingsView: View {
    @EnvironmentObject private var manager: TunnelManager

    var body: some View {
        Text(L("settings.title"))
            .padding(40)
    }
}
