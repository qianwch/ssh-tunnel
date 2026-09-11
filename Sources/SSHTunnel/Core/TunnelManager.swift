import Combine
import Darwin
import Foundation

/// Aggregate manager: owns all TunnelControllers and handles config persistence, startup adoption,
/// network-awareness dispatch, and process cleanup on exit (design doc §7).
@MainActor
final class TunnelManager: ObservableObject {
    /// Production singleton; init accepts injected dependencies for testing
    static let shared = TunnelManager()

    @Published private(set) var controllers: [TunnelController] = []

    /// Subscriptions forwarding controller state changes (key = tunnel id):
    /// even when the controllers array itself does not change, a single controller's state change must still drive
    /// the manager's objectWillChange (the menu bar icon binds to aggregateIcon).
    private var stateSubscriptions: [UUID: AnyCancellable] = [:]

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

    // MARK: - Startup

    /// App startup: read config → build controllers → reconcile and adopt live processes → launch autoConnect → start network monitoring
    func bootstrap() {
        stateSubscriptions.removeAll()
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

    /// Updates the config and persists it; if the tunnel is already connected, whether to reconnect immediately is up to
    /// the caller (UI), which may call `reconnect(id:)`; otherwise it takes effect on the next connection.
    func updateTunnel(_ config: TunnelConfig) {
        guard let controller = controller(id: config.id) else { return }
        controller.updateConfig(config)
        persist()
    }

    /// Delete: disconnect first, then remove the Keychain entry, then persist
    func deleteTunnel(id: UUID) {
        guard let index = controllers.firstIndex(where: { $0.config.id == id }) else { return }
        controllers[index].disconnect()
        try? keychain.delete(id: id)
        stateSubscriptions.removeValue(forKey: id)
        controllers.remove(at: index)
        persist()
    }

    // MARK: - Connection operations

    func connect(id: UUID) {
        controller(id: id)?.connect()
    }

    func disconnect(id: UUID) {
        controller(id: id)?.disconnect()
    }

    func reconnect(id: UUID) {
        // The controller waits for the old process to exit before launching, avoiding the unreleased-port race
        controller(id: id)?.reconnect()
    }

    func disconnectAll() {
        for controller in controllers {
            controller.disconnect()
        }
    }

    // MARK: - Exit cleanup

    /// Synchronous blocking cleanup on app exit (called from applicationShouldTerminate):
    /// SIGTERM all managed processes → poll liveness for up to 3 seconds → SIGKILL survivors → clear the registry.
    func shutdownAll() {
        networkMonitor.stop()
        let pids = registry.allPIDs()

        // Disconnect via controller handles (includes unregistering and state reset)
        for controller in controllers {
            controller.disconnect()
        }
        // Fallback: send SIGTERM to every pid in the registry (harmless for already-exited ones)
        for pid in pids {
            _ = Darwin.kill(pid, SIGTERM)
        }

        // Poll liveness for up to 3 seconds
        let deadline = Date().addingTimeInterval(3)
        var survivors = pids.filter { processProbe.info(pid: $0) != nil }
        while !survivors.isEmpty && Date() < deadline {
            usleep(100_000)
            survivors = survivors.filter { processProbe.info(pid: $0) != nil }
        }
        for pid in survivors {
            _ = Darwin.kill(pid, SIGKILL)
        }

        // Clear running.json (disconnect already unregistered each entry; this is a fallback)
        for controller in controllers {
            try? registry.unregister(tunnelID: controller.config.id)
        }
    }

    // MARK: - UI aggregation

    /// Menu bar icon (SF Symbol):
    /// - any tunnel in error → "exclamationmark.shield" (errors take priority; they need the user's attention most)
    /// - no tunnels or all disconnected → "lock.slash"
    /// - all active (non-disconnected) tunnels connected → "lock.fill"
    /// - otherwise (some connecting/reconnecting) → "lock"
    var aggregateIcon: String {
        Self.aggregateIcon(for: controllers.map(\.state))
    }

    /// Pure function version (unit-testable)
    nonisolated static func aggregateIcon(for states: [TunnelState]) -> String {
        if states.contains(where: { if case .error = $0 { return true } else { return false } }) {
            return "exclamationmark.shield"
        }
        let active = states.filter { $0 != .disconnected }
        if active.isEmpty {
            return "lock.slash"
        }
        return active.allSatisfy { $0 == .connected } ? "lock.fill" : "lock"
    }

    // MARK: - Private

    private func makeController(_ config: TunnelConfig) -> TunnelController {
        let controller = TunnelController(
            config: config,
            launcher: launcher,
            registry: registry,
            scheduler: scheduler,
            processProbe: processProbe
        )
        // Forward controller changes (state etc.) to the manager to drive the menu bar icon refresh
        stateSubscriptions[config.id] = controller.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
        return controller
    }

    private func controller(id: UUID) -> TunnelController? {
        controllers.first { $0.config.id == id }
    }

    private func persist() {
        try? configStore.save(controllers.map(\.config))
    }
}
