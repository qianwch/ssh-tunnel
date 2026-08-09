# SSH Tunnel (SSH隧道) Implementation Plan

> **For agentic workers:** REQUIRED: Use superpowers:subagent-driven-development (if subagents available) or superpowers:executing-plans to implement this plan. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A macOS menu-bar-only SwiftUI application "SSH Tunnel / SSH隧道" that manages multiple SSH tunnels (SOCKS5 dynamic proxy `-D` and local port forwarding `-L`), wraps the system `/usr/bin/ssh` as subprocesses, and supports automatic reconnection on broken connections, process adoption after a crash, Keychain-based authentication injection, and launch at login.

**Architecture:** Three layers — SwiftUI UI layer (MenuBarExtra + settings window), management layer (TunnelManager aggregating N TunnelController state machines), foundation layer (ConfigStore/KeychainStore/ProcessRegistry/NetworkMonitor). Does not implement the SSH protocol; only manages ssh subprocesses; passwords are injected via `SSH_ASKPASS_REQUIRE=force` with this binary calling back into itself.

**Tech Stack:** Swift 5.9+ (Swift 5 language mode, avoiding the strict-concurrency migration burden), SwiftUI `MenuBarExtra` (macOS 13+), SPM executable + script-assembled .app, XCTest, Security.framework (Keychain), Network.framework (NWPathMonitor), Dispatch (process exit monitoring via `DispatchSource.makeProcessSource`).

**Spec:** `docs/superpowers/specs/2026-08-09-ssh-tunnel-design.md` (when implementation ambiguities arise, the spec is authoritative)

---

## File Structure

```
Package.swift                          # SPM: executable SSHTunnel + SSHTunnelTests
Sources/SSHTunnel/
  main.swift                           # Entry point: askpass mode detection, otherwise launch the SwiftUI App
  App/SSHTunnelApp.swift               # App struct: MenuBarExtra + Window(settings)
  App/AppDelegate.swift                # NSApplicationDelegate: exit cleanup, SIGTERM
  Core/TunnelConfig.swift              # Configuration model + AuthMethod + Mode (Codable)
  Core/TunnelState.swift               # State enum + error classification
  Core/ConfigStore.swift               # Atomic read/write of tunnels.json, bad-file .bak recovery
  Core/KeychainStore.swift             # Keychain set/get/delete (service=com.sshtunnel.app)
  Core/SSHCommandBuilder.swift         # Configuration → argv + env
  Core/Backoff.swift                   # Exponential backoff computation (pure function, testable)
  Core/StderrClassifier.swift          # stderr → fast-failure classification (pure function, testable)
  Core/ProcessProbe.swift              # pid → (start time, argv) (sysctl), protocol + real implementation
  Core/PortProbe.swift                 # Local port listening probe (bind probe method)
  Core/ProcessRegistry.swift           # running.json registration and crash-recovery verification
  Core/ProcessLauncher.swift           # Process-launching protocol + Foundation Process implementation
  Core/TunnelController.swift          # Per-tunnel state machine (reconnect/backoff/adoption monitoring)
  Core/NetworkMonitor.swift            # NWPathMonitor wrapper
  Core/TunnelManager.swift             # Aggregation: startup adoption, exit cleanup, CRUD
  Core/Askpass.swift                   # askpass callback mode handling
  UI/MenuContent.swift                 # Menu bar dropdown content
  UI/SettingsView.swift                # Settings window: list on the left, form on the right
  UI/TunnelFormView.swift              # Tunnel edit form
  UI/GeneralSettingsView.swift         # General settings (launch at login)
  Resources/en.lproj/Localizable.strings
  Resources/zh-Hans.lproj/Localizable.strings
Tests/SSHTunnelTests/
  SSHCommandBuilderTests.swift
  ConfigStoreTests.swift
  KeychainStoreTests.swift             # May be skipped in CI when no Keychain is available
  BackoffTests.swift
  StderrClassifierTests.swift
  ProcessProbeTests.swift              # Verified with a real /bin/sleep process
  ProcessRegistryTests.swift
  TunnelControllerTests.swift          # mock launcher/prober/clock
scripts/make_app.sh                    # swift build -c release + assemble SSH Tunnel.app
Makefile                               # make build / test / app
README.md
```

