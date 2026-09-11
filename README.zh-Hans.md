# SSH Tunnel（SSH隧道）

[English](README.md) | 简体中文

macOS 菜单栏应用：管理多条 SSH 隧道，基于系统 `/usr/bin/ssh` 子进程，无第三方依赖。

## 功能特性

- 两种隧道模式：
  - **SOCKS5 动态代理**（等价于 `ssh -N -D <本地端口>`）
  - **本地端口转发**（等价于 `ssh -N -L <本地端口>:<远端地址>:<远端端口>`）
- 三种认证方式：默认密钥（`~/.ssh` / ssh config）、指定密钥文件（可带密码）、账号密码
  （密码/密钥密码存系统钥匙串，经 `SSH_ASKPASS` 回调传给 ssh，不落盘）
- 断线自动重连（1s→2s→4s→…→60s 指数退避，连接稳定 30 秒后计数归零）；
  网络恢复时跳过退避立即重连
- 快速失败识别：认证失败 / 本地端口占用 / 远端主机密钥变更 / ssh 拉起失败
  → 红色错误态并停止自动重连，避免触发服务端封禁
- 应用崩溃或被 `kill -9` 后重启：自动“收养”仍存活的 ssh 进程（校验 pid 启动时间与命令行）
- 菜单栏图标聚合状态：全断 / 部分连接 / 全部连接 / 有错误
- 开机自启（`SMAppService`）；中英双语界面（跟随系统语言）

## 构建

[![CI](https://github.com/qianwch/ssh-tunnel/actions/workflows/ci.yml/badge.svg)](https://github.com/qianwch/ssh-tunnel/actions/workflows/ci.yml)

要求 macOS 13+、Xcode 命令行工具（Swift 5.9+）。

```sh
make build   # swift build
make test    # swift test
make app     # 打包 dist/SSH Tunnel.app（bash scripts/make_app.sh，ad-hoc 签名）
```

## 安装

从 [Releases](https://github.com/qianwch/ssh-tunnel/releases) 页面下载 `SSH-Tunnel-<version>.zip`，解压后将 "SSH Tunnel.app" 拖入 /Applications。
应用为 ad-hoc 签名、未公证，首次启动请右键 → 打开，或执行
`xattr -d com.apple.quarantine "/Applications/SSH Tunnel.app"`。

也可以自行构建：

```sh
make app
open dist   # 将 "SSH Tunnel.app" 拖入 /Applications
```

首次启动后菜单栏出现锁形图标；应用不占用 Dock（LSUIElement）。

## 使用说明

### 添加隧道

菜单栏图标 → 设置… → 隧道 Tab → 左下 “+”，填写表单后保存。

### 两种模式示例

| 模式 | 表单填写 | 等价命令行 |
|---|---|---|
| SOCKS5 代理 | 主机 `example.com`、本地端口 `1080` | `ssh -N -D 1080 user@example.com` |
| 端口转发 | 本地端口 `8080`、远端目标 `10.0.0.5:80` | `ssh -N -L 8080:10.0.0.5:80 user@example.com` |

连上后即可 `curl --socks5 127.0.0.1:1080 https://…`（SOCKS5）或访问 `127.0.0.1:8080`（转发）。

### 认证三方式

- **默认密钥**：不传 `-i`，走 `~/.ssh` 默认密钥与 ssh config；
- **指定密钥文件**：浏览选择私钥（默认打开 `~/.ssh`）；勾选“密钥有密码”后输入的
  密码存入钥匙串，连接时经 askpass 自动应答；
- **密码**：登录密码存入钥匙串（表单中密码框留空表示保持已存密码不变，绝不回显）。

### 开机自启

设置… → 通用 → 开机自启。需将打包后的 .app 安装到 /Applications 后启用；
`swift run` 直跑可执行文件时该开关会报错（预期行为）。

## 注意事项

- 首次连接新主机采用 `StrictHostKeyChecking=accept-new`：自动记录首见主机密钥；
  此后密钥变更会进入错误态并停止重连，需人工确认后清理 `known_hosts`；
- 错误态（认证失败/端口占用/密钥变更/拉起失败）不会自动重连，修正配置后在菜单点击该隧道手动重连；
- 编辑“正在运行”的隧道保存时会询问「重连以生效？」，稍后则下次连接生效；
- 应用异常退出（崩溃/`kill -9`）后重启会收养仍存活的 ssh 进程，不会重复拉起或漏管；
- 正常退出（菜单“退出”或系统注销 SIGTERM）会终止全部受管 ssh 进程，不留孤儿。

## 手工验证清单

自动化测试之外，发布前建议用真实 SSH 主机走一遍：

1. **SOCKS5 连通**：添加 SOCKS5 隧道（本地端口如 1080）→ 连接变绿 →
   `curl --socks5 127.0.0.1:1080 https://example.com` 返回正常；
2. **端口转发连通**：添加转发隧道（如 `8080 → 远端 80`）→
   `curl 127.0.0.1:8080` 返回远端服务响应；
3. **崩溃收养**：隧道连接中 `kill -9 $(pgrep -x "SSH Tunnel")` 杀掉应用（ssh 进程仍在）→
   重启应用 → 隧道直接显示已连接（收养），`pgrep -f "ssh -N"` 的 pid 未变；
4. **退出无残留**：菜单“退出”后 `pgrep -f "ssh -N"` 无输出；
5. **开机自启**：`make app` 产物放入 /Applications 启动，设置中开启开机自启 →
   注销重登后应用自动出现在菜单栏（`swift run` 下开启会提示错误属预期）；
6. **错误态**：故意填错密码/占用的本地端口 → 图标变警示、菜单显示红点与原因，
   且不再自动重连。

集成测试说明：仓库单元/集成测试（`make test`）使用假 ssh 脚本与 mock
进程句柄覆盖状态机、收养、askpass 等逻辑，无需真实 SSH 主机即可全绿。

## 设计文档

架构、状态机与错误处理见 [docs/design.md](docs/design.md)（英文）。

## 许可证

[MIT](LICENSE)
