# SSH Tunnel（SSH隧道）Implementation Plan

> **For agentic workers:** REQUIRED: Use superpowers:subagent-driven-development (if subagents available) or superpowers:executing-plans to implement this plan. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 一个 macOS 纯菜单栏 SwiftUI 应用「SSH Tunnel / SSH隧道」，管理多条 SSH 隧道（SOCKS5 动态代理 `-D` 与本地端口转发 `-L`），包装系统 `/usr/bin/ssh` 子进程，支持断流自动重连、崩溃后进程收养、钥匙串认证注入、开机自启。

**Architecture:** 三层——SwiftUI UI 层（MenuBarExtra + 配置窗口）、管理层（TunnelManager 聚合 N 个 TunnelController 状态机）、基础层（ConfigStore/KeychainStore/ProcessRegistry/NetworkMonitor）。不实现 SSH 协议，仅管理 ssh 子进程；密码经 `SSH_ASKPASS_REQUIRE=force` 由本二进制自身回调注入。

**Tech Stack:** Swift 5.9+（Swift 5 语言模式，避免严格并发迁移负担）、SwiftUI `MenuBarExtra`（macOS 13+）、SPM executable + 脚本组装 .app、XCTest、Security.framework（钥匙串）、Network.framework（NWPathMonitor）、Dispatch（进程退出监控 `DispatchSource.makeProcessSource`）。

**Spec:** `docs/superpowers/specs/2026-08-09-ssh-tunnel-design.md`（实现遇到歧义以 spec 为准）

---

## File Structure

```
Package.swift                          # SPM: executable SSHTunnel + SSHTunnelTests
Sources/SSHTunnel/
  main.swift                           # 入口：askpass 模式检测，否则启动 SwiftUI App
  App/SSHTunnelApp.swift               # App 结构体：MenuBarExtra + Window(settings)
  App/AppDelegate.swift                # NSApplicationDelegate：退出清理、SIGTERM
  Core/TunnelConfig.swift              # 配置模型 + AuthMethod + Mode（Codable）
  Core/TunnelState.swift               # 状态枚举 + 错误分类
  Core/ConfigStore.swift               # tunnels.json 原子读写、坏文件 .bak 恢复
  Core/KeychainStore.swift             # 钥匙串存/取/删（service=com.sshtunnel.app）
  Core/SSHCommandBuilder.swift         # 配置 → argv + env
  Core/Backoff.swift                   # 指数退避计算（纯函数，可测）
  Core/StderrClassifier.swift          # stderr → 快速失败分类（纯函数，可测）
  Core/ProcessProbe.swift              # pid → (启动时间, argv)（sysctl），协议 + 真实实现
  Core/PortProbe.swift                 # 本地端口监听探测（bind 探测法）
  Core/ProcessRegistry.swift           # running.json 登记与崩溃恢复核验
  Core/ProcessLauncher.swift           # 进程拉起协议 + Foundation Process 实现
  Core/TunnelController.swift          # 单隧道状态机（重连/退避/收养监控）
  Core/NetworkMonitor.swift            # NWPathMonitor 包装
  Core/TunnelManager.swift             # 聚合：启动收养、退出清理、增删改查
  Core/Askpass.swift                   # askpass 回调模式处理
  UI/MenuContent.swift                 # 菜单栏下拉内容
  UI/SettingsView.swift                # 配置窗口：左列表右表单
  UI/TunnelFormView.swift              # 隧道编辑表单
  UI/GeneralSettingsView.swift         # 通用设置（开机自启）
  Resources/en.lproj/Localizable.strings
  Resources/zh-Hans.lproj/Localizable.strings
Tests/SSHTunnelTests/
  SSHCommandBuilderTests.swift
  ConfigStoreTests.swift
  KeychainStoreTests.swift             # 可在 CI 缺钥匙串时跳过
  BackoffTests.swift
  StderrClassifierTests.swift
  ProcessProbeTests.swift              # 用 /bin/sleep 真进程验证
  ProcessRegistryTests.swift
  TunnelControllerTests.swift          # mock launcher/prober/clock
scripts/make_app.sh                    # swift build -c release + 组装 SSH Tunnel.app
Makefile                               # make build / test / app
README.md
```

