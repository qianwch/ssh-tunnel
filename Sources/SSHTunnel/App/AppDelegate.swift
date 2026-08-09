import AppKit
import Foundation

/// 应用生命周期：启动 bootstrap（收养/自动连接），退出统一走 shutdownAll 清理 ssh 子进程。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var sigtermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 菜单栏应用：不出现在 Dock（Info.plist LSUIElement 之外的兜底）
        NSApp.setActivationPolicy(.accessory)
        TunnelManager.shared.bootstrap()

        // SIGTERM（注销/关机/launchd 终止）走与菜单「退出」一致的清理路径
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated {
                NSApp.terminate(nil)  // 触发 applicationShouldTerminate → shutdownAll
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
