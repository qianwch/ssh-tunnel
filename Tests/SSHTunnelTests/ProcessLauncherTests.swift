import XCTest
@testable import SSHTunnel

final class ProcessLauncherTests: XCTestCase {
    private let launcher = DefaultProcessLauncher()
    private let env = ["PATH": "/usr/bin:/bin"]

    // 回归 Fix 1：onExit 触发时 stderrTail 必须已包含进程最后的输出
    func testLaunchDeliversExitCodeAndStderrTailAtExit() throws {
        let handle = try launcher.launch(
            argv: ["/bin/sh", "-c", "echo boom >&2; exit 3"], env: env)
        let exp = expectation(description: "onExit")
        var code: Int32?
        var tailAtExit: String?
        handle.onExit = { c in
            code = c
            tailAtExit = handle.stderrTail
            exp.fulfill()
        }
        waitForExpectations(timeout: 10)
        XCTAssertEqual(code, 3)
        XCTAssertTrue(tailAtExit?.contains("boom") ?? false,
                      "stderrTail 应含 boom，实际=\(tailAtExit ?? "nil")")
    }

    // 尾部语义：>4KB 输出时缓冲上限 4096 字节，且保留的是最后的内容
    func testStderrTailCappedAt4KBKeepsLastContent() throws {
        // 约 400 行 × ~30 字节 ≈ 12KB，远超 4KB 上限
        let script = """
        i=0; while [ $i -lt 400 ]; do echo "line-$i-aaaaaaaaaaaaaaaaaaaa" >&2; i=$((i+1)); done; \
        echo LAST_MARKER >&2
        """
        let handle = try launcher.launch(argv: ["/bin/sh", "-c", script], env: env)
        let exp = expectation(description: "onExit")
        var tail: String?
        handle.onExit = { _ in
            tail = handle.stderrTail
            exp.fulfill()
        }
        waitForExpectations(timeout: 10)
        let t = try XCTUnwrap(tail)
        XCTAssertLessThanOrEqual(t.utf8.count, 4096)
        XCTAssertTrue(t.contains("LAST_MARKER"), "尾部应含最后一行")
        XCTAssertFalse(t.contains("line-0-"), "最早的输出应已被裁剪")
    }

    // 收养存活进程：SIGTERM 后 onExit(-1) 触发
    func testAdoptLiveProcessDeliversExitOnTerminate() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer { process.waitUntilExit() }

        let handle = launcher.adopt(pid: process.processIdentifier)
        let exp = expectation(description: "onExit")
        var code: Int32?
        handle.onExit = { c in
            code = c
            exp.fulfill()
        }
        handle.terminate()
        waitForExpectations(timeout: 10)
        XCTAssertEqual(code, -1)
        XCTAssertEqual(handle.stderrTail, "")
    }

    // 回归 Fix 2：收养已死 pid，设置 onExit 后仍应及时补发 -1
    func testAdoptDeadPidStillFiresOnExit() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()

        let handle = launcher.adopt(pid: process.processIdentifier)
        let exp = expectation(description: "onExit")
        var code: Int32?
        handle.onExit = { c in
            code = c
            exp.fulfill()
        }
        waitForExpectations(timeout: 5)
        XCTAssertEqual(code, -1)

        // Fix 3：已退出后发信号应被守卫拦截，不崩溃
        handle.terminate()
        handle.kill9()
    }

    // Fix 3：直接子进程退出后调用 terminate()/kill9() 不崩溃
    func testSignalsAfterExitDoNotCrash() throws {
        let handle = try launcher.launch(argv: ["/usr/bin/true"], env: env)
        let exp = expectation(description: "onExit")
        handle.onExit = { _ in exp.fulfill() }
        waitForExpectations(timeout: 10)
        handle.terminate()
        handle.kill9()
    }
}
