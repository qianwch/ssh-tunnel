import Combine
import XCTest

@testable import SSHTunnel

// MARK: - Mocks（与 TunnelControllerTests 同构，作用域私有）

private final class HandleMock: TunnelProcessHandle {
    var pid: pid_t = 0
    var stderrTail: String = ""
    var onExit: ((Int32) -> Void)?
    func terminate() {}
    func kill9() {}
}

private final class LauncherMock: ProcessLaunching {
    var nextPid: pid_t = 6000
    private(set) var handles: [HandleMock] = []

    func launch(argv: [String], env: [String: String]) throws -> TunnelProcessHandle {
        let h = HandleMock()
        h.pid = nextPid
        nextPid += 1
        handles.append(h)
        return h
    }

    func adopt(pid: pid_t) -> TunnelProcessHandle {
        let h = HandleMock()
        h.pid = pid
        handles.append(h)
        return h
    }
}

private final class SchedulerMock: Scheduling {
    private final class Token: SchedulerCancellable {
        func cancel() {}
    }
    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void)
        -> SchedulerCancellable
    { Token() }
}

private final class ProbeMock: ProcessProbing {
    func info(pid: pid_t) -> (startTime: Date, argv: [String])? { nil }
}

// MARK: - Tests

@MainActor
final class TunnelManagerTests: XCTestCase {
    private var tempDir: URL!
    private var previousDataDir: String?

    override func setUp() {
        super.setUp()
        previousDataDir = ProcessInfo.processInfo.environment["SSHTUNNEL_DATA_DIR"]
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TunnelManagerTests-\(UUID().uuidString)")
        setenv("SSHTUNNEL_DATA_DIR", tempDir.path, 1)
    }

    override func tearDown() {
        if let prev = previousDataDir {
            setenv("SSHTUNNEL_DATA_DIR", prev, 1)
        } else {
            unsetenv("SSHTUNNEL_DATA_DIR")
        }
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    private func makeManager() -> TunnelManager {
        TunnelManager(
            configStore: ConfigStore(),
            keychain: KeychainStore(),
            launcher: LauncherMock(),
            processProbe: ProbeMock(),
            scheduler: SchedulerMock(),
            networkMonitor: NetworkMonitor(),
            dataDir: tempDir
        )
    }

    // MARK: aggregateIcon 四分支（纯函数）

    func testAggregateIconAnyErrorWins() {
        XCTAssertEqual(
            TunnelManager.aggregateIcon(for: [.connected, .error(.authFailed)]),
            "exclamationmark.shield")
        XCTAssertEqual(
            TunnelManager.aggregateIcon(for: [.error(.launchFailed)]),
            "exclamationmark.shield")
    }

    func testAggregateIconAllDisconnectedOrEmpty() {
        XCTAssertEqual(TunnelManager.aggregateIcon(for: []), "lock.slash")
        XCTAssertEqual(
            TunnelManager.aggregateIcon(for: [.disconnected, .disconnected]), "lock.slash")
    }

    func testAggregateIconAllActiveConnected() {
        XCTAssertEqual(
            TunnelManager.aggregateIcon(for: [.connected, .disconnected, .connected]),
            "lock.fill")
    }

    func testAggregateIconPartiallyActive() {
        XCTAssertEqual(TunnelManager.aggregateIcon(for: [.connecting]), "lock")
        XCTAssertEqual(
            TunnelManager.aggregateIcon(for: [.connected, .reconnecting(attempt: 2)]), "lock")
    }

    // MARK: 控制器状态变更转发到 manager.objectWillChange

    func testControllerStateChangeForwardsToManagerObjectWillChange() {
        let manager = makeManager()
        var config = TunnelConfig()
        config.name = "fw"
        config.sshHost = "example.com"
        config.localPort = 2085
        manager.addTunnel(config)

        var changeCount = 0
        let sub = manager.objectWillChange.sink { changeCount += 1 }
        defer { sub.cancel() }

        // controllers 数组不变，仅单个控制器 state 变化（disconnected → connecting）
        let before = changeCount
        manager.connect(id: config.id)
        XCTAssertEqual(manager.controllers.first?.state, .connecting)
        XCTAssertGreaterThan(changeCount, before, "控制器状态变化应转发到 manager")
    }
}
