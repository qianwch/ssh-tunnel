import Combine
import Foundation

// MARK: - Scheduling abstraction (testable delayed tasks)

protocol SchedulerCancellable {
    func cancel()
}

protocol Scheduling {
    /// Executes after a delay; returns a cancellable token. work runs on the main actor.
    @discardableResult
    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void)
        -> SchedulerCancellable
}

/// Production implementation: DispatchQueue.main.asyncAfter
struct MainQueueScheduler: Scheduling {
    private final class Token: SchedulerCancellable {
        let item: DispatchWorkItem
        init(item: DispatchWorkItem) { self.item = item }
        func cancel() { item.cancel() }
    }

    @discardableResult
    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void)
        -> SchedulerCancellable
    {
        let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return Token(item: item)
    }
}

// MARK: - Tunnel state machine (design doc §6/§7)
//
// disconnected ─connect()→ connecting ─port listening→ connected ─process exit→ reconnecting (backoff)
// Fast failures (auth / port in use / host key changed) → error, no more auto-reconnect; manual disconnect → disconnected.

@MainActor
final class TunnelController: ObservableObject {
    /// Port polling interval
    private static let portPollInterval: TimeInterval = 0.5
    /// Reconnect counter resets after connected stays stable for this duration
    private static let stabilityPeriod: TimeInterval = 30
    /// Grace period between SIGTERM and SIGKILL after a manual disconnect
    private static let killGrace: TimeInterval = 3
    /// Fallback timeout for reconnect() waiting on the old process to exit
    private static let reconnectExitGrace: TimeInterval = 4

    @Published private(set) var state: TunnelState = .disconnected
    @Published private(set) var config: TunnelConfig

    private let launcher: ProcessLaunching
    private let registry: ProcessRegistry
    private let portProbe: (UInt16) -> Bool
    private let scheduler: Scheduling
    private let processProbe: ProcessProbing

    private var handle: TunnelProcessHandle?
    /// Current reconnect attempt (resets after connected stays stable for 30s)
    private var attempt = 0
    private var networkAvailable = true
    private var pendingRetry: SchedulerCancellable?
    private var portPollTimer: SchedulerCancellable?
    private var stabilityTimer: SchedulerCancellable?
    /// reconnect() is waiting for the old process to exit (repeated reconnect() calls in this window are idempotently ignored)
    private var waitingForOldExit = false

    init(
        config: TunnelConfig,
        launcher: ProcessLaunching = DefaultProcessLauncher(),
        registry: ProcessRegistry = ProcessRegistry(
            probe: SysctlProcessProbe(), dataDir: AppPaths.dataDir),
        portProbe: @escaping (UInt16) -> Bool = { PortProbe.isListening(port: $0) },
        scheduler: Scheduling = MainQueueScheduler(),
        processProbe: ProcessProbing = SysctlProcessProbe()
    ) {
        self.config = config
        self.launcher = launcher
        self.registry = registry
        self.portProbe = portProbe
        self.scheduler = scheduler
        self.processProbe = processProbe
    }

    // MARK: - Public operations

    func connect() {
        switch state {
        case .disconnected, .error:
            break
        default:
            return  // idempotently ignored while connecting/connected/reconnecting
        }
        attempt = 0
        state = .connecting
        startProcess()
    }

    func disconnect() {
        cancelAllTimers()
        waitingForOldExit = false
        attempt = 0
        if let h = handle {
            handle = nil
            h.terminate()
            // Follow up with SIGKILL after a 3-second grace period (the handle does not signal an already-exited process)
            scheduler.schedule(after: Self.killGrace) { h.kill9() }
        }
        try? registry.unregister(tunnelID: config.id)
        state = .disconnected
    }

    /// Disconnects and reconnects; if the old process is still alive, waits for it to actually exit (4-second fallback timeout) before launching a new one,
    /// so that an old ssh still holding the listening port does not cause "Address already in use" to be misclassified as error(.portInUse).
    func reconnect() {
        // Repeated reconnect() calls in the wait window are idempotently ignored: handle is already nil here,
        // and without this guard it would disconnect+connect immediately, bypassing the wait and reintroducing the unreleased-port race.
        if waitingForOldExit, state == .connecting, handle == nil {
            return
        }
        guard let old = handle else {
            disconnect()
            connect()
            return
        }
        disconnect()  // SIGTERM the old process, unregister, cancel all timers (and clear the waiting flag)
        attempt = 0
        state = .connecting
        waitingForOldExit = true
        // Launch after the old process exits or the fallback timeout fires (whichever comes first);
        // state/handle guards: abandon this delayed launch if the user manually disconnects or connects in the meantime.
        let proceed: @MainActor () -> Void = { [weak self] in
            guard let self, self.state == .connecting, self.handle == nil else { return }
            self.waitingForOldExit = false
            self.pendingRetry?.cancel()
            self.pendingRetry = nil
            self.startProcess()
        }
        // disconnect() already set handle to nil, so a late handleExit from the old handle is ignored by the identity check;
        // here we rewire its exit event to trigger the restart (the handle delivers the callback immediately for an already-exited process).
        old.onExit = { _ in MainActor.assumeIsolated { proceed() } }
        pendingRetry = scheduler.schedule(after: Self.reconnectExitGrace) { proceed() }
    }

