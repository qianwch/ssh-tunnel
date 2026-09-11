import XCTest
@testable import SSHTunnel

final class ConfigStoreTests: XCTestCase {
    var tempDir: URL!
    var previousDataDir: String?

    override func setUp() {
        super.setUp()
        previousDataDir = ProcessInfo.processInfo.environment["SSHTUNNEL_DATA_DIR"]
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SSHTunnelTests-\(UUID().uuidString)")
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

    func testSaveAndReloadTwoConfigs() throws {
        var a = TunnelConfig()
        a.name = "socks"
        a.sshHost = "example.com"
        a.username = "alice"
        a.localPort = 1080

        var b = TunnelConfig()
        b.name = "forward"
        b.mode = .localForward
        b.sshHost = "example.org"
        b.sshPort = 2222
        b.auth = .keyFile(path: "/tmp/id_ed25519", hasPassphrase: true)
        b.localPort = 8080
        b.remoteHost = "127.0.0.1"
        b.remotePort = 80
        b.autoConnect = true

        let store = ConfigStore()
        try store.save([a, b])
        let loaded = store.load()
        XCTAssertEqual(loaded, [a, b])
    }

    func testCorruptFileReturnsEmptyAndRenamesToBak() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let file = tempDir.appendingPathComponent("tunnels.json")
        try Data("{not valid json!".utf8).write(to: file)

        let store = ConfigStore()
        let loaded = store.load()
        XCTAssertEqual(loaded, [])
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        XCTAssertTrue(fm.fileExists(atPath: tempDir.appendingPathComponent("tunnels.json.bak").path))
    }

    func testMissingFileReturnsEmpty() {
        let store = ConfigStore()
        XCTAssertEqual(store.load(), [])
        // A missing file must not produce a .bak
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: tempDir.appendingPathComponent("tunnels.json.bak").path))
    }

    func testUnreadableFileReturnsEmptyAndRenamesToBak() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let file = tempDir.appendingPathComponent("tunnels.json")
        try Data("[]".utf8).write(to: file)
        // chmod 000: file exists but is unreadable
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        let store = ConfigStore()
        XCTAssertEqual(store.load(), [])
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        let bak = tempDir.appendingPathComponent("tunnels.json.bak")
        XCTAssertTrue(fm.fileExists(atPath: bak.path))
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: bak.path)
    }

    func testDataDirGetterHasNoSideEffect() {
        _ = AppPaths.dataDir
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path))
    }

    func testSaveCreatesDataDir() throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path))
        try ConfigStore().save([])
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.path))
    }
}
