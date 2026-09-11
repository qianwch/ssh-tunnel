import XCTest
@testable import SSHTunnel

final class ProcessLauncherTests: XCTestCase {
    private let launcher = DefaultProcessLauncher()
    private let env = ["PATH": "/usr/bin:/bin"]

    // Regression Fix 1: when onExit fires, stderrTail must already contain the process's final output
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
                      "stderrTail should contain boom, got=\(tailAtExit ?? "nil")")
    }

    // Tail semantics: with >4KB of output the buffer is capped at 4096 bytes and keeps the latest content
    func testStderrTailCappedAt4KBKeepsLastContent() throws {
        // About 400 lines × ~30 bytes ≈ 12KB, well over the 4KB cap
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
        XCTAssertTrue(t.contains("LAST_MARKER"), "tail should contain the last line")
        XCTAssertFalse(t.contains("line-0-"), "earliest output should have been trimmed")
    }

    // Adopting a live process: onExit(-1) fires after SIGTERM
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

    // Regression Fix 2: adopting a dead pid must still promptly deliver -1 once onExit is set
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

        // Fix 3: signalling after exit is intercepted by the guard; no crash
        handle.terminate()
        handle.kill9()
    }

    // Fix 3: calling terminate()/kill9() after a direct child exits does not crash
    func testSignalsAfterExitDoNotCrash() throws {
        let handle = try launcher.launch(argv: ["/usr/bin/true"], env: env)
        let exp = expectation(description: "onExit")
        handle.onExit = { _ in exp.fulfill() }
        waitForExpectations(timeout: 10)
        handle.terminate()
        handle.kill9()
    }
}
