import Combine
import Foundation

// MARK: - 调度抽象（可测试的延时任务）

protocol SchedulerCancellable {
    func cancel()
}

protocol Scheduling {
    /// 延时执行；返回可取消令牌。work 在主 actor 上执行。
    @discardableResult
    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void)
        -> SchedulerCancellable
}

/// 生产实现：DispatchQueue.main.asyncAfter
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

// MARK: - 隧道状态机（设计文档 §6/§7）
//
// disconnected ─connect()→ connecting ─端口监听→ connected ─进程退出→ reconnecting（退避）
// 快速失败（认证/端口占用/主机密钥变更）→ error，不再自动重连；手动断开 → disconnected。

@MainActor
final class TunnelController: ObservableObject {
    /// 端口轮询间隔
    private static let portPollInterval: TimeInterval = 0.5
    /// connected 稳定该时长后重连计数归零
    private static let stabilityPeriod: TimeInterval = 30
    /// 手动断开后 SIGTERM → SIGKILL 的宽限
    private static let killGrace: TimeInterval = 3
    /// reconnect() 等待旧进程退出的超时兜底
    private static let reconnectExitGrace: TimeInterval = 4

    @Published private(set) var state: TunnelState = .disconnected
    @Published private(set) var config: TunnelConfig

    private let launcher: ProcessLaunching
    private let registry: ProcessRegistry
    private let portProbe: (UInt16) -> Bool
    private let scheduler: Scheduling
    private let processProbe: ProcessProbing

    private var handle: TunnelProcessHandle?
    /// 当前重连轮次（connected 稳定 30s 后归零）
    private var attempt = 0
    private var networkAvailable = true
    private var pendingRetry: SchedulerCancellable?
    private var portPollTimer: SchedulerCancellable?
    private var stabilityTimer: SchedulerCancellable?
    /// reconnect() 正在等待旧进程退出（此窗口内重复 reconnect() 幂等忽略）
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

    // MARK: - 公开操作

    func connect() {
        switch state {
        case .disconnected, .error:
            break
        default:
            return  // connecting/connected/reconnecting 下幂等忽略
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
            // 3 秒宽限后补 SIGKILL（句柄内部对已退出进程不发信号）
            scheduler.schedule(after: Self.killGrace) { h.kill9() }
        }
        try? registry.unregister(tunnelID: config.id)
        state = .disconnected
    }

    /// 断开并重连；若旧进程尚在，等它真正退出（超时兜底 4 秒）再拉起新进程，
    /// 避免旧 ssh 未释放监听端口导致 "Address already in use" 误判为 error(.portInUse)。
    func reconnect() {
        // 等待窗口内的重复 reconnect() 幂等忽略：此时 handle 已置 nil，
        // 若不拦截会立即 disconnect+connect，绕过等待、重现端口未释放竞态。
        if waitingForOldExit, state == .connecting, handle == nil {
            return
        }
        guard let old = handle else {
            disconnect()
            connect()
            return
        }
        disconnect()  // SIGTERM 旧进程、注销登记、取消全部计时器（并清等待标志）
        attempt = 0
        state = .connecting
        waitingForOldExit = true
        // 旧进程退出或超时兜底（先到者生效）后再拉起；
        // state/handle 守卫：期间用户手动断开或连接则放弃本次延迟拉起。
        let proceed: @MainActor () -> Void = { [weak self] in
            guard let self, self.state == .connecting, self.handle == nil else { return }
            self.waitingForOldExit = false
            self.pendingRetry?.cancel()
            self.pendingRetry = nil
            self.startProcess()
        }
        // disconnect() 已把 handle 置 nil，旧句柄迟到的 handleExit 会被身份比对忽略，
        // 此处改接其退出事件用于触发重启（句柄对已退出进程会立即补发回调）。
        old.onExit = { _ in MainActor.assumeIsolated { proceed() } }
        pendingRetry = scheduler.schedule(after: Self.reconnectExitGrace) { proceed() }
    }

    /// 收养 reconcile 核验通过的既有进程：直接标记 connected，退出事件走正常重连路径。
    /// 已死 pid 由 launcher.adopt 补发 onExit（异步），随后进入重连。
    func adopt(record: RunningRecord) {
        guard state == .disconnected, handle == nil else { return }
        let h = launcher.adopt(pid: record.pid)
        handle = h
        wireExit(of: h)
        attempt = 0
        becomeConnected()
    }

    /// 网络恢复：跳过退避立即重连
    func networkBecameAvailable() {
        networkAvailable = true
        guard case .reconnecting = state else { return }
        pendingRetry?.cancel()
        pendingRetry = nil
        if handle == nil {
            startProcess()
        }
    }

    /// 网络不可达：暂停重试（保持 reconnecting，等待网络恢复）
    func networkLost() {
        networkAvailable = false
        pendingRetry?.cancel()
        pendingRetry = nil
    }

    /// 更新配置（是否重连由调用方决定，下次连接生效）
    func updateConfig(_ newConfig: TunnelConfig) {
        config = newConfig
    }

    // MARK: - 内部流转

    /// 拉起 ssh 进程并登记；随后轮询本地端口判定 connected
    private func startProcess() {
        let (argv, env) = SSHCommandBuilder.build(config: config)
        let h: TunnelProcessHandle
        do {
            h = try launcher.launch(argv: argv, env: env)
        } catch {
            // 拉起失败（如 ssh 二进制不存在）：可见错误态，不自动重连（设计文档 §9）
            cancelAllTimers()
            state = .error(.launchFailed)
            return
        }
        handle = h
        // 登记优先用真实进程启动时间（收养核验依赖），探测失败回退当前时间
        let startTime = processProbe.info(pid: h.pid)?.startTime ?? Date()
        try? registry.register(
            RunningRecord(tunnelID: config.id, pid: h.pid, startTime: startTime, argv: argv))
        wireExit(of: h)
        schedulePortPoll()
    }

    private func wireExit(of h: TunnelProcessHandle) {
        // weak h：句柄自身的 onExit 闭包不构成强引用环；
        // 手动断开后 handle 置 nil，迟到的退出回调经身份比对被忽略。
        h.onExit = { [weak self, weak h] _ in
            MainActor.assumeIsolated {
                guard let self, let h else { return }
                self.handleExit(of: h)
            }
        }
    }

    private func handleExit(of h: TunnelProcessHandle) {
        guard h === handle else { return }  // 迟到/陈旧回调
        handle = nil
        cancelAllTimers()
        try? registry.unregister(tunnelID: config.id)
        let kind = StderrClassifier.classify(h.stderrTail)
        if kind == .transient {
            scheduleReconnect()
        } else {
            state = .error(kind)  // 快速失败：停止自动重连
        }
    }

    private func scheduleReconnect() {
        attempt += 1
        state = .reconnecting(attempt: attempt)
        guard networkAvailable else { return }  // 网络不可达：等 networkBecameAvailable
        pendingRetry = scheduler.schedule(after: Backoff.delay(attempt: attempt - 1)) {
            [weak self] in
            guard let self else { return }
            self.pendingRetry = nil
            self.startProcess()
        }
    }

    /// 每 500ms 探测本地端口；进程存活期间持续等待（spec：进程未退出则继续等待）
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
        // 稳定期计时：connected 保持 30s 后重连计数归零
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
