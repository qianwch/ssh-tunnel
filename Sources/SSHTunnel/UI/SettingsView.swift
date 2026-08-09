import SwiftUI

/// 设置窗口：隧道 / 通用 两个 Tab（设计文档 §8 配置窗口）
struct SettingsView: View {
    @EnvironmentObject private var manager: TunnelManager

    var body: some View {
        TabView {
            TunnelsSettingsTab()
                .tabItem { Text(L("settings.tab.tunnels")) }
            GeneralSettingsView()
                .tabItem { Text(L("settings.tab.general")) }
        }
        .frame(width: 720, height: 480)
    }
}

/// 隧道 Tab：左侧列表 + 增删按钮，右侧选中隧道的编辑表单
private struct TunnelsSettingsTab: View {
    @EnvironmentObject private var manager: TunnelManager
    @State private var selection: UUID?

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    ForEach(manager.controllers, id: \.config.id) { controller in
                        TunnelListRow(controller: controller)
                            .tag(controller.config.id)
                    }
                }
                Divider()
                HStack(spacing: 12) {
                    Button(action: addTunnel) {
                        Image(systemName: "plus")
                    }
                    .help(L("settings.add"))
                    Button(action: removeSelected) {
                        Image(systemName: "minus")
                    }
                    .disabled(selection == nil)
                    .help(L("settings.remove"))
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(8)
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 190)
        } detail: {
            if let id = selection,
                let controller = manager.controllers.first(where: { $0.config.id == id })
            {
                TunnelFormView(controller: controller)
                    .id(id)  // 切换选中项时重建表单（重新装载草稿）
            } else {
                Text(L("settings.selectPrompt"))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func addTunnel() {
        var config = TunnelConfig()
        config.name = L("tunnel.newName")
        manager.addTunnel(config)
        selection = config.id
    }

    private func removeSelected() {
        guard let id = selection else { return }
        selection = nil
        manager.deleteTunnel(id: id)  // 内部已断开连接并清理钥匙串
    }
}

/// 侧栏行：状态色点 + 名称
private struct TunnelListRow: View {
    @ObservedObject var controller: TunnelController

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(stateColor)
                .frame(width: 8, height: 8)
            Text(controller.config.name.isEmpty ? L("tunnel.unnamed") : controller.config.name)
                .lineLimit(1)
        }
    }

    private var stateColor: Color {
        switch controller.state {
        case .disconnected: return .gray
        case .connecting, .reconnecting: return .yellow
        case .connected: return .green
        case .error: return .red
        }
    }
}
