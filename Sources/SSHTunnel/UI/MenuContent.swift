import AppKit
import SwiftUI

/// 菜单栏下拉菜单内容（设计文档 §8）：
/// 每条隧道一行（状态圆点 + 名称 + 状态文案，点击切换连接/断开；error 附一行原因），
/// 底部：全部断开 / 设置… / 退出。
/// 默认 menu 样式下仅使用 Button/Text/Divider，保证可渲染为原生菜单项。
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

/// 单条隧道菜单行；@ObservedObject 使 state 变化即时刷新菜单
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

    /// 状态圆点：灰=断开 / 黄=连接中·重连中 / 绿=已连接 / 红=错误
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
