import XCTest
@testable import SSHTunnel

final class SSHCommandBuilderTests: XCTestCase {
    /// Resolves the current executable's absolute path the same way the implementation does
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
        // defaultKey: must not inject any askpass environment variables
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
        // -L argument
        if let i = argv.firstIndex(of: "-L") {
            XCTAssertEqual(argv[i + 1], "8888:10.0.0.5:8888")
        } else {
            XCTFail("argv is missing -L: \(argv)")
        }
        // -i argument
        if let i = argv.firstIndex(of: "-i") {
            XCTAssertEqual(argv[i + 1], "/path/key")
        } else {
            XCTFail("argv is missing -i: \(argv)")
        }
        // Target comes last
        XCTAssertEqual(argv.last, "user@host2")
        // askpass environment variables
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
            XCTFail("argv is missing NumberOfPasswordPrompts=1: \(argv)")
        }
        if let i = argv.firstIndex(of: "PreferredAuthentications=password,keyboard-interactive") {
            XCTAssertEqual(argv[i - 1], "-o")
        } else {
            XCTFail("argv is missing PreferredAuthentications: \(argv)")
        }
        // Password -o options come after the fixed -o block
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
        // Inherits the process environment (e.g. PATH / SSH_AUTH_SOCK)
        XCTAssertEqual(env["PATH"], ProcessInfo.processInfo.environment["PATH"])
    }
}
