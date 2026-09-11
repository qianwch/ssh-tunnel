# SSH Tunnel (SSH隧道) Design Document

Date: 2026-08-09
Status: Implemented (v1.0.0)

## 1. Project Overview

A macOS menu-bar-only application named **SSH Tunnel** (Chinese display name **SSH隧道**), used to manage multiple SSH tunnels:

- **SOCKS5 dynamic proxy** mode: equivalent to `ssh -N -D 10081 user@host`
- **Local port forwarding** mode: equivalent to `ssh -L 8888:target:8888 user@host`

Core requirements: lightweight, GUI-based configuration, multiple hosts and tunnels, broken-connection detection with automatic reconnection, recovery/adoption after a crash, launch at login.

### Out of scope (YAGNI)

- No support for remote forwarding (`-R`) or a jump-host chain configuration UI (users can achieve this themselves via ProxyJump in `~/.ssh/config`)
- No support for Windows / Linux
- No built-in SSH protocol implementation, no known_hosts management UI

## 2. Technology Choices

- **Swift + SwiftUI**, menu bar app implemented with `MenuBarExtra`, `LSUIElement = true` (no Dock icon)
- Minimum system version **macOS 13**
- **Wrap the system `/usr/bin/ssh`** as a subprocess; do not implement the SSH protocol. Benefits: `~/.ssh/config`, ssh-agent, ProxyJump, and known_hosts are all inherited; any host the user can reach from the terminal, this app can reach too
- Build artifact: a single `SSH Tunnel.app`, roughly 2-3 MB, no runtime dependencies
- Project form: Swift Package Manager executable target + a script that assembles the .app bundle (avoids depending on Xcode project files); XCTest for unit tests

## 3. Architecture Layers

```
┌─────────────────────────────────────────┐
│ UI layer: MenuBarExtra menu / settings window (SwiftUI) │
├─────────────────────────────────────────┤
│ Management layer: TunnelManager (aggregator)  │
│        TunnelController × N (one per tunnel)  │
├─────────────────────────────────────────┤
│ Foundation layer: ConfigStore(JSON) / KeychainStore │
│        ProcessRegistry(running.json)      │
│        NetworkMonitor(NWPathMonitor)      │
└─────────────────────────────────────────┘
```

Responsibilities of each unit:

| Unit | Responsibility | Dependencies |
|---|---|---|
| `TunnelConfig` | Tunnel configuration model (Codable) | None |
| `ConfigStore` | Atomic read/write of tunnels.json | TunnelConfig |
| `KeychainStore` | Store/retrieve passwords/passphrases in the macOS Keychain | Security.framework |
| `SSHCommandBuilder` | Generate the ssh argument array from a configuration | TunnelConfig |
| `TunnelController` | Per-tunnel state machine: spawn/monitor/reconnect | SSHCommandBuilder, ProcessRegistry |
| `ProcessRegistry` | running.json registration, crash-recovery verification | None |
| `NetworkMonitor` | Network reachability change callbacks | Network.framework |
| `TunnelManager` | Aggregates all controllers, application lifecycle hooks | All of the above |
| `AskpassEntry` | When this binary is invoked by ssh in askpass mode, output the password | KeychainStore |

## 4. Data Model

`TunnelConfig` (stored at `~/Library/Application Support/SSH Tunnel/tunnels.json`):

```swift
struct TunnelConfig: Codable, Identifiable {
    var id: UUID
    var name: String              // Display name
    var mode: Mode                // .socks5 | .localForward
    var sshHost: String           // Hostname/IP, or a ~/.ssh/config alias
    var sshPort: Int              // Default 22
    var username: String          // May be empty (empty = defer to ssh defaults/config)
    var auth: AuthMethod          // See below
    var localPort: Int            // Local listening port for -D or -L
    var remoteHost: String        // localForward only: remote target address
    var remotePort: Int           // localForward only: remote target port
    var autoConnect: Bool         // Connect automatically at app launch
}

enum AuthMethod: Codable {
    case defaultKey                       // ssh default behavior (~/.ssh keys, agent)
    case keyFile(path: String, hasPassphrase: Bool)  // Specified key; passphrase stored in Keychain
    case password                         // Username/password; password stored in Keychain
}
```

Keychain entries: service = `io.github.qianwch.sshtunnel`, account = `<tunnelID>`, storing only the password/passphrase itself; plaintext secrets never appear in tunnels.json.

## 5. SSH Process Management and Authentication Injection

### Command construction

```
/usr/bin/ssh -N \
  (-D <localPort> | -L <localPort>:<remoteHost>:<remotePort>) \
  [-p <sshPort>] [-i <keyFile>] [<username>@]<sshHost> \
  -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
  -o ExitOnForwardFailure=yes -o ConnectTimeout=10 \
  -o StrictHostKeyChecking=accept-new \
  [-o NumberOfPasswordPrompts=1 -o PreferredAuthentications=password,keyboard-interactive] (for password authentication)
```

For password authentication, explicitly constrain `PreferredAuthentications` to keep ssh from trying keys first and wasting authentication attempts.

### Authentication injection (SSH_ASKPASS mechanism)

When a password or passphrase is needed, set environment variables for the subprocess:

- `SSH_ASKPASS` = path to this app's executable
- `SSH_ASKPASS_REQUIRE` = `force`
- `SSHTUNNEL_ASKPASS_ID` = the tunnel's UUID

At startup, if this binary detects it is being invoked as askpass (argv signature + presence of the environment variable), it reads that tunnel's password from the Keychain, writes it to stdout, and exits. The whole app is a single binary with no external dependencies. macOS ships OpenSSH ≥ 8.4, which supports `SSH_ASKPASS_REQUIRE=force`.