**Key path conventions (uniform across the project, defined centrally in one place, `AppPaths`, at the top of ConfigStore.swift):**

- Data directory: `~/Library/Application Support/SSH Tunnel/` (overridable via the environment variable `SSHTUNNEL_DATA_DIR`, for tests)
- `tunnels.json` and `running.json` both live in this directory
- Keychain: service=`com.sshtunnel.app`, account=`<tunnelID uuidString>`

---

## Chunk 1: Core logic layer (Tasks 1-5, pure logic, fully unit-testable)

### Task 1: Project scaffolding

**Files:** Create: `Package.swift`, `Sources/SSHTunnel/main.swift`, `Makefile`, `.gitignore`, `README.md`

- [ ] **Step 1: Write Package.swift**

```swift
// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SSHTunnel",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "SSHTunnel",
            path: "Sources/SSHTunnel",
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "SSHTunnelTests",
            dependencies: ["SSHTunnel"],
            path: "Tests/SSHTunnelTests"
        ),
    ]
)
```

- [ ] **Step 2: Write a minimal main.swift** (just print a placeholder for now; replaced in later tasks):

```swift
import Foundation
// askpass mode detection is wired up in Task 3; App launch is wired up in Task 8
print("SSH Tunnel placeholder")
```

- [ ] **Step 3: Write `.gitignore`** (`.build/`, `dist/`, `*.app`, `.DS_Store`) and `Makefile`:

```makefile
build:
	swift build
test:
	swift test
app:
	bash scripts/make_app.sh
```

- [ ] **Step 4: Create the Resources directory**: `Sources/SSHTunnel/Resources/en.lproj/Localizable.strings` and `zh-Hans.lproj/Localizable.strings` (start with a single entry `"app.name" = "SSH Tunnel";` / `"app.name" = "SSH隧道";`)
- [ ] **Step 5: `swift build` passes; `git add -A && git commit -m "chore: SPM 脚手架"`**

### Task 2: Configuration model and storage (TunnelConfig / ConfigStore)

**Files:** Create: `Sources/SSHTunnel/Core/TunnelConfig.swift`, `Sources/SSHTunnel/Core/ConfigStore.swift`, `Tests/SSHTunnelTests/ConfigStoreTests.swift`

- [ ] **Step 1: Write TunnelConfig.swift** (complete code):

```swift
import Foundation

enum TunnelMode: String, Codable, CaseIterable {
    case socks5        // ssh -N -D localPort
    case localForward  // ssh -N -L localPort:remoteHost:remotePort
}

enum AuthMethod: Codable, Equatable {
    case defaultKey
    case keyFile(path: String, hasPassphrase: Bool)
    case password
}

struct TunnelConfig: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String = ""
    var mode: TunnelMode = .socks5
    var sshHost: String = ""
    var sshPort: Int = 22
    var username: String = ""      // Empty = defer to ssh defaults/config
    var auth: AuthMethod = .defaultKey
    var localPort: Int = 1080
    var remoteHost: String = ""    // localForward only
    var remotePort: Int = 0        // localForward only
    var autoConnect: Bool = false
}
```

- [ ] **Step 2: Write failing tests ConfigStoreTests**: under a temporary directory (`SSHTUNNEL_DATA_DIR`): a) save 2 configurations → reload equals; b) write corrupted JSON → load returns an empty array and the bad file is renamed to `tunnels.json.bak`; c) file does not exist → returns an empty array
- [ ] **Step 3: Run tests to confirm failure (types do not exist)**: `swift test 2>&1 | tail -5`
- [ ] **Step 4: Implement ConfigStore**: `AppPaths.dataDir` (read `SSHTUNNEL_DATA_DIR`, otherwise the default path, `createDirectory withIntermediateDirectories`); `load() -> [TunnelConfig]`, `save([TunnelConfig])` (`Data.write(.atomic)`); on decode failure in load, `FileManager.moveItem` to .bak and return `[]`
- [ ] **Step 5: `swift test` all green; commit `feat: 配置模型与 JSON 存储`**

### Task 3: Keychain and askpass (KeychainStore / Askpass)

