import XCTest
@testable import SSHTunnel

final class ProcessProbeTests: XCTestCase {
    func testProbeLiveProcessReturnsArgvAndStartTime() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer {
            process.terminate()
            process.waitUntilExit()
        }

        let probe = SysctlProcessProbe()
        let info = try XCTUnwrap(probe.info(pid: process.processIdentifier))
        XCTAssertTrue(info.argv.first?.hasSuffix("sleep") ?? false, "argv[0]=\(info.argv.first ?? "nil")")
        XCTAssertTrue(info.argv.contains("30"), "argv=\(info.argv)")
        XCTAssertLessThan(abs(info.startTime.timeIntervalSinceNow), 5)
    }

    func testProbeDeadProcessReturnsNil() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        let pid = process.processIdentifier
        process.terminate()
        process.waitUntilExit()

        let probe = SysctlProcessProbe()
        XCTAssertNil(probe.info(pid: pid))
    }
}