**关键路径约定（全项目统一，集中定义在一处 `AppPaths`，放 ConfigStore.swift 顶部）：**

- 数据目录：`~/Library/Application Support/SSH Tunnel/`（可经环境变量 `SSHTUNNEL_DATA_DIR` 覆盖，测试用）
- `tunnels.json`、`running.json` 均在该目录
- 钥匙串：service=`com.sshtunnel.app`，account=`<tunnelID uuidString>`

---

## Chunk 1: 核心逻辑层（Task 1-5，纯逻辑，全部可单测）

### Task 1: 项目脚手架

**Files:** Create: `Package.swift`, `Sources/SSHTunnel/main.swift`, `Makefile`, `.gitignore`, `README.md`

- [ ] **Step 1: 写 Package.swift**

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

- [ ] **Step 2: 写最小 main.swift**（先只打印占位，后续任务替换）：

```swift
import Foundation
// askpass 模式检测在 Task 3 接入；App 启动在 Task 8 接入
print("SSH Tunnel placeholder")
```

- [ ] **Step 3: 写 `.gitignore`**（`.build/`, `dist/`, `*.app`, `.DS_Store`）、`Makefile`：

```makefile
build:
	swift build
test:
	swift test
app:
	bash scripts/make_app.sh
```

- [ ] **Step 4: 建 Resources 目录**：`Sources/SSHTunnel/Resources/en.lproj/Localizable.strings` 与 `zh-Hans.lproj/Localizable.strings`（先放一条 `"app.name" = "SSH Tunnel";` / `"app.name" = "SSH隧道";`）
- [ ] **Step 5: `swift build` 通过；`git add -A && git commit -m "chore: SPM 脚手架"`**

### Task 2: 配置模型与存储（TunnelConfig / ConfigStore）

**Files:** Create: `Sources/SSHTunnel/Core/TunnelConfig.swift`, `Sources/SSHTunnel/Core/ConfigStore.swift`, `Tests/SSHTunnelTests/ConfigStoreTests.swift`

- [ ] **Step 1: 写 TunnelConfig.swift**（完整代码）：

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
    var username: String = ""      // 空 = 交给 ssh 默认/config
    var auth: AuthMethod = .defaultKey
    var localPort: Int = 1080
    var remoteHost: String = ""    // 仅 localForward
    var remotePort: Int = 0        // 仅 localForward
    var autoConnect: Bool = false
}
```

- [ ] **Step 2: 写失败测试 ConfigStoreTests**：临时目录（`SSHTUNNEL_DATA_DIR`）下：a) 保存 2 条配置→重新加载相等；b) 写入损坏 JSON→load 返回空数组、坏文件被改名为 `tunnels.json.bak`；c) 文件不存在→返回空数组
- [ ] **Step 3: 跑测试确认失败（类型不存在）**：`swift test 2>&1 | tail -5`
- [ ] **Step 4: 实现 ConfigStore**：`AppPaths.dataDir`（读 `SSHTUNNEL_DATA_DIR` 否则默认路径，`createDirectory withIntermediateDirectories`）；`load() -> [TunnelConfig]`、`save([TunnelConfig])`（`Data.write(.atomic)`）；load 解码失败时 `FileManager.moveItem` 为 .bak 并返回 `[]`
- [ ] **Step 5: `swift test` 全绿；commit `feat: 配置模型与 JSON 存储`**

### Task 3: 钥匙串与 askpass（KeychainStore / Askpass）

**Files:** Create: `Sources/SSHTunnel/Core/KeychainStore.swift`, `Sources/SSHTunnel/Core/Askpass.swift`, `Tests/SSHTunnelTests/KeychainStoreTests.swift`; Modify: `Sources/SSHTunnel/main.swift`

- [ ] **Step 1: 写失败测试 KeychainStoreTests**：set→get 相等；set 两次→get 为新值；delete→get nil。用固定测试 UUID，`tearDown` 里 delete。整个用例包裹 `try XCTSkipIf(ProcessInfo.processInfo.environment["CI"] != nil)` 以防无钥匙串环境
- [ ] **Step 2: 实现 KeychainStore**（`SecItemCopyMatching`/`SecItemAdd`/`SecItemUpdate`/`SecItemDelete`，`kSecClassGenericPassword`，service=`com.sshtunnel.app`，account=UUID 字符串；错误码非 `errSecSuccess`/`errSecItemNotFound` 时 throw）
- [ ] **Step 3: `swift test` 全绿**
- [ ] **Step 4: 实现 Askpass.swift + main.swift 接线**（完整代码）：

```swift
// Askpass.swift
import Foundation