**Files:** Create: `Sources/SSHTunnel/Core/KeychainStore.swift`, `Sources/SSHTunnel/Core/Askpass.swift`, `Tests/SSHTunnelTests/KeychainStoreTests.swift`; Modify: `Sources/SSHTunnel/main.swift`

- [ ] **Step 1: Write failing tests KeychainStoreTests**: set→get equals; set twice→get returns the new value; delete→get nil. Use a fixed test UUID, delete in `tearDown`. Wrap the whole test case in `try XCTSkipIf(ProcessInfo.processInfo.environment["CI"] != nil)` to guard against Keychain-less environments
- [ ] **Step 2: Implement KeychainStore** (`SecItemCopyMatching`/`SecItemAdd`/`SecItemUpdate`/`SecItemDelete`, `kSecClassGenericPassword`, service=`com.sshtunnel.app`, account=UUID string; throw when the error code is neither `errSecSuccess` nor `errSecItemNotFound`)
- [ ] **Step 3: `swift test` all green**
- [ ] **Step 4: Implement Askpass.swift + wire up main.swift** (complete code):

```swift
// Askpass.swift
import Foundation

enum Askpass {
    /// Handling when ssh calls back into this binary via SSH_ASKPASS. Returns true if handled (caller should exit).
    static func runIfNeeded() -> Bool {
        guard let idStr = ProcessInfo.processInfo.environment["SSHTUNNEL_ASKPASS_ID"],
              let id = UUID(uuidString: idStr) else { return false }
        let prompt = CommandLine.arguments.dropFirst().first ?? ""
        // Under accept-new a yes/no confirmation should not appear; handle defensively
        if prompt.localizedCaseInsensitiveContains("yes/no") { print("yes"); return true }
        if let secret = try? KeychainStore().get(id: id), let s = secret {
            print(s)
            return true
        }
        return true // Exit even if the password cannot be obtained, letting ssh fail authentication rather than hang
    }
}
```

```swift
// main.swift
import Foundation
if Askpass.runIfNeeded() { exit(0) }
SSHTunnelApp.main()   // Keep this line commented out with the print placeholder until Task 8
```

- [ ] **Step 5: commit `feat: 钥匙串存储与 askpass 回调`**

### Task 4: Command construction, backoff, stderr classification (three pure-function units)

**Files:** Create: `Sources/SSHTunnel/Core/SSHCommandBuilder.swift`, `Core/Backoff.swift`, `Core/StderrClassifier.swift` + the three corresponding test files

- [ ] **Step 1: Write failing tests SSHCommandBuilderTests**, asserting the complete argv. socks5 + default key + no username:

```
["/usr/bin/ssh", "-N", "-D", "10081", "-p", "22",
 "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
 "-o", "ExitOnForwardFailure=yes", "-o", "ConnectTimeout=10",
 "-o", "StrictHostKeyChecking=accept-new", "host1"]
```

localForward + keyFile(passphrase): contains `"-L", "8888:10.0.0.5:8888", "-i", "/path/key"`, target is `"user@host2"`, env contains `SSH_ASKPASS` (= the absolute path resolved from `CommandLine.arguments[0]`), `SSH_ASKPASS_REQUIRE=force`, `SSHTUNNEL_ASKPASS_ID=<uuid>`, `DISPLAY=:0` (harmless compatibility with legacy logic). password: additionally `"-o", "NumberOfPasswordPrompts=1", "-o", "PreferredAuthentications=password,keyboard-interactive"`, env as above. defaultKey or keyFile(hasPassphrase:false): env contains no askpass variables
- [ ] **Step 2: Implement `SSHCommandBuilder.build(config:) -> (argv: [String], env: [String: String])`**: env is incrementally merged on top of `ProcessInfo.processInfo.environment` (preserving SSH_AUTH_SOCK etc.)
- [ ] **Step 3: Write failing tests BackoffTests + StderrClassifierTests**: backoff `delay(attempt:)`: attempt 0→1s, 1→2s, 2→4s, …, ≥6→capped at 60s. The classifier takes the tail of the stderr text and returns `enum FailureKind { case authFailed, portInUse, hostKeyChanged, transient }`, signatures: `Permission denied`/`Too many authentication failures`→authFailed; `Address already in use`→portInUse; `REMOTE HOST IDENTIFICATION HAS CHANGED`→hostKeyChanged; everything else→transient
- [ ] **Step 4: Implement the two pure functions, `swift test` all green; commit `feat: 命令构造/退避/stderr分类`**

