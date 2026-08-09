import Combine
import XCTest

@testable import SSHTunnel

// MARK: - Mocks

/// 可手动触发退出、可设置 stderr 的进程句柄 mock
private final class HandleMock: TunnelProcessHandle {
    var pid: pid_t = 0
    var stderrTail: String = ""
    private(set) var terminateCount = 0
    private(set) var kill9Count = 0
    var onExit: ((Int32) -> Void)?

    func terminate() { terminateCount += 1 }
    func kill9() { kill9Count += 1 }
    /// 模拟进程退出（测试在主线程同步触发）
    func fireExit(_ code: Int32 = 255) { onExit?(code) }
}

private final class LauncherMock: ProcessLaunching {
    struct LaunchFailure: Error {}
    var nextPid: pid_t = 5000
    var failNextLaunch = false
    private(set) var launchedArgv: [[String]] = []
    private(set) var adoptedPids: [pid_t] = []
    /// 按拉起/收养顺序保存的句柄
    private(set) var handles: [HandleMock] = []

    func launch(argv: [String], env: [String: String]) throws -> TunnelProcessHandle {
        if failNextLaunch { throw LaunchFailure() }
        launchedArgv.append(argv)
        let h = HandleMock()
        h.pid = nextPid
        nextPid += 1
        handles.append(h)
        return h
    }

    func adopt(pid: pid_t) -> TunnelProcessHandle {
        adoptedPids.append(pid)
        let h = HandleMock()
        h.pid = pid
        handles.append(h)
        return h
    }
}

/// 记录延时任务、可手动触发的调度器 mock
private final class SchedulerMock: Scheduling {
    final class Token: SchedulerCancellable {
        var cancelled = false
        func cancel() { cancelled = true }
    }

    struct Entry {
        let delay: TimeInterval
        let work: @MainActor () -> Void
        let token: Token
        var fired = false
    }

    private(set) var entries: [Entry] = []

    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void)
        -> SchedulerCancellable
    {
        let token = Token()
        entries.append(Entry(delay: delay, work: work, token: token))
        return token
    }

    /// 未触发且未取消的任务下标
    var pendingIndices: [Int] {
        entries.indices.filter { !entries[$0].fired && !entries[$0].token.cancelled }
    }

    var pendingDelays: [TimeInterval] { pendingIndices.map { entries[$0].delay } }

    /// 触发指定下标的任务（已取消则不执行）
    @MainActor func fire(_ index: Int) {
        guard entries.indices.contains(index),
            !entries[index].fired, !entries[index].token.cancelled
        else { return }
        entries[index].fired = true
        entries[index].work()
    }

    /// 触发第一个匹配 delay 的待执行任务；返回是否触发
    @MainActor @discardableResult
    func fireFirstPending(delay: TimeInterval) -> Bool {
        guard let idx = pendingIndices.first(where: { entries[$0].delay == delay }) else {
            return false
        }
        fire(idx)
        return true
    }
}

/// 进程探测 mock（登记 startTime 用；默认查无此进程 → 回退 Date()）
private final class ProbeMock: ProcessProbing {
    var table: [pid_t: (startTime: Date, argv: [String])] = [:]
    func info(pid: pid_t) -> (startTime: Date, argv: [String])? { table[pid] }
}

// MARK: - Tests