    /// Adopts an existing process that passed reconcile verification: mark connected directly; exit events go through the normal reconnect path.
    /// For a dead pid, launcher.adopt delivers onExit (asynchronously), after which reconnection begins.
    func adopt(record: RunningRecord) {
        guard state == .disconnected, handle == nil else { return }
        let h = launcher.adopt(pid: record.pid)
        handle = h
        wireExit(of: h)
        attempt = 0
        becomeConnected()
    }

    /// Network restored: skip backoff and reconnect immediately
    func networkBecameAvailable() {
        networkAvailable = true
        guard case .reconnecting = state else { return }
        pendingRetry?.cancel()
        pendingRetry = nil
        if handle == nil {
            startProcess()
        }
    }

    /// Network unreachable: pause retries (stay in reconnecting, wait for the network to come back)
    func networkLost() {
        networkAvailable = false
        pendingRetry?.cancel()
        pendingRetry = nil
    }

    /// Updates the config (whether to reconnect is up to the caller; takes effect on the next connection)
    func updateConfig(_ newConfig: TunnelConfig) {
        config = newConfig
    }

    // MARK: - Internal transitions

    /// Launches the ssh process and registers it; then polls the local port to determine connected
    private func startProcess() {
        let (argv, env) = SSHCommandBuilder.build(config: config)
        let h: TunnelProcessHandle
        do {
            h = try launcher.launch(argv: argv, env: env)
        } catch {
            // Launch failed (e.g. ssh binary missing): visible error state, no auto-reconnect (design doc §9)
            cancelAllTimers()
            state = .error(.launchFailed)
            return
        }
        handle = h
        // Prefer the real process start time for registration (adoption verification depends on it); fall back to now if probing fails
        let startTime = processProbe.info(pid: h.pid)?.startTime ?? Date()
        try? registry.register(
            RunningRecord(tunnelID: config.id, pid: h.pid, startTime: startTime, argv: argv))
        wireExit(of: h)
        schedulePortPoll()
    }

    private func wireExit(of h: TunnelProcessHandle) {
        // weak h: the handle's own onExit closure does not form a strong reference cycle;
        // after a manual disconnect handle is set to nil, and a late exit callback is ignored by the identity check.
        h.onExit = { [weak self, weak h] _ in
            MainActor.assumeIsolated {
                guard let self, let h else { return }
                self.handleExit(of: h)
            }
        }
    }

    private func handleExit(of h: TunnelProcessHandle) {
        guard h === handle else { return }  // late/stale callback
        handle = nil
        cancelAllTimers()
        try? registry.unregister(tunnelID: config.id)
        let kind = StderrClassifier.classify(h.stderrTail)
        if kind == .transient {
            scheduleReconnect()
        } else {
            state = .error(kind)  // fast failure: stop auto-reconnect
        }
    }

    private func scheduleReconnect() {
        attempt += 1
        state = .reconnecting(attempt: attempt)
        guard networkAvailable else { return }  // network unreachable: wait for networkBecameAvailable
        pendingRetry = scheduler.schedule(after: Backoff.delay(attempt: attempt - 1)) {
            [weak self] in
            guard let self else { return }
            self.pendingRetry = nil
            self.startProcess()
        }
    }

    /// Probes the local port every 500ms; keeps waiting while the process is alive (spec: keep waiting as long as the process has not exited)
    private func schedulePortPoll() {
        portPollTimer = scheduler.schedule(after: Self.portPollInterval) { [weak self] in
            guard let self, self.handle != nil else { return }
            if self.portProbe(UInt16(clamping: self.config.localPort)) {
                self.becomeConnected()
            } else {
                self.schedulePortPoll()
            }
        }
    }

    private func becomeConnected() {
        portPollTimer?.cancel()
        portPollTimer = nil
        state = .connected
        // Stability timer: reconnect counter resets after connected holds for 30s
        stabilityTimer?.cancel()
        stabilityTimer = scheduler.schedule(after: Self.stabilityPeriod) { [weak self] in
            self?.attempt = 0
            self?.stabilityTimer = nil
        }
    }

    private func cancelAllTimers() {
        pendingRetry?.cancel()
        pendingRetry = nil
        portPollTimer?.cancel()
        portPollTimer = nil
        stabilityTimer?.cancel()
        stabilityTimer = nil
    }
}