### Task 5: Process layer (ProcessProbe / PortProbe / ProcessRegistry / ProcessLauncher)

**Files:** Create: `Core/ProcessProbe.swift`, `Core/PortProbe.swift`, `Core/ProcessRegistry.swift`, `Core/ProcessLauncher.swift` + `ProcessProbeTests.swift`, `ProcessRegistryTests.swift`

- [ ] **Step 1: Define the protocol and real implementation ProcessProbe**:

```swift
protocol ProcessProbing {
    /// Returns nil if the process does not exist
    func info(pid: pid_t) -> (startTime: Date, argv: [String])?
}
```

Real implementation: `sysctl(CTL_KERN, KERN_PROC, KERN_PROC_PID, pid)` to get `kinfo_proc.kp_proc.p_starttime`; parse argv via `sysctl(CTL_KERN, KERN_PROCARGS2, pid)` (int32 argc + exec_path + NUL padding + argv items separated by NULs — note there may be multiple NULs after exec_path). Tests: spawn `/bin/sleep 30`, probe returns argv `["/bin/sleep","30"]` (or argv[0] ending in sleep) and a startTime less than 5s from now; after kill, probe returns nil
- [ ] **Step 2: Implement PortProbe (bind probe method)**: `static func isListening(port: UInt16) -> Bool` — socket/bind to `127.0.0.1:port`; bind failure with errno==EADDRINUSE → true (someone is listening), success → close then false. Tests: a random high port is false; true after listening ourselves
- [ ] **Step 3: Write failing tests ProcessRegistryTests** (injecting a mock ProcessProbing and a temporary data directory): a) register→running.json contains the record; unregister→removed; b) `reconcile()`: a record with {pid alive + startTime/argv matching}→returns `.adoptable(record)`; pid does not exist→`.stale`; argv mismatch→`.stale`; startTime deviation >2s→`.stale`; stale records are purged
- [ ] **Step 4: Implement ProcessRegistry**:

```swift
struct RunningRecord: Codable, Equatable {
    let tunnelID: UUID
    let pid: Int32
    let startTime: Date
    let argv: [String]
}
final class ProcessRegistry {
    init(probe: ProcessProbing, dataDir: URL)   // Atomic read/write of running.json
    func register(_ r: RunningRecord) throws
    func unregister(tunnelID: UUID) throws
    func reconcile() -> [UUID: RunningRecord]   // Returns adoptable records; stale ones are purged
    func allPIDs() -> [pid_t]
}
```

- [ ] **Step 5: Implement the ProcessLauncher protocol + real implementation**:

```swift
protocol TunnelProcessHandle: AnyObject {
    var pid: pid_t { get }
    var onExit: ((Int32) -> Void)? { get set }   // Parameter: exit code (-1 for adopted processes)
    var stderrTail: String { get }               // Most recent 4KB
    func terminate()                             // SIGTERM
    func kill9()                                 // SIGKILL
}
protocol ProcessLaunching {
    func launch(argv: [String], env: [String: String]) throws -> TunnelProcessHandle
    func adopt(pid: pid_t) -> TunnelProcessHandle   // Monitored via DispatchSource.makeProcessSource(.exit)
}
```

Real implementation: launch uses Foundation `Process` (stderr Pipe → 4KB ring buffer, `terminationHandler` dispatches to the main queue and calls onExit); adopt uses `DispatchSource.makeProcessSource(identifier:eventMask:.exit)`, terminate/kill9 use `Darwin.kill(pid, SIGTERM/SIGKILL)`
- [ ] **Step 6: `swift test` all green; commit `feat: 进程探测/端口探测/进程登记/进程拉起`**

## Chunk 2: State machine, aggregation, and UI (Tasks 6-9)

### Task 6: TunnelController state machine

**Files:** Create: `Core/TunnelState.swift`, `Core/TunnelController.swift`, `Tests/SSHTunnelTests/TunnelControllerTests.swift`