enum Askpass {
    /// ssh 以 SSH_ASKPASS 回调本二进制时的处理。返回 true 表示已处理（调用方应 exit）。
    static func runIfNeeded() -> Bool {
        guard let idStr = ProcessInfo.processInfo.environment["SSHTUNNEL_ASKPASS_ID"],
              let id = UUID(uuidString: idStr) else { return false }
        let prompt = CommandLine.arguments.dropFirst().first ?? ""
        // accept-new 下不应出现 yes/no 确认，防御性处理
        if prompt.localizedCaseInsensitiveContains("yes/no") { print("yes"); return true }
        if let secret = try? KeychainStore().get(id: id), let s = secret {
            print(s)
            return true
        }
        return true // 拿不到密码也要退出，让 ssh 认证失败而不是挂起
    }
}
```

```swift
// main.swift
import Foundation
if Askpass.runIfNeeded() { exit(0) }
SSHTunnelApp.main()   // Task 8 前先注释此行，保留 print 占位
```

- [ ] **Step 5: commit `feat: 钥匙串存储与 askpass 回调`**

### Task 4: 命令构造、退避、stderr 分类（三个纯函数单元）

**Files:** Create: `Sources/SSHTunnel/Core/SSHCommandBuilder.swift`, `Core/Backoff.swift`, `Core/StderrClassifier.swift` + 对应三个测试文件

- [ ] **Step 1: 写失败测试 SSHCommandBuilderTests**，断言完整 argv。socks5+默认密钥+无用户名：

```
["/usr/bin/ssh", "-N", "-D", "10081", "-p", "22",
 "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
 "-o", "ExitOnForwardFailure=yes", "-o", "ConnectTimeout=10",
 "-o", "StrictHostKeyChecking=accept-new", "host1"]