## 6. Broken-Connection Detection and Automatic Reconnection

### Detection

- `ServerAliveInterval=15` + `ServerAliveCountMax=3`: after the link dies, ssh exits on its own within about 45 seconds
- The app detects exit via `Process.terminationHandler` (child processes) or kqueue `EVFILT_PROC/NOTE_EXIT` (adopted processes)

### State machine

```
disconnected ──connect()──▶ connecting ──local port listening──▶ connected
     ▲                          │failure                      │process exit
     │manual disconnect          ▼                            ▼
     ├────────────────── reconnecting ◀──────────────────────┘
     │                    (exponential backoff)
     │                          │stderr matches fast-fail signature
     │manual reconnect           ▼
     └──────────────────────  error (no further automatic reconnection)
```

- **connected determination**: the ssh process is alive and the local listening port is detectable (probe every 500ms after spawn; if not listening within 20 seconds and the process has not exited, keep waiting; if the process exits, take the reconnect/error path); `ssh -N` provides no readiness signal, so port listening is the criterion
- Backoff sequence: 1s, 2s, 4s, … capped at 60s; the counter resets to zero after 30 seconds of stability in `connected`
- Manual disconnect → `disconnected`, no reconnection; the `error` state requires a manual reconnect by the user to recover
- `NetworkMonitor`: when the network recovers, skip the backoff and reconnect immediately; when the network is unreachable, pause retries

### Fast failure (stop reconnecting)

The following cases are marked as the error state and automatic reconnection stops, with a red indicator in the menu:

- stderr matches authentication-failure signatures (`Permission denied`, `Too many authentication failures`, etc.) — avoids repeated failures triggering server-side fail2ban
- Local port in use / forwarding setup failure (exit caused by `ExitOnForwardFailure` with stderr matching `bind.*Address already in use`, etc.)
- Remote host key changed (`REMOTE HOST IDENTIFICATION HAS CHANGED`) — under `accept-new` this fails immediately every time; retries must stop and the user must be prompted to handle it

## 7. Connection Lifecycle Management (Preventing Orphaned Links)

### Process registration

Immediately after spawning ssh, write `running.json` (atomic write, in the same directory as tunnels.json, `~/Library/Application Support/SSH Tunnel/`): `{tunnelID, pid, process start time, argv}`; remove the record when the process exits or is manually disconnected.

### Normal exit

App exit (menu "Quit" / system logout): send SIGTERM to all managed processes (direct children and adopted processes uniformly via `kill(pid, SIGTERM)`) → after a 3-second timeout follow up with SIGKILL → clear running.json → exit.

### Crash recovery (adoption at startup)

At startup, read running.json and verify each record: the PID is alive **and** that PID's process start time and argv both match the record (double verification to prevent killing the wrong process due to PID reuse):

- Verification passes → adopt: mark the tunnel `connected`, and kqueue monitoring of the exit event drives subsequent reconnection
- PID is dead or verification fails → clear the record, and decide whether to respawn based on `autoConnect`

Adopted processes have no readable stderr, but broken-connection detection relies on exit events and is unaffected; full monitoring is restored after the next reconnection.

## 8. UI Design

### Menu bar dropdown menu

- One row per tunnel: status dot (gray=disconnected / yellow=connecting·reconnecting / green=connected / red=error) + name + toggle
- Bottom: Disconnect All / Settings… / Quit
- The menu bar icon changes with the overall state (all disconnected / partially connected / all connected / has errors)

### Settings window (SwiftUI, opened on demand)

- Left: tunnel list + add/remove buttons
- Right: form — name, mode (segmented control), host, port, username, authentication method, mode-specific fields (SOCKS5: local port; forwarding: local port + remote address + remote port), auto-connect toggle
- The form shows/hides fields dynamically based on mode and authentication method; passwords/passphrases are stored in the Keychain as they are entered
- Deleting a tunnel also deletes its Keychain entry and disconnects it
- Editing a connected tunnel: on save, prompt "reconnect to apply"; if the user confirms, disconnect and reconnect, otherwise it takes effect on the next connection
- General settings: launch-at-login toggle (`SMAppService.mainApp`)

### Localization

Bilingual Chinese/English following the system language; `CFBundleDisplayName` localized as "SSH隧道" / "SSH Tunnel".

## 9. Error Handling Summary

| Scenario | Behavior |
|---|---|
| Authentication failure | Stop reconnecting, red error indicator |
| Local port in use | Stop reconnecting, red error indicator |
| Connection drop caused by network loss | Silent automatic reconnection (status icon updates) |
| ssh binary missing (theoretically impossible) | Error indicator |
| tunnels.json corrupted | Back up the bad file as .bak, start from an empty configuration and notify |
| Keychain read failure | Error state indicator for that tunnel only; other tunnels unaffected |

## 10. Testing Strategy

- **Unit tests (XCTest)**: `SSHCommandBuilder` (argument generation for each mode/authentication combination), the state machine and backoff logic (injecting a mock clock and mock process), `ConfigStore` read/write and bad-file recovery, `ProcessRegistry` verification logic (PID-reuse scenario)
- **Integration verification**: use a fake ssh script (controllable exit codes/delays) to verify the reconnection and fast-failure paths
- **Manual verification checklist**: Keychain store/retrieve, askpass callback, real-host connection, crash-recovery adoption, launch at login

## 11. Deliverables

- `SSH Tunnel.app` (Release build, with bilingual resources)
- Source project (SPM) + unit tests + build script `make app`
- README (build and usage instructions)