- [ ] **Step 1: Define TunnelState**:

```swift
enum TunnelState: Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case error(FailureKind)
}
```

- [ ] **Step 2: Write failing tests TunnelControllerTests** (injecting mocks: ProcessLaunching, a port-probe closure `(UInt16)->Bool`, and a scheduler abstraction — in the form of `DispatchQueue` + an injectable `scheduler: (TimeInterval, @escaping ()->Void)->Cancellable`, which in tests executes immediately and records the delay). Test cases:
  - connect() → state connecting; after port probe returns true → connected; registry.register is called
  - After connected, handle.onExit(-1) → reconnecting(attempt:1), scheduled delay 1s; on subsequent failures → 2s, 4s
  - Disconnect after 30s of stability in connected (stability callback fired) → attempt restarts from 1
  - stderr contains `Permission denied` and the process exits → error(.authFailed), no further reconnection is scheduled
  - Manual disconnect() → terminate is called, state disconnected, the process-exit callback does not trigger reconnection, registry.unregister is called
  - adopt(record:) → state goes directly to connected; after onExit, reconnection proceeds normally
  - networkBecameAvailable() while reconnecting → cancel the pending delay and reconnect immediately; networkLost() → cancel the pending retry
- [ ] **Step 3: Implement TunnelController** (`@MainActor final class TunnelController: ObservableObject`, `@Published var state`; holds config, launcher, registry, portProbe, scheduler; internal method `spawn()` composes SSHCommandBuilder; port probe polls every 500ms with a 20s window; a 30s stability timer resets attempt; all callbacks hop to the main thread). **Note**: when onExit arrives, first check for a manual-disconnect intent (the `userInitiatedStop` flag), then use StderrClassifier to classify and decide between error and reconnecting
- [ ] **Step 4: `swift test` all green; commit `feat: 隧道状态机与自动重连`**

### Task 7: NetworkMonitor and TunnelManager

**Files:** Create: `Core/NetworkMonitor.swift`, `Core/TunnelManager.swift`

- [ ] **Step 1: NetworkMonitor**: wraps `NWPathMonitor`, `var onChange: ((Bool) -> Void)?` (satisfied or not), main-queue callbacks, start/stop supported. No unit tests (thin wrapper, verified via integration)
- [ ] **Step 2: TunnelManager** (`@MainActor final class`, `@Published var controllers: [TunnelController]`):
  - `init`: assemble real dependencies; `bootstrap()`: load configuration → `registry.reconcile()` → adopt records matching a tunnelID (`controller.adopt(record:)`) → connect the rest based on `autoConnect`
  - CRUD: add/update/delete (delete: disconnect first, delete the Keychain entry, persist); on update, if the tunnel is currently connected, the UI decides whether to reconnect immediately
  - `shutdownAll()`: SIGTERM all active processes → wait up to 3s (polling registry.allPIDs for liveness) → SIGKILL the remainder → clear running.json. **Synchronous blocking implementation** (called from applicationShouldTerminate)
  - NetworkMonitor wiring: satisfied→broadcast `networkBecameAvailable()`; otherwise `networkLost()`
- [ ] **Step 3: `swift build` passes; commit `feat: 聚合管理器与网络感知`**

### Task 8: SwiftUI application and menu bar UI

**Files:** Create: `App/SSHTunnelApp.swift`, `App/AppDelegate.swift`, `UI/MenuContent.swift`; Modify: `main.swift` (enable `SSHTunnelApp.main()`)

- [ ] **Step 1: SSHTunnelApp**:

```swift
struct SSHTunnelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var manager = TunnelManager.shared
    var body: some Scene {
        MenuBarExtra {
            MenuContent().environmentObject(manager)
        } label: {
            Image(systemName: manager.aggregateIcon)  // All disconnected lock.slash / partial lock / all connected lock.fill / error exclamationmark.shield
        }
        Window(String(localized: "settings.title", bundle: .module), id: "settings") {
            SettingsView().environmentObject(manager)
        }.windowResizability(.contentSize)
    }
}
```