```

localForward+keyFile(passphrase)：含 `"-L", "8888:10.0.0.5:8888", "-i", "/path/key"`，target 为 `"user@host2"`，env 含 `SSH_ASKPASS`（= `CommandLine.arguments[0]` 解析出的绝对路径）、`SSH_ASKPASS_REQUIRE=force`、`SSHTUNNEL_ASKPASS_ID=<uuid>`、`DISPLAY=:0`（兼容旧逻辑无害）。password：额外 `"-o", "NumberOfPasswordPrompts=1", "-o", "PreferredAuthentications=password,keyboard-interactive"`，env 同上。defaultKey 或 keyFile(hasPassphrase:false)：env 不含 askpass 变量
- [ ] **Step 2: 实现 `SSHCommandBuilder.build(config:) -> (argv: [String], env: [String: String])`**：env 基于 `ProcessInfo.processInfo.environment` 增量合并（保留 SSH_AUTH_SOCK 等）
- [ ] **Step 3: 写失败测试 BackoffTests + StderrClassifierTests**：退避 `delay(attempt:)`: attempt 0→1s, 1→2s, 2→4s, …, ≥6→60s 封顶。分类器输入 stderr 尾部文本返回 `enum FailureKind { case authFailed, portInUse, hostKeyChanged, transient }`，特征：`Permission denied`/`Too many authentication failures`→authFailed；`Address already in use`→portInUse；`REMOTE HOST IDENTIFICATION HAS CHANGED`→hostKeyChanged；其余→transient
- [ ] **Step 4: 实现两个纯函数，`swift test` 全绿；commit `feat: 命令构造/退避/stderr分类`**

### Task 5: 进程层（ProcessProbe / PortProbe / ProcessRegistry / ProcessLauncher）

**Files:** Create: `Core/ProcessProbe.swift`, `Core/PortProbe.swift`, `Core/ProcessRegistry.swift`, `Core/ProcessLauncher.swift` + `ProcessProbeTests.swift`, `ProcessRegistryTests.swift`

- [ ] **Step 1: 定义协议与真实现 ProcessProbe**：

```swift
protocol ProcessProbing {
    /// 返回 nil 表示进程不存在
    func info(pid: pid_t) -> (startTime: Date, argv: [String])?
}
```

真实现：`sysctl(CTL_KERN, KERN_PROC, KERN_PROC_PID, pid)` 取 `kinfo_proc.kp_proc.p_starttime`；argv 用 `sysctl(CTL_KERN, KERN_PROCARGS2, pid)` 解析（int32 argc + exec_path + NUL 填充 + argv 各项 NUL 分隔——注意 exec_path 后可能有多个 NUL）。测试：spawn `/bin/sleep 30`，probe 返回 argv `["/bin/sleep","30"]`（或 argv[0] 以 sleep 结尾）、startTime 距现在 < 5s；kill 后 probe 返回 nil
- [ ] **Step 2: 实现 PortProbe（bind 探测法）**：`static func isListening(port: UInt16) -> Bool` —— socket/bind 到 `127.0.0.1:port`，bind 失败 errno==EADDRINUSE → true（有人在监听），成功 → close 后 false。测试：随机高位端口 false；自己 listen 后 true
- [ ] **Step 3: 写失败测试 ProcessRegistryTests**（注入 mock ProcessProbing 与临时数据目录）：a) register→running.json 含记录；unregister→移除；b) `reconcile()`：记录 {pid 存活+startTime/argv 匹配}→返回 `.adoptable(record)`；pid 不存在→`.stale`；argv 不匹配→`.stale`；startTime 偏差 >2s→`.stale`；stale 记录被清除
- [ ] **Step 4: 实现 ProcessRegistry**：

```swift
struct RunningRecord: Codable, Equatable {
    let tunnelID: UUID
    let pid: Int32
    let startTime: Date
    let argv: [String]
}
final class ProcessRegistry {
    init(probe: ProcessProbing, dataDir: URL)   // running.json 原子读写
    func register(_ r: RunningRecord) throws
    func unregister(tunnelID: UUID) throws
    func reconcile() -> [UUID: RunningRecord]   // 返回可收养记录；stale 的清掉
    func allPIDs() -> [pid_t]
}
```

- [ ] **Step 5: 实现 ProcessLauncher 协议 + 真实现**：

```swift
protocol TunnelProcessHandle: AnyObject {
    var pid: pid_t { get }
    var onExit: ((Int32) -> Void)? { get set }   // 参数：exit code（收养进程给 -1）
    var stderrTail: String { get }               // 最近 4KB
    func terminate()                             // SIGTERM
    func kill9()                                 // SIGKILL
}
protocol ProcessLaunching {
    func launch(argv: [String], env: [String: String]) throws -> TunnelProcessHandle
    func adopt(pid: pid_t) -> TunnelProcessHandle   // DispatchSource.makeProcessSource(.exit) 监控
}
```

真实现：launch 用 Foundation `Process`（stderr Pipe → 环形缓冲 4KB，`terminationHandler` 派发到主队列调 onExit）；adopt 用 `DispatchSource.makeProcessSource(identifier:eventMask:.exit)`，terminate/kill9 用 `Darwin.kill(pid, SIGTERM/SIGKILL)`
- [ ] **Step 6: `swift test` 全绿；commit `feat: 进程探测/端口探测/进程登记/进程拉起`**

## Chunk 2: 状态机、聚合与 UI（Task 6-9）

### Task 6: TunnelController 状态机

**Files:** Create: `Core/TunnelState.swift`, `Core/TunnelController.swift`, `Tests/SSHTunnelTests/TunnelControllerTests.swift`

- [ ] **Step 1: 定义 TunnelState**：

```swift
enum TunnelState: Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case error(FailureKind)
}
```

- [ ] **Step 2: 写失败测试 TunnelControllerTests**（注入 mock：ProcessLaunching、端口探测闭包 `(UInt16)->Bool`、调度器抽象——用 `DispatchQueue` + 可注入 `scheduler: (TimeInterval, @escaping ()->Void)->Cancellable` 形式，测试里立即执行并记录延迟）。用例：
  - connect() → 状态 connecting；端口探测 true 后 → connected；registry.register 被调用
  - connected 后 handle.onExit(-1) → reconnecting(attempt:1)，调度延迟 1s；再次失败 → 2s、4s
  - connected 稳定 30s（触发稳定回调）后断开 → attempt 从 1 重新开始
  - stderr 含 `Permission denied` 且进程退出 → error(.authFailed)，不再调度重连
  - disconnect() 手动 → 调 terminate、状态 disconnected、进程退出回调不触发重连、registry.unregister 被调用
  - adopt(record:) → 状态直接 connected，onExit 后正常走重连
  - networkBecameAvailable() 在 reconnecting 时 → 取消待定延迟立即重连；networkLost() → 取消待定重试
- [ ] **Step 3: 实现 TunnelController**（`@MainActor final class TunnelController: ObservableObject`，`@Published var state`；持有 config、launcher、registry、portProbe、scheduler；内部方法 `spawn()` 组合 SSHCommandBuilder；端口探测轮询 500ms、20s 窗口；30s 稳定计时器归零 attempt；所有回调切主线程）。**注意**：onExit 到达时先看是否手动断开意图（`userInitiatedStop` 标志），再用 StderrClassifier 分类决定 error 还是 reconnecting
- [ ] **Step 4: `swift test` 全绿；commit `feat: 隧道状态机与自动重连`**

### Task 7: NetworkMonitor 与 TunnelManager

**Files:** Create: `Core/NetworkMonitor.swift`, `Core/TunnelManager.swift`

- [ ] **Step 1: NetworkMonitor**：包 `NWPathMonitor`，`var onChange: ((Bool) -> Void)?`（satisfied 与否），主队列回调，可 start/stop。不写单测（薄包装，集成验证）
- [ ] **Step 2: TunnelManager**（`@MainActor final class`，`@Published var controllers: [TunnelController]`）：
  - `init`：装配真实依赖；`bootstrap()`：load 配置 → `registry.reconcile()` → 匹配 tunnelID 的收养（`controller.adopt(record:)`）→ 其余按 `autoConnect` 连接
  - CRUD：add/update/delete（delete：先 disconnect、删钥匙串条目、存盘）；update 时若该隧道已连接，由 UI 决定是否立即重连
  - `shutdownAll()`：对所有活动进程 SIGTERM → 最多等 3s（轮询 registry.allPIDs 存活）→ SIGKILL 残余 → 清空 running.json。**同步阻塞实现**（在 applicationShouldTerminate 里调用）
  - NetworkMonitor 接线：satisfied→广播 `networkBecameAvailable()`；否则 `networkLost()`
- [ ] **Step 3: `swift build` 通过；commit `feat: 聚合管理器与网络感知`**

### Task 8: SwiftUI 应用与菜单栏 UI

**Files:** Create: `App/SSHTunnelApp.swift`, `App/AppDelegate.swift`, `UI/MenuContent.swift`; Modify: `main.swift`（启用 `SSHTunnelApp.main()`）

- [ ] **Step 1: SSHTunnelApp**：

```swift
struct SSHTunnelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var manager = TunnelManager.shared
    var body: some Scene {
        MenuBarExtra {
            MenuContent().environmentObject(manager)
        } label: {
            Image(systemName: manager.aggregateIcon)  // 全断 lock.slash / 部分 lock / 全连 lock.fill / 错误 exclamationmark.shield
        }
        Window(String(localized: "settings.title", bundle: .module), id: "settings") {
            SettingsView().environmentObject(manager)
        }.windowResizability(.contentSize)
    }
}
```

- [ ] **Step 2: AppDelegate**：`applicationDidFinishLaunching` 调 `manager.bootstrap()` 并 `NSApp.setActivationPolicy(.accessory)` 兜底；`applicationShouldTerminate` 调 `manager.shutdownAll()` 后 `.terminateNow`；注册 SIGTERM `DispatchSourceSignal` 走同一清理
- [ ] **Step 3: MenuContent**：ForEach controllers——状态圆点（●，`foregroundStyle` 灰/黄/绿/红）+ 名称 + Toggle（绑定 connect/disconnect）；error 态附一行小字原因；分隔线后：全部断开、设置…（`openWindow(id:"settings")` + `NSApp.activate(ignoringOtherApps:true)`）、退出（`NSApp.terminate`）
- [ ] **Step 4: `swift build` 通过；手动冒烟（`swift run` 出现菜单栏图标）；commit `feat: 菜单栏应用骨架`**

### Task 9: 配置窗口、开机自启、本地化、.app 组装

**Files:** Create: `UI/SettingsView.swift`, `UI/TunnelFormView.swift`, `UI/GeneralSettingsView.swift`, `scripts/make_app.sh`; Modify: Resources 两个 `Localizable.strings`, `README.md`

- [ ] **Step 1: SettingsView**：`NavigationSplitView`——左侧 List(选中绑定) + 底部 +/- 按钮；右侧 TabView：隧道表单 / 通用设置
- [ ] **Step 2: TunnelFormView**：Form 分组——名称；模式 Picker(segmented)；主机/端口/用户名；认证 Picker（默认密钥/指定密钥/密码）→ 动态显隐：keyFile 显示路径输入+浏览按钮（NSOpenPanel）+"密钥有密码"Toggle+passphrase SecureField；password 显示 SecureField；SOCKS5 显示本地端口；localForward 显示本地端口+远端地址+远端端口；自动连接 Toggle。保存按钮：passphrase/密码写 KeychainStore；若该隧道当前已连接弹确认「重连以生效？」（确认→disconnect+connect）
- [ ] **Step 3: GeneralSettingsView**：开机自启 Toggle → `SMAppService.mainApp.register()/unregister()`（读取 `SMAppService.mainApp.status` 初始化；SPM 下 `swift run` 会失败属预期，做错误提示不崩溃）
- [ ] **Step 4: 本地化**：所有 UI 字符串走 `String(localized:bundle:.module)`；补齐 en/zh-Hans 两份 strings
- [ ] **Step 5: make_app.sh**（完整脚本）：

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

- [ ] **Step 6: `make app` 成功产出、`swift test` 全绿；写 README（构建、使用、注意事项）；commit `feat: 配置窗口/开机自启/本地化/app打包`**

### Task 10: 收尾验证

- [ ] **Step 1: 全量 `swift test` + `make app`，确认零失败零警告（可接受的第三方警告除外）**
- [ ] **Step 2: 手工验证清单写入 README**：真实主机连通 SOCKS5（`curl --socks5 127.0.0.1:<port>`）、端口转发（`curl 127.0.0.1:<port>`）、kill -9 应用后重启收养、菜单退出后 `pgrep ssh` 无残留、开机自启（需将 .app 放入 /Applications）
- [ ] **Step 3: commit + 汇总报告**
