import XCTest
@testable import SSHTunnel

final class SSHCommandBuilderTests: XCTestCase {
    /// 与实现相同的方式解析当前可执行文件绝对路径
    private var expectedAskpassPath: String {
        URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
    }

    func testSocks5DefaultKeyEmptyUsernameFullArgv() {
        var c = TunnelConfig()
        c.mode = .socks5
        c.sshHost = "host1"
        c.sshPort = 22
        c.username = ""
        c.auth = .defaultKey
        c.localPort = 10081

        let (argv, env) = SSHCommandBuilder.build(config: c)
        XCTAssertEqual(argv, [
            "/usr/bin/ssh", "-N", "-D", "10081", "-p", "22",
            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
            "-o", "ExitOnForwardFailure=yes", "-o", "ConnectTimeout=10",
            "-o", "StrictHostKeyChecking=accept-new", "host1",
        ])
        // defaultKey：不应注入任何 askpass 环境变量
        XCTAssertNil(env["SSH_ASKPASS"])
        XCTAssertNil(env["SSH_ASKPASS_REQUIRE"])
        XCTAssertNil(env["SSHTUNNEL_ASKPASS_ID"])
    }

    func testLocalForwardKeyFileWithPassphrase() {
        var c = TunnelConfig()
        c.mode = .localForward
        c.sshHost = "host2"
        c.username = "user"
        c.auth = .keyFile(path: "/path/key", hasPassphrase: true)
        c.localPort = 8888
        c.remoteHost = "10.0.0.5"
        c.remotePort = 8888

        let (argv, env) = SSHCommandBuilder.build(config: c)
        // -L 参数
        if let i = argv.firstIndex(of: "-L") {
            XCTAssertEqual(argv[i + 1], "8888:10.0.0.5:8888")
        } else {
            XCTFail("argv 缺少 -L：\(argv)")
        }
        // -i 参数
        if let i = argv.firstIndex(of: "-i") {
            XCTAssertEqual(argv[i + 1], "/path/key")
        } else {
            XCTFail("argv 缺少 -i：\(argv)")
        }
        // 目标在最后
        XCTAssertEqual(argv.last, "user@host2")
        // askpass 环境变量
        XCTAssertEqual(env["SSH_ASKPASS"], expectedAskpassPath)
        XCTAssertEqual(env["SSH_ASKPASS_REQUIRE"], "force")
        XCTAssertEqual(env["SSHTUNNEL_ASKPASS_ID"], c.id.uuidString)
        XCTAssertEqual(env["DISPLAY"], ":0")
    }

    func testKeyFileWithoutPassphraseHasNoAskpassEnv() {
        var c = TunnelConfig()
        c.sshHost = "host3"
        c.auth = .keyFile(path: "/path/key", hasPassphrase: false)

        let (argv, env) = SSHCommandBuilder.build(config: c)
        XCTAssertTrue(argv.contains("-i"))
        XCTAssertNil(env["SSH_ASKPASS"])
        XCTAssertNil(env["SSH_ASKPASS_REQUIRE"])
        XCTAssertNil(env["SSHTUNNEL_ASKPASS_ID"])
    }

    func testPasswordAuthAddsOptionsAndAskpassEnv() {
        var c = TunnelConfig()
        c.sshHost = "host4"
        c.username = "bob"
        c.auth = .password

        let (argv, env) = SSHCommandBuilder.build(config: c)
        if let i = argv.firstIndex(of: "NumberOfPasswordPrompts=1") {
            XCTAssertEqual(argv[i - 1], "-o")
        } else {
            XCTFail("argv 缺少 NumberOfPasswordPrompts=1：\(argv)")
        }
        if let i = argv.firstIndex(of: "PreferredAuthentications=password,keyboard-interactive") {
            XCTAssertEqual(argv[i - 1], "-o")
        } else {
            XCTFail("argv 缺少 PreferredAuthentications：\(argv)")
        }
        // 密码 -o 在固定 -o 块之后
        XCTAssertGreaterThan(
            argv.firstIndex(of: "NumberOfPasswordPrompts=1") ?? -1,
            argv.firstIndex(of: "StrictHostKeyChecking=accept-new") ?? Int.max
        )
        XCTAssertEqual(argv.last, "bob@host4")
        XCTAssertEqual(env["SSH_ASKPASS"], expectedAskpassPath)
        XCTAssertEqual(env["SSH_ASKPASS_REQUIRE"], "force")
        XCTAssertEqual(env["SSHTUNNEL_ASKPASS_ID"], c.id.uuidString)
        XCTAssertEqual(env["DISPLAY"], ":0")
    }

    func testEnvPreservesExistingEnvironment() {
        var c = TunnelConfig()
        c.sshHost = "host5"
        let (_, env) = SSHCommandBuilder.build(config: c)
        // 继承进程环境（如 PATH / SSH_AUTH_SOCK 等）
        XCTAssertEqual(env["PATH"], ProcessInfo.processInfo.environment["PATH"])
    }
}
