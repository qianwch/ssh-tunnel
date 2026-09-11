import Combine
import XCTest

@testable import SSHTunnel

// MARK: - Mocks

/// Process handle mock with manually triggerable exit and settable stderr
private final class HandleMock: TunnelProcessHandle {
    var pid: pid_t = 0
    var stderrTail: String = ""
    private(set) var terminateCount = 0
    private(set) var kill9Count = 0
    var onExit: ((Int32) -> Void)?

    func terminate() { terminateCount += 1 }
    func kill9() { kill9Count += 1 }
    /// Simulates process exit (tests trigger it synchronously on the main thread)
    func fireExit(_ code: Int32 = 255) { onExit?(code) }
}

private final class LauncherMock: ProcessLaunching {
    struct LaunchFailure: Error {}
    var nextPid: pid_t = 5000
    var failNextLaunch = false
    private(set) var launchedArgv: [[String]] = []
    private(set) var adoptedPids: [pid_t] = []
    /// Handles stored in launch/adoption order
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

/// Scheduler mock that records delayed tasks and lets tests fire them manually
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

    /// Indices of tasks that are neither fired nor cancelled
    var pendingIndices: [Int] {
        entries.indices.filter { !entries[$0].fired && !entries[$0].token.cancelled }
    }

    var pendingDelays: [TimeInterval] { pendingIndices.map { entries[$0].delay } }

    /// Fires the task at the given index (no-op if cancelled)
    @MainActor func fire(_ index: Int) {
        guard entries.indices.contains(index),
            !entries[index].fired, !entries[index].token.cancelled
        else { return }
        entries[index].fired = true
        entries[index].work()
    }

    /// Fires the first pending task matching delay; returns whether one was fired
    @MainActor @discardableResult
    func fireFirstPending(delay: TimeInterval) -> Bool {
        guard let idx = pendingIndices.first(where: { entries[$0].delay == delay }) else {
            return false
        }
        fire(idx)
        return true
    }
}

