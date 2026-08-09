# SSH Tunnel（SSH隧道）设计文档

日期：2026-08-09
状态：已获用户批准

## 1. 项目概述

一个 macOS 纯菜单栏应用，名为 **SSH Tunnel**（中文显示名 **SSH隧道**），用于管理多条 SSH 隧道：

- **SOCKS5 动态代理**模式：等价于 `ssh -N -D 10081 user@host`
- **本地端口转发**模式：等价于 `ssh -L 8888:target:8888 user@host`

核心要求：轻量化、图形界面配置、多主机多隧道、断流检测与自动重连、崩溃后恢复接管、开机自启。

### 范围外（YAGNI）

- 不支持远程转发（`-R`）、跳板链配置界面（用户可通过 `~/.ssh/config` 的 ProxyJump 自行实现）
- 不支持 Windows / Linux
- 不内置 SSH 协议实现，不管理 known_hosts 界面

## 2. 技术选型

- **Swift + SwiftUI**，`MenuBarExtra` 实现菜单栏应用，`LSUIElement = true`（无 Dock 图标）
- 最低系统版本 **macOS 13**
- **包装系统 `/usr/bin/ssh`** 子进程，不实现 SSH 协议。收益：`~/.ssh/config`、ssh-agent、ProxyJump、known_hosts 全部继承；用户在终端能连上的主机，本应用即能连上
- 构建产物：单个 `SSH Tunnel.app`，约 2-3 MB，无运行时依赖
- 工程形态：Swift Package Manager 可执行目标 + 脚本组装 .app bundle（避免依赖 Xcode 工程文件）；XCTest 做单元测试

## 3. 架构分层

```
┌─────────────────────────────────────────┐
│ UI 层：MenuBarExtra 菜单 / 配置窗口(SwiftUI) │
├─────────────────────────────────────────┤
│ 管理层：TunnelManager（聚合）              │
│        TunnelController × N（每隧道一个）  │
├─────────────────────────────────────────┤
│ 基础层：ConfigStore(JSON) / KeychainStore  │
│        ProcessRegistry(running.json)      │
│        NetworkMonitor(NWPathMonitor)      │
└─────────────────────────────────────────┘
```

各单元职责：

| 单元 | 职责 | 依赖 |
|---|---|---|
| `TunnelConfig` | 隧道配置模型（Codable） | 无 |
| `ConfigStore` | tunnels.json 原子读写 | TunnelConfig |
| `KeychainStore` | 密码/passphrase 存取 macOS 钥匙串 | Security.framework |
| `SSHCommandBuilder` | 由配置生成 ssh 参数数组 | TunnelConfig |
| `TunnelController` | 单条隧道状态机：拉起/监控/重连 | SSHCommandBuilder, ProcessRegistry |
| `ProcessRegistry` | running.json 登记、崩溃恢复核验 | 无 |
| `NetworkMonitor` | 网络可达性变化回调 | Network.framework |
| `TunnelManager` | 聚合所有 controller，应用生命周期钩子 | 以上全部 |
| `AskpassEntry` | 本二进制以 askpass 模式被 ssh 回调时输出密码 | KeychainStore |

## 4. 数据模型

`TunnelConfig`（存于 `~/Library/Application Support/SSH Tunnel/tunnels.json`）：

```swift
struct TunnelConfig: Codable, Identifiable {
    var id: UUID
    var name: String              // 显示名
    var mode: Mode                // .socks5 | .localForward
    var sshHost: String           // 主机名/IP，或 ~/.ssh/config 别名
    var sshPort: Int              // 默认 22
    var username: String          // 可空（空则交给 ssh 默认/config）
    var auth: AuthMethod          // 见下
    var localPort: Int            // -D 或 -L 的本地监听端口
    var remoteHost: String        // 仅 localForward：远端目标地址
    var remotePort: Int           // 仅 localForward：远端目标端口
    var autoConnect: Bool         // 应用启动时自动连接
}

enum AuthMethod: Codable {
    case defaultKey                       // ssh 默认行为（~/.ssh 密钥、agent）
    case keyFile(path: String, hasPassphrase: Bool)  // 指定密钥，passphrase 存钥匙串
    case password                         // 账号密码，密码存钥匙串
}
```

钥匙串条目：service = `com.sshtunnel.app`，account = `<tunnelID>`，仅存密码/passphrase 本体；tunnels.json 中绝不出现明文密钥。

## 5. SSH 进程管理与认证注入

### 命令构造

```
/usr/bin/ssh -N \
  (-D <localPort> | -L <localPort>:<remoteHost>:<remotePort>) \
  [-p <sshPort>] [-i <keyFile>] [<username>@]<sshHost> \
  -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
  -o ExitOnForwardFailure=yes -o ConnectTimeout=10 \
  -o StrictHostKeyChecking=accept-new \
  [-o NumberOfPasswordPrompts=1 -o PreferredAuthentications=password,keyboard-interactive]（密码认证时）
```

密码认证时显式限定 `PreferredAuthentications`，避免 ssh 先尝试密钥浪费认证次数。

### 认证注入（SSH_ASKPASS 机制）

需要密码或 passphrase 时，为子进程设置环境变量：

- `SSH_ASKPASS` = 本应用可执行文件路径
- `SSH_ASKPASS_REQUIRE` = `force`
- `SSHTUNNEL_ASKPASS_ID` = 隧道 UUID