@MainActor
final class TunnelControllerTests: XCTestCase {
    private var tempDir: URL!
    private var launcher: LauncherMock!
    private var scheduler: SchedulerMock!
    private var probe: ProbeMock!
    private var registry: ProcessRegistry!
    private var portListening = false

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TunnelControllerTests-\(UUID().uuidString)")
        launcher = LauncherMock()
        scheduler = SchedulerMock()
        probe = ProbeMock()
        registry = ProcessRegistry(probe: probe, dataDir: tempDir)
        portListening = false
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        launcher = nil
        scheduler = nil
        probe = nil
        registry = nil
        super.tearDown()
    }

    private func makeConfig() -> TunnelConfig {
        var c = TunnelConfig()
        c.name = "test"
        c.sshHost = "example.com"
        c.localPort = 2080
        return c
    }

    private func makeController(config: TunnelConfig? = nil) -> TunnelController {
        TunnelController(
            config: config ?? makeConfig(),
            launcher: launcher,
            registry: registry,
            portProbe: { [weak self] _ in self?.portListening ?? false },
            scheduler: scheduler,
            processProbe: probe
        )
    }

    /// connect() 并触发端口轮询直至 connected
    private func connectUntilConnected(_ c: TunnelController) {
        c.connect()
        portListening = true
        scheduler.fireFirstPending(delay: 0.5)
        XCTAssertEqual(c.state, .connected)
    }

    // MARK: 0. updateConfig 发布变更（设置窗口保存后侧栏/菜单需立即刷新）

    func testUpdateConfigPublishesChange() {
        let c = makeController()
        var fired = false
        let subscription = c.objectWillChange.sink { fired = true }
        var newConfig = c.config
        newConfig.name = "renamed"
        c.updateConfig(newConfig)
        XCTAssertTrue(fired, "updateConfig 应触发 objectWillChange，否则保存后侧栏/菜单不刷新")
        XCTAssertEqual(c.config.name, "renamed")
        _ = subscription
    }

    // MARK: 1. connect → connecting → 端口监听 → connected + 登记

    func testConnectTransitionsToConnectedWhenPortListens() {
        let c = makeController()
        c.connect()
        XCTAssertEqual(c.state, .connecting)
        XCTAssertEqual(launcher.launchedArgv.count, 1)
        // 已登记
        XCTAssertEqual(registry.allPIDs(), [launcher.handles[0].pid])

        // 端口未监听：继续轮询
        XCTAssertTrue(scheduler.fireFirstPending(delay: 0.5))
        XCTAssertEqual(c.state, .connecting)

        // 端口开始监听 → connected
        portListening = true
        XCTAssertTrue(scheduler.fireFirstPending(delay: 0.5))
        XCTAssertEqual(c.state, .connected)
        XCTAssertEqual(registry.allPIDs(), [launcher.handles[0].pid])
    }

    // MARK: 2. 退出 → 退避重连 1s, 2s, 4s

    func testExitSchedulesBackoffReconnects() {
        let c = makeController()
        connectUntilConnected(c)

        // 第一次退出 → reconnecting(1)，1s 后重试
        portListening = false
        launcher.handles[0].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 1))
        XCTAssertEqual(scheduler.pendingDelays, [1])
        // 退出后应从登记表移除
        XCTAssertEqual(registry.allPIDs(), [])

        // 触发重试 → 再次拉起，端口未监听时保持 reconnecting
        XCTAssertTrue(scheduler.fireFirstPending(delay: 1))
        XCTAssertEqual(launcher.launchedArgv.count, 2)

        // 第二次退出 → reconnecting(2)，2s
        launcher.handles[1].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 2))
        XCTAssertEqual(scheduler.pendingDelays, [2])

        // 第三次退出 → reconnecting(3)，4s
        XCTAssertTrue(scheduler.fireFirstPending(delay: 2))
        launcher.handles[2].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 3))
        XCTAssertEqual(scheduler.pendingDelays, [4])
    }

    // MARK: 3. 稳定 30s 后计数归零

    func testStabilityPeriodResetsAttemptCounter() {
        let c = makeController()
        connectUntilConnected(c)

        // 断一次并重连成功（attempt=1）
        portListening = false
        launcher.handles[0].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 1))
        XCTAssertTrue(scheduler.fireFirstPending(delay: 1))
        portListening = true
        XCTAssertTrue(scheduler.fireFirstPending(delay: 0.5))
        XCTAssertEqual(c.state, .connected)

        // 稳定期计时器（30s）触发 → 计数归零
        XCTAssertTrue(scheduler.fireFirstPending(delay: 30))

        // 再退出 → attempt 从 1 重新开始
        portListening = false
        launcher.handles[1].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 1))
        XCTAssertEqual(scheduler.pendingDelays, [1])
    }

    func testWithoutStabilityPeriodAttemptContinues() {
        let c = makeController()
        connectUntilConnected(c)

        portListening = false
        launcher.handles[0].fireExit()
        XCTAssertTrue(scheduler.fireFirstPending(delay: 1))
        portListening = true
        XCTAssertTrue(scheduler.fireFirstPending(delay: 0.5))
        XCTAssertEqual(c.state, .connected)

        // 未等到 30s 稳定期就再次退出 → attempt 累加为 2
        portListening = false
        launcher.handles[1].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 2))
        XCTAssertEqual(scheduler.pendingDelays, [2])
    }

    // MARK: 4. 快速失败：不再重连

    private func assertFastFail(stderr: String, kind: FailureKind, line: UInt = #line) {
        setUp()  // 每个子场景重置环境
        let c = makeController()
        connectUntilConnected(c)

        launcher.handles[0].stderrTail = stderr
        launcher.handles[0].fireExit()

        XCTAssertEqual(c.state, .error(kind), line: line)
        // 无任何重连任务（稳定期计时器随退出取消，也不应有新任务）
        XCTAssertEqual(scheduler.pendingDelays, [], line: line)
        XCTAssertEqual(registry.allPIDs(), [], line: line)
    }

    func testAuthFailureStopsReconnect() {
        assertFastFail(stderr: "user@host: Permission denied (publickey).", kind: .authFailed)
    }

    func testPortInUseStopsReconnect() {
        assertFastFail(
            stderr: "bind [127.0.0.1]:2080: Address already in use", kind: .portInUse)
    }

    func testHostKeyChangedStopsReconnect() {
        assertFastFail(
            stderr: "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!", kind: .hostKeyChanged)
    }

    func testLaunchFailureSetsVisibleErrorWithoutReconnect() {
        launcher.failNextLaunch = true
        let c = makeController()
        c.connect()

        // 拉起失败（如 ssh 二进制不存在）→ 可见错误态，不调度自动重连
        XCTAssertEqual(c.state, .error(.launchFailed))
        XCTAssertEqual(scheduler.pendingDelays, [])
        XCTAssertEqual(registry.allPIDs(), [])

        // error 态允许手动重试
        launcher.failNextLaunch = false
        c.connect()
        XCTAssertEqual(c.state, .connecting)
        XCTAssertEqual(launcher.launchedArgv.count, 1)
    }

    // MARK: 5. 手动断开

    func testDisconnectTerminatesAndIgnoresLateExit() {
        let c = makeController()
        connectUntilConnected(c)

        c.disconnect()
        XCTAssertEqual(c.state, .disconnected)
        XCTAssertEqual(launcher.handles[0].terminateCount, 1)
        XCTAssertEqual(registry.allPIDs(), [])

        // 迟到的退出回调不应触发重连
        launcher.handles[0].fireExit()
        XCTAssertEqual(c.state, .disconnected)
        XCTAssertEqual(scheduler.pendingDelays.filter { $0 != 3 }, [])
    }

    func testDisconnectSchedulesKill9AfterGracePeriod() {
        let c = makeController()
        connectUntilConnected(c)

        c.disconnect()
        // 3 秒宽限后补 SIGKILL（尽力而为）
        XCTAssertTrue(scheduler.fireFirstPending(delay: 3))
        XCTAssertEqual(launcher.handles[0].kill9Count, 1)
    }

    // MARK: 6. 收养

    func testAdoptSetsConnectedAndReconnectsOnExit() {
        let c = makeController()
        let record = RunningRecord(
            tunnelID: c.config.id, pid: 4321, startTime: Date(),
            argv: ["/usr/bin/ssh", "-N"])
        c.adopt(record: record)

        XCTAssertEqual(c.state, .connected)
        XCTAssertEqual(launcher.adoptedPids, [4321])

        // 收养进程退出 → 正常重连路径
        launcher.handles[0].fireExit(-1)
        XCTAssertEqual(c.state, .reconnecting(attempt: 1))
        XCTAssertEqual(scheduler.pendingDelays, [1])
    }

    // MARK: 6b. reconnect：等待旧进程退出后再拉起（避免端口未释放竞态）

    func testReconnectWaitsForOldProcessExitBeforeRelaunch() {
        let c = makeController()
        connectUntilConnected(c)

        c.reconnect()
        // 旧进程收到 SIGTERM，但新进程尚未拉起
        XCTAssertEqual(launcher.handles[0].terminateCount, 1)
        XCTAssertEqual(c.state, .connecting)
        XCTAssertEqual(launcher.launchedArgv.count, 1)

        // 旧进程真正退出 → 立即拉起新进程
        launcher.handles[0].fireExit()
        XCTAssertEqual(launcher.launchedArgv.count, 2)
        XCTAssertEqual(c.state, .connecting)

        // 超时兜底任务已取消，不会二次拉起
        XCTAssertFalse(scheduler.fireFirstPending(delay: 4))
        XCTAssertEqual(launcher.launchedArgv.count, 2)
    }

    func testReconnectTimeoutFallbackRelaunchesWhenOldProcessHangs() {
        let c = makeController()
        connectUntilConnected(c)

        c.reconnect()
        XCTAssertEqual(launcher.launchedArgv.count, 1)

        // 旧进程迟迟不退出 → 4 秒兜底后仍拉起新进程
        XCTAssertTrue(scheduler.fireFirstPending(delay: 4))
        XCTAssertEqual(launcher.launchedArgv.count, 2)
        XCTAssertEqual(c.state, .connecting)
    }

    func testReconnectAbortsWhenUserDisconnectsDuringWait() {
        let c = makeController()
        connectUntilConnected(c)

        c.reconnect()
        c.disconnect()  // 等待窗口内用户手动断开
        launcher.handles[0].fireExit()
        XCTAssertEqual(c.state, .disconnected)
        XCTAssertEqual(launcher.launchedArgv.count, 1)  // 不再拉起
    }

    func testDuplicateReconnectDuringWaitIsIgnored() {
        let c = makeController()
        connectUntilConnected(c)

        c.reconnect()
        XCTAssertEqual(launcher.handles[0].terminateCount, 1)
        XCTAssertEqual(c.state, .connecting)
        XCTAssertEqual(launcher.launchedArgv.count, 1)

        // 等待窗口内重复 reconnect()：幂等忽略，不得绕过等待立即拉起
        c.reconnect()
        XCTAssertEqual(launcher.launchedArgv.count, 1)
        XCTAssertEqual(c.state, .connecting)

        // 旧进程真正退出 → 只拉起一个新进程
        launcher.handles[0].fireExit()
        XCTAssertEqual(launcher.launchedArgv.count, 2)

        // 超时兜底任务已取消，不会再次拉起
        XCTAssertFalse(scheduler.fireFirstPending(delay: 4))
        XCTAssertEqual(launcher.launchedArgv.count, 2)
    }

    func testReconnectWhenDisconnectedJustConnects() {
        let c = makeController()
        c.reconnect()
        XCTAssertEqual(c.state, .connecting)
        XCTAssertEqual(launcher.launchedArgv.count, 1)
    }

    // MARK: 7. 网络事件

    func testNetworkBecameAvailableRetriesImmediately() {
        let c = makeController()
        connectUntilConnected(c)

        portListening = false
        launcher.handles[0].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 1))
        let retryIdx = scheduler.pendingIndices.first
        XCTAssertNotNil(retryIdx)

        c.networkBecameAvailable()
        // 原退避任务被取消，立即重新拉起
        XCTAssertTrue(scheduler.entries[retryIdx!].token.cancelled)
        XCTAssertEqual(launcher.launchedArgv.count, 2)
        XCTAssertEqual(c.state, .reconnecting(attempt: 1))
    }

    func testNetworkLostCancelsPendingRetry() {
        let c = makeController()
        connectUntilConnected(c)

        portListening = false
        launcher.handles[0].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 1))

        c.networkLost()
        // 退避任务被取消：保持 reconnecting，不再拉起
        XCTAssertEqual(scheduler.pendingDelays, [])
        XCTAssertFalse(scheduler.fireFirstPending(delay: 1))
        XCTAssertEqual(launcher.launchedArgv.count, 1)
        XCTAssertEqual(c.state, .reconnecting(attempt: 1))

        // 网络断开期间进程退出 → 不调度重试，等网络恢复
        // （此场景下句柄已退出，无新任务）
        c.networkBecameAvailable()
        XCTAssertEqual(launcher.launchedArgv.count, 2)
    }

    // MARK: 8. 连接超时窗口：进程存活则持续等待

    func testStaysConnectingWhilePortNeverListensAndProcessAlive() {
        let c = makeController()
        c.connect()

        // 模拟远超 20 秒窗口的轮询（50 次 × 500ms = 25s），进程未退出
        for _ in 0..<50 {
            XCTAssertTrue(scheduler.fireFirstPending(delay: 0.5))
            XCTAssertEqual(c.state, .connecting)
        }
        // 无任何非轮询任务被调度（无假转移、无重连）
        XCTAssertEqual(scheduler.pendingDelays, [0.5])
        XCTAssertEqual(launcher.launchedArgv.count, 1)
    }
}