/// Process probe mock (used for the registered startTime; by default no process is found → falls back to Date())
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

    /// Calls connect() and drives port polling until connected
    private func connectUntilConnected(_ c: TunnelController) {
        c.connect()
        portListening = true
        scheduler.fireFirstPending(delay: 0.5)
        XCTAssertEqual(c.state, .connected)
    }

    // MARK: 0. updateConfig publishes changes (sidebar/menu must refresh immediately after saving in the settings window)

    func testUpdateConfigPublishesChange() {
        let c = makeController()
        var fired = false
        let subscription = c.objectWillChange.sink { fired = true }
        var newConfig = c.config
        newConfig.name = "renamed"
        c.updateConfig(newConfig)
        XCTAssertTrue(fired, "updateConfig should fire objectWillChange; otherwise the sidebar/menu does not refresh after saving")
        XCTAssertEqual(c.config.name, "renamed")
        _ = subscription
    }

    // MARK: 1. connect → connecting → port listening → connected + registered

    func testConnectTransitionsToConnectedWhenPortListens() {
        let c = makeController()
        c.connect()
        XCTAssertEqual(c.state, .connecting)
        XCTAssertEqual(launcher.launchedArgv.count, 1)
        // Registered
        XCTAssertEqual(registry.allPIDs(), [launcher.handles[0].pid])

        // Port not listening yet: keep polling
        XCTAssertTrue(scheduler.fireFirstPending(delay: 0.5))
        XCTAssertEqual(c.state, .connecting)

        // Port starts listening → connected
        portListening = true
        XCTAssertTrue(scheduler.fireFirstPending(delay: 0.5))
        XCTAssertEqual(c.state, .connected)
        XCTAssertEqual(registry.allPIDs(), [launcher.handles[0].pid])
    }

    // MARK: 2. Exit → backoff reconnect 1s, 2s, 4s

    func testExitSchedulesBackoffReconnects() {
        let c = makeController()
        connectUntilConnected(c)

        // First exit → reconnecting(1), retry after 1s
        portListening = false
        launcher.handles[0].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 1))
        XCTAssertEqual(scheduler.pendingDelays, [1])
        // Should be removed from the registry after exit
        XCTAssertEqual(registry.allPIDs(), [])

        // Fire the retry → launched again; stays reconnecting while the port is not listening
        XCTAssertTrue(scheduler.fireFirstPending(delay: 1))
        XCTAssertEqual(launcher.launchedArgv.count, 2)

        // Second exit → reconnecting(2), 2s
        launcher.handles[1].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 2))
        XCTAssertEqual(scheduler.pendingDelays, [2])

        // Third exit → reconnecting(3), 4s
        XCTAssertTrue(scheduler.fireFirstPending(delay: 2))
        launcher.handles[2].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 3))
        XCTAssertEqual(scheduler.pendingDelays, [4])
    }

    // MARK: 3. Attempt counter resets after 30s of stability

    func testStabilityPeriodResetsAttemptCounter() {
        let c = makeController()
        connectUntilConnected(c)

        // Drop once and reconnect successfully (attempt=1)
        portListening = false
        launcher.handles[0].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 1))
        XCTAssertTrue(scheduler.fireFirstPending(delay: 1))
        portListening = true
        XCTAssertTrue(scheduler.fireFirstPending(delay: 0.5))
        XCTAssertEqual(c.state, .connected)

        // Stability timer (30s) fires → counter resets
        XCTAssertTrue(scheduler.fireFirstPending(delay: 30))

        // Exit again → attempt restarts from 1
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

        // Exits again before the 30s stability window → attempt accumulates to 2
        portListening = false
        launcher.handles[1].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 2))
        XCTAssertEqual(scheduler.pendingDelays, [2])
    }

    // MARK: 4. Fast failure: no more reconnects

    private func assertFastFail(stderr: String, kind: FailureKind, line: UInt = #line) {
        setUp()  // reset the environment for each sub-scenario
        let c = makeController()
        connectUntilConnected(c)

        launcher.handles[0].stderrTail = stderr
        launcher.handles[0].fireExit()

        XCTAssertEqual(c.state, .error(kind), line: line)
        // No reconnect tasks at all (the stability timer is cancelled on exit, and no new task should appear)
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

        // Launch failure (e.g. ssh binary missing) → visible error state, no automatic reconnect scheduled
        XCTAssertEqual(c.state, .error(.launchFailed))
        XCTAssertEqual(scheduler.pendingDelays, [])
        XCTAssertEqual(registry.allPIDs(), [])

        // The error state allows manual retry
        launcher.failNextLaunch = false
        c.connect()
        XCTAssertEqual(c.state, .connecting)
        XCTAssertEqual(launcher.launchedArgv.count, 1)
    }

    // MARK: 5. Manual disconnect

    func testDisconnectTerminatesAndIgnoresLateExit() {
        let c = makeController()
        connectUntilConnected(c)

        c.disconnect()
        XCTAssertEqual(c.state, .disconnected)
        XCTAssertEqual(launcher.handles[0].terminateCount, 1)
        XCTAssertEqual(registry.allPIDs(), [])

        // A late exit callback must not trigger a reconnect
        launcher.handles[0].fireExit()
        XCTAssertEqual(c.state, .disconnected)
        XCTAssertEqual(scheduler.pendingDelays.filter { $0 != 3 }, [])
    }

    func testDisconnectSchedulesKill9AfterGracePeriod() {
        let c = makeController()
        connectUntilConnected(c)

        c.disconnect()
        // SIGKILL after a 3-second grace period (best effort)
        XCTAssertTrue(scheduler.fireFirstPending(delay: 3))
        XCTAssertEqual(launcher.handles[0].kill9Count, 1)
    }

    // MARK: 6. Adoption

    func testAdoptSetsConnectedAndReconnectsOnExit() {
        let c = makeController()
        let record = RunningRecord(
            tunnelID: c.config.id, pid: 4321, startTime: Date(),
            argv: ["/usr/bin/ssh", "-N"])
        c.adopt(record: record)

        XCTAssertEqual(c.state, .connected)
        XCTAssertEqual(launcher.adoptedPids, [4321])

        // Adopted process exits → normal reconnect path
        launcher.handles[0].fireExit(-1)
        XCTAssertEqual(c.state, .reconnecting(attempt: 1))
        XCTAssertEqual(scheduler.pendingDelays, [1])
    }

    // MARK: 6b. reconnect: wait for the old process to exit before launching (avoids the port-not-yet-released race)

    func testReconnectWaitsForOldProcessExitBeforeRelaunch() {
        let c = makeController()
        connectUntilConnected(c)

        c.reconnect()
        // Old process received SIGTERM, but the new process is not launched yet
        XCTAssertEqual(launcher.handles[0].terminateCount, 1)
        XCTAssertEqual(c.state, .connecting)
        XCTAssertEqual(launcher.launchedArgv.count, 1)

        // Old process actually exits → new process launched immediately
        launcher.handles[0].fireExit()
        XCTAssertEqual(launcher.launchedArgv.count, 2)
        XCTAssertEqual(c.state, .connecting)

        // Timeout fallback task is cancelled; no second launch
        XCTAssertFalse(scheduler.fireFirstPending(delay: 4))
        XCTAssertEqual(launcher.launchedArgv.count, 2)
    }

    func testReconnectTimeoutFallbackRelaunchesWhenOldProcessHangs() {
        let c = makeController()
        connectUntilConnected(c)

        c.reconnect()
        XCTAssertEqual(launcher.launchedArgv.count, 1)

        // Old process never exits → new process still launched after the 4-second fallback
        XCTAssertTrue(scheduler.fireFirstPending(delay: 4))
        XCTAssertEqual(launcher.launchedArgv.count, 2)
        XCTAssertEqual(c.state, .connecting)
    }

    func testReconnectAbortsWhenUserDisconnectsDuringWait() {
        let c = makeController()
        connectUntilConnected(c)

        c.reconnect()
        c.disconnect()  // user disconnects manually during the wait window
        launcher.handles[0].fireExit()
        XCTAssertEqual(c.state, .disconnected)
        XCTAssertEqual(launcher.launchedArgv.count, 1)  // no further launch
    }

    func testDuplicateReconnectDuringWaitIsIgnored() {
        let c = makeController()
        connectUntilConnected(c)

        c.reconnect()
        XCTAssertEqual(launcher.handles[0].terminateCount, 1)
        XCTAssertEqual(c.state, .connecting)
        XCTAssertEqual(launcher.launchedArgv.count, 1)

        // Repeated reconnect() during the wait window: ignored idempotently; must not bypass the wait and launch immediately
        c.reconnect()
        XCTAssertEqual(launcher.launchedArgv.count, 1)
        XCTAssertEqual(c.state, .connecting)

        // Old process actually exits → exactly one new process launched
        launcher.handles[0].fireExit()
        XCTAssertEqual(launcher.launchedArgv.count, 2)

        // Timeout fallback task is cancelled; no further launch
        XCTAssertFalse(scheduler.fireFirstPending(delay: 4))
        XCTAssertEqual(launcher.launchedArgv.count, 2)
    }

    func testReconnectWhenDisconnectedJustConnects() {
        let c = makeController()
        c.reconnect()
        XCTAssertEqual(c.state, .connecting)
        XCTAssertEqual(launcher.launchedArgv.count, 1)
    }

    // MARK: 7. Network events

    func testNetworkBecameAvailableRetriesImmediately() {
        let c = makeController()
        connectUntilConnected(c)

        portListening = false
        launcher.handles[0].fireExit()
        XCTAssertEqual(c.state, .reconnecting(attempt: 1))
        let retryIdx = scheduler.pendingIndices.first
        XCTAssertNotNil(retryIdx)

        c.networkBecameAvailable()
        // Original backoff task cancelled; relaunched immediately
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
        // Backoff task cancelled: stays reconnecting, no launch
        XCTAssertEqual(scheduler.pendingDelays, [])
        XCTAssertFalse(scheduler.fireFirstPending(delay: 1))
        XCTAssertEqual(launcher.launchedArgv.count, 1)
        XCTAssertEqual(c.state, .reconnecting(attempt: 1))

        // Process exits while the network is down → no retry scheduled; wait for the network to recover
        // (In this scenario the handle has exited and there are no new tasks)
        c.networkBecameAvailable()
        XCTAssertEqual(launcher.launchedArgv.count, 2)
    }

    // MARK: 8. Connection timeout window: keep waiting while the process is alive

    func testStaysConnectingWhilePortNeverListensAndProcessAlive() {
        let c = makeController()
        c.connect()

        // Simulate polling well beyond the 20-second window (50 × 500ms = 25s) with the process still alive
        for _ in 0..<50 {
            XCTAssertTrue(scheduler.fireFirstPending(delay: 0.5))
            XCTAssertEqual(c.state, .connecting)
        }
        // No non-polling task scheduled (no spurious transition, no reconnect)
        XCTAssertEqual(scheduler.pendingDelays, [0.5])
        XCTAssertEqual(launcher.launchedArgv.count, 1)
    }
}