- [ ] **Step 2: AppDelegate**: `applicationDidFinishLaunching` calls `manager.bootstrap()` and, as a fallback, `NSApp.setActivationPolicy(.accessory)`; `applicationShouldTerminate` calls `manager.shutdownAll()` then returns `.terminateNow`; register a SIGTERM `DispatchSourceSignal` that runs the same cleanup
- [ ] **Step 3: MenuContent**: ForEach controllers — status dot (●, `foregroundStyle` gray/yellow/green/red) + name + Toggle (bound to connect/disconnect); the error state adds a small line with the reason; after a divider: Disconnect All, Settings… (`openWindow(id:"settings")` + `NSApp.activate(ignoringOtherApps:true)`), Quit (`NSApp.terminate`)
- [ ] **Step 4: `swift build` passes; manual smoke test (`swift run` shows the menu bar icon); commit `feat: 菜单栏应用骨架`**

### Task 9: Settings window, launch at login, localization, .app assembly

**Files:** Create: `UI/SettingsView.swift`, `UI/TunnelFormView.swift`, `UI/GeneralSettingsView.swift`, `scripts/make_app.sh`; Modify: the two `Localizable.strings` under Resources, `README.md`

- [ ] **Step 1: SettingsView**: `NavigationSplitView` — List on the left (with selection binding) + +/- buttons at the bottom; TabView on the right: tunnel form / general settings
- [ ] **Step 2: TunnelFormView**: Form groups — name; mode Picker(segmented); host/port/username; authentication Picker (default key / specified key / password) → dynamic show/hide: keyFile shows a path input + browse button (NSOpenPanel) + "key has passphrase" Toggle + passphrase SecureField; password shows a SecureField; SOCKS5 shows the local port; localForward shows local port + remote address + remote port; auto-connect Toggle. Save button: passphrase/password written to KeychainStore; if the tunnel is currently connected, show a confirmation "Reconnect to apply?" (confirm → disconnect+connect)
- [ ] **Step 3: GeneralSettingsView**: launch-at-login Toggle → `SMAppService.mainApp.register()/unregister()` (initialize by reading `SMAppService.mainApp.status`; failure under SPM `swift run` is expected — show an error message without crashing)
- [ ] **Step 4: Localization**: all UI strings go through `String(localized:bundle:.module)`; fill in both en/zh-Hans strings files
- [ ] **Step 5: make_app.sh** (complete script):

```bash
#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
APP="dist/SSH Tunnel.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/SSHTunnel "$APP/Contents/MacOS/SSH Tunnel"
BUNDLE=.build/release/SSHTunnel_SSHTunnel.bundle
[ -d "$BUNDLE" ] && cp -R "$BUNDLE" "$APP/Contents/Resources/"
for loc in en zh-Hans; do
  mkdir -p "$APP/Contents/Resources/$loc.lproj"
  name="SSH Tunnel"; [ "$loc" = "zh-Hans" ] && name="SSH隧道"
  printf 'CFBundleDisplayName = "%s";\nCFBundleName = "%s";\n' "$name" "$name" \
    > "$APP/Contents/Resources/$loc.lproj/InfoPlist.strings"
done
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>SSH Tunnel</string>
  <key>CFBundleIdentifier</key><string>com.sshtunnel.app</string>
  <key>CFBundleName</key><string>SSH Tunnel</string>
  <key>CFBundleDisplayName</key><string>SSH Tunnel</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string></string>
</dict></plist>
PLIST
codesign --force --deep -s - "$APP"
echo "Built: $APP"
```

- [ ] **Step 6: `make app` produces the artifact successfully, `swift test` all green; write the README (build, usage, caveats); commit `feat: 配置窗口/开机自启/本地化/app打包`**

### Task 10: Final verification

- [ ] **Step 1: Full `swift test` + `make app`, confirming zero failures and zero warnings (except acceptable third-party warnings)**
- [ ] **Step 2: Write the manual verification checklist into the README**: SOCKS5 connectivity against a real host (`curl --socks5 127.0.0.1:<port>`), port forwarding (`curl 127.0.0.1:<port>`), adoption after `kill -9`-ing the app and restarting, no leftover `pgrep ssh` after quitting from the menu, launch at login (requires placing the .app in /Applications)
- [ ] **Step 3: commit + summary report**
