import XCTest
@testable import SSHTunnel

/// 可编程的进程探测 mock
private final class MockProbe: ProcessProbing {
    var table: [pid_t: (startTime: Date, argv: [String])] = [:]
    func info(pid: pid_t) -> (startTime: Date, argv: [String])? { table[pid] }
}

final class ProcessRegistryTests: XCTestCase {
    var tempDir: URL!
    fileprivate var probe: MockProbe!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SSHTunnelRegistryTests-\(UUID().uuidString)")
        probe = MockProbe()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        probe = nil
        super.tearDown()
    }

    private func makeRegistry() -> ProcessRegistry {
        ProcessRegistry(probe: probe, dataDir: tempDir)
    }

    private func makeRecord(pid: Int32 = 1234, start: Date = Date()) -> RunningRecord {
        RunningRecord(
            tunnelID: UUID(),
            pid: pid,
            startTime: start,
            argv: ["/usr/bin/ssh", "-N", "-D", "1080", "host1"]
        )
    }

    // MARK: a) register / unregister

    func testRegisterWritesRecordAndUnregisterRemoves() throws {
        let registry = makeRegistry()
        let record = makeRecord()
        try registry.register(record)

        let file = tempDir.appendingPathComponent("running.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(registry.allPIDs(), [record.pid])
        // 新实例从文件重读，验证持久化
        XCTAssertEqual(makeRegistry().allPIDs(), [record.pid])

        try registry.unregister(tunnelID: record.tunnelID)
        XCTAssertEqual(registry.allPIDs(), [])
        XCTAssertEqual(makeRegistry().allPIDs(), [])
    }

    func testRegisterSameTunnelReplacesOldRecord() throws {
        let registry = makeRegistry()
        let id = UUID()
        try registry.register(RunningRecord(tunnelID: id, pid: 100, startTime: Date(), argv: ["a"]))
        try registry.register(RunningRecord(tunnelID: id, pid: 200, startTime: Date(), argv: ["a"]))
        XCTAssertEqual(registry.allPIDs(), [200])
    }

    // MARK: b) reconcile

    func testReconcileAdoptsMatchingRecord() throws {
        let registry = makeRegistry()
        let start = Date()
        let record = makeRecord(pid: 1234, start: start)
        try registry.register(record)
        probe.table[1234] = (start, record.argv)

        let adoptable = registry.reconcile()
        XCTAssertEqual(adoptable, [record.tunnelID: record])
        // 记录保留在文件中
        XCTAssertEqual(makeRegistry().allPIDs(), [1234])
    }

    func testReconcileDropsDeadPid() throws {
        let registry = makeRegistry()
        try registry.register(makeRecord(pid: 1234))
        // probe.table 为空 = 进程不存在

        XCTAssertEqual(registry.reconcile(), [:])
        XCTAssertEqual(makeRegistry().allPIDs(), [])
    }

    func testReconcileDropsArgvMismatch() throws {
        let registry = makeRegistry()
        let start = Date()
        try registry.register(makeRecord(pid: 1234, start: start))
        // PID 复用：同 pid 但 argv 不同
        probe.table[1234] = (start, ["/bin/sleep", "30"])

        XCTAssertEqual(registry.reconcile(), [:])
        XCTAssertEqual(makeRegistry().allPIDs(), [])
    }

    func testReconcileDropsStartTimeDifferingMoreThanTwoSeconds() throws {
        let registry = makeRegistry()
        let start = Date()
        let record = makeRecord(pid: 1234, start: start)
        try registry.register(record)
        probe.table[1234] = (start.addingTimeInterval(5), record.argv)

        XCTAssertEqual(registry.reconcile(), [:])
        XCTAssertEqual(makeRegistry().allPIDs(), [])
    }

    func testReconcileToleratesSmallStartTimeDrift() throws {
        let registry = makeRegistry()
        let start = Date()
        let record = makeRecord(pid: 1234, start: start)
        try registry.register(record)
        probe.table[1234] = (start.addingTimeInterval(1.5), record.argv)

        XCTAssertEqual(registry.reconcile(), [record.tunnelID: record])
    }

    func testReconcileKeepsAdoptablePurgesStaleInMixedFile() throws {
        let registry = makeRegistry()
        let start = Date()
        let good = makeRecord(pid: 1111, start: start)
        let dead = makeRecord(pid: 2222)
        try registry.register(good)
        try registry.register(dead)
        probe.table[1111] = (start, good.argv)

        let adoptable = registry.reconcile()
        XCTAssertEqual(adoptable, [good.tunnelID: good])
        XCTAssertEqual(makeRegistry().allPIDs(), [1111])
    }
}
