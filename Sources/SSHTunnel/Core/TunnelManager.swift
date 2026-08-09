import Combine
import Darwin
import Foundation

/// 聚合管理器：持有全部 TunnelController，负责配置持久化、启动收养、
/// 网络感知分发与退出时的进程清理（设计文档 §7）。
@MainActor
final class TunnelManager: ObservableObject {
    /// 生产单例；init 可注入依赖以便测试
    static let shared = TunnelManager()

    @Published private(set) var controllers: [TunnelController] = []

    private let configStore: ConfigStore
    private let keychain: KeychainStore
    private let launcher: ProcessLaunching
    private let registry: ProcessRegistry
    private let processProbe: ProcessProbing
    private let scheduler: Scheduling
    private let networkMonitor: NetworkMonitor

    init(
        configStore: ConfigStore = ConfigStore(),
        keychain: KeychainStore = KeychainStore(),
        launcher: ProcessLaunching = DefaultProcessLauncher(),
        processProbe: ProcessProbing = SysctlProcessProbe(),
        scheduler: Scheduling = MainQueueScheduler(),
        networkMonitor: NetworkMonitor = NetworkMonitor(),
        dataDir: URL = AppPaths.dataDir
    ) {
        self.configStore = configStore
        self.keychain = keychain
        self.launcher = launcher
        self.processProbe = processProbe
        self.scheduler = scheduler
        self.networkMonitor = networkMonitor
        self.registry = ProcessRegistry(probe: processProbe, dataDir: dataDir)
    }

    // MARK: - 启动

    /// 应用启动：读配置 → 建控制器 → reconcile 收养存活进程 → autoConnect 拉起 → 网络监听
    func bootstrap() {
        controllers = configStore.load().map(makeController)

        let adoptable = registry.reconcile()
        for controller in controllers {
            if let record = adoptable[controller.config.id] {
                controller.adopt(record: record)
            } else if controller.config.autoConnect {
                controller.connect()
            }
        }

        networkMonitor.onChange = { [weak self] satisfied in
            MainActor.assumeIsolated {
                guard let self else { return }
                for controller in self.controllers {
                    satisfied
                        ? controller.networkBecameAvailable()
                        : controller.networkLost()
                }
            }
        }
        networkMonitor.start()
    }

    // MARK: - CRUD

    func addTunnel(_ config: TunnelConfig) {
        controllers.append(makeController(config))
        persist()
    }

    /// 更新配置并持久化；若该隧道已连接，是否立即重连由调用方（UI）
    /// 决定，可调用 `reconnect(id:)`，否则下次连接生效。
    func updateTunnel(_ config: TunnelConfig) {
        guard let controller = controller(id: config.id) else { return }
        controller.updateConfig(config)
        persist()
    }

    /// 删除：先断开，再删钥匙串条目，最后持久化
    func deleteTunnel(id: UUID) {
        guard let index = controllers.firstIndex(where: { $0.config.id == id }) else { return }
        controllers[index].disconnect()
        try? keychain.delete(id: id)
        controllers.remove(at: index)
        persist()
    }

    // MARK: - 连接操作

    func connect(id: UUID) {
        controller(id: id)?.connect()
    }

    func disconnect(id: UUID) {
        controller(id: id)?.disconnect()
    }

    func reconnect(id: UUID) {
        guard let controller = controller(id: id) else { return }
        controller.disconnect()
        controller.connect()
    }

    func disconnectAll() {
        for controller in controllers {
            controller.disconnect()
        }
    }

    // MARK: - 退出清理

    /// 应用退出时同步阻塞清理（applicationShouldTerminate 调用）：
    /// SIGTERM 全部受管进程 → 最多 3 秒轮询存活 → SIGKILL 幸存者 → 清空登记。
    func shutdownAll() {
        networkMonitor.stop()
        let pids = registry.allPIDs()

        // 经控制器句柄断开（含登记注销、状态复位）
        for controller in controllers {
            controller.disconnect()
        }
        // 兜底：登记表中所有 pid 统一补发 SIGTERM（已退出者无害）
        for pid in pids {
            _ = Darwin.kill(pid, SIGTERM)
        }

        // 轮询存活，最多 3 秒
        let deadline = Date().addingTimeInterval(3)
        var survivors = pids.filter { processProbe.info(pid: $0) != nil }
        while !survivors.isEmpty && Date() < deadline {
            usleep(100_000)
            survivors = survivors.filter { processProbe.info(pid: $0) != nil }
        }
        for pid in survivors {
            _ = Darwin.kill(pid, SIGKILL)
        }

        // 清空 running.json（disconnect 已逐条注销，此处兜底）
        for controller in controllers {
            try? registry.unregister(tunnelID: controller.config.id)
        }
    }

    // MARK: - UI 聚合

    /// 菜单栏图标（SF Symbol）：
    /// - 任一隧道 error → "exclamationmark.shield"
    /// - 无隧道或全部 disconnected → "lock.slash"
    /// - 活跃隧道全部 connected → "lock.fill"
    /// - 其余（有 connecting/reconnecting）→ "lock"
    var aggregateIcon: String {
        let states = controllers.map(\.state)
        if states.contains(where: { if case .error = $0 { return true } else { return false } }) {
            return "exclamationmark.shield"
        }
        let active = states.filter { $0 != .disconnected }
        if active.isEmpty {
            return "lock.slash"
        }
        return active.allSatisfy { $0 == .connected } ? "lock.fill" : "lock"
    }

    // MARK: - 私有

    private func makeController(_ config: TunnelConfig) -> TunnelController {
        TunnelController(
            config: config,
            launcher: launcher,
            registry: registry,
            scheduler: scheduler,
            processProbe: processProbe
        )
    }

    private func controller(id: UUID) -> TunnelController? {
        controllers.first { $0.config.id == id }
    }

    private func persist() {
        try? configStore.save(controllers.map(\.config))
    }
}