本二进制启动时若检测到自己被作为 askpass 调用（argv 特征 + 环境变量存在），则从钥匙串读取该隧道的密码写 stdout 后退出。整个应用只有一个二进制，无外部依赖。macOS 自带 OpenSSH ≥ 8.4，支持 `SSH_ASKPASS_REQUIRE=force`。

## 6. 断流检测与自动重连

### 检测

- `ServerAliveInterval=15` + `ServerAliveCountMax=3`：链路死亡后 ssh 在约 45 秒内自行退出
- 应用通过 `Process.terminationHandler`（子进程）或 kqueue `EVFILT_PROC/NOTE_EXIT`（收养的进程）感知退出

### 状态机

```
disconnected ──connect()──▶ connecting ──本地端口已监听──▶ connected
     ▲                          │失败                        │进程退出
     │手动断开                   ▼                            ▼
     ├────────────────── reconnecting ◀──────────────────────┘
     │                    （指数退避）
     │                          │stderr匹配快速失败特征
     │手动重连                   ▼
     └──────────────────────  error（不再自动重连）
```

- **connected 判定**：ssh 进程存活且本地监听端口可探测到（spawn 后每 500ms 探测一次，20 秒内未监听且进程未退出则继续等待，进程退出即走重连/错误路径）；`ssh -N` 无就绪信号，以端口监听为准
- 退避序列：1s, 2s, 4s, … 上限 60s；`connected` 后稳定 30 秒计数归零
- 手动断开 → `disconnected`，不重连；`error` 态需用户手动重连恢复
- `NetworkMonitor`：网络恢复时跳过退避立即重连；网络不可达时暂停重试

### 快速失败（停止重连）

以下情况标记为错误态并停止自动重连，菜单中红色提示：

- stderr 匹配认证失败特征（`Permission denied`、`Too many authentication failures` 等）——避免反复失败触发服务端 fail2ban
- 本地端口占用 / 转发建立失败（`ExitOnForwardFailure` 导致的退出且 stderr 匹配 `bind.*Address already in use` 等）
- 远端主机密钥变更（`REMOTE HOST IDENTIFICATION HAS CHANGED`）——`accept-new` 下会每次立即失败，必须停止重试并提示用户处理

## 7. 连接生命周期管理（防死链）

### 进程登记

拉起 ssh 后立即写 `running.json`（原子写，与 tunnels.json 同目录 `~/Library/Application Support/SSH Tunnel/`）：`{tunnelID, pid, 进程启动时间, argv}`；进程退出或手动断开时移除记录。

### 正常退出

应用退出（菜单"退出"/系统注销）：向所有受管进程发 SIGTERM（直接子进程与收养进程统一用 `kill(pid, SIGTERM)`）→ 3 秒超时补 SIGKILL → 清空 running.json → 退出。

### 崩溃恢复（启动时收养）

启动时读 running.json，对每条记录核验：PID 存活 **且** 该 PID 的进程启动时间与 argv 均与记录一致（双重核验防 PID 复用误杀）：

- 核验通过 → 收养：隧道标记 `connected`，kqueue 监控退出事件驱动后续重连
- PID 已死或核验不符 → 清除记录，按 `autoConnect` 决定是否重新拉起

收养的进程无 stderr 可读，但断流检测靠退出事件不受影响；下次重连后恢复完整监控。

## 8. 界面设计

### 菜单栏下拉菜单

- 每条隧道一行：状态圆点（灰=断开/黄=连接中·重连中/绿=已连接/红=错误）+ 名称 + 开关
- 底部：全部断开 / 设置… / 退出
- 菜单栏图标按整体状态变化（全断/部分连/全连/有错误）

### 配置窗口（SwiftUI，按需打开）

- 左侧：隧道列表 + 增删按钮
- 右侧：表单——名称、模式（分段控件）、主机、端口、用户名、认证方式、模式相关字段（SOCKS5：本地端口；转发：本地端口+远端地址+远端端口）、自动连接开关
- 表单随模式与认证方式动态显隐；密码/passphrase 输入即存钥匙串
- 删除隧道时同步删除其钥匙串条目并断开连接
- 编辑已连接的隧道：保存时提示"重连以生效"，用户确认则断开重连，否则下次连接生效
- 通用设置：开机自启开关（`SMAppService.mainApp`）

### 本地化

中英双语跟随系统语言；`CFBundleDisplayName` 本地化为「SSH隧道」/「SSH Tunnel」。

## 9. 错误处理汇总

| 场景 | 行为 |
|---|---|
| 认证失败 | 停止重连，红色错误提示 |
| 本地端口占用 | 停止重连，红色错误提示 |
| 网络断开导致的断流 | 静默自动重连（状态图标更新） |
| ssh 二进制不存在（理论上不可能） | 错误提示 |
| tunnels.json 损坏 | 备份坏文件为 .bak，从空配置启动并提示 |
| 钥匙串读取失败 | 该隧道错误态提示，不影响其他隧道 |

## 10. 测试策略

- **单元测试（XCTest）**：`SSHCommandBuilder`（各模式/认证组合的参数生成）、状态机与退避逻辑（注入 mock 时钟与 mock 进程）、`ConfigStore` 读写与坏文件恢复、`ProcessRegistry` 核验逻辑（PID 复用场景）
- **集成验证**：用假 ssh 脚本（可控退出码/延迟）验证重连与快速失败路径
- **手工验证清单**：钥匙串存取、askpass 回调、真实主机连接、崩溃恢复收养、开机自启

## 11. 交付物

- `SSH Tunnel.app`（Release 构建，含双语资源）
- 源码工程（SPM）+ 单元测试 + 构建脚本 `make app`
- README（构建与使用说明）
