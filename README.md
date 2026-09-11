# SSH Tunnel

English | [简体中文](README.zh-Hans.md)

A macOS menu bar app for managing multiple SSH tunnels, built on top of the system `/usr/bin/ssh` — no third-party dependencies.

## Features

- Two tunnel modes:
  - **SOCKS5 dynamic proxy** (equivalent to `ssh -N -D <local-port>`)
  - **Local port forwarding** (equivalent to `ssh -N -L <local-port>:<remote-host>:<remote-port>`)
- Three authentication methods: default key (`~/.ssh` / ssh config), specific key file (optionally passphrase-protected), and password
  (passwords/passphrases are stored in the system Keychain and handed to ssh via the `SSH_ASKPASS` callback — never written to disk)
- Automatic reconnection on connection loss (exponential backoff 1s→2s→4s→…→60s, counter resets after 30s of stable connection);
  reconnects immediately when the network comes back, skipping the backoff delay
- Fast-fail detection: authentication failure / local port in use / remote host key changed / ssh launch failure
  → red error state and no more auto-reconnect, avoiding server-side bans (e.g. fail2ban)
- Crash recovery: after the app crashes or is `kill -9`-ed, relaunching re-adopts still-alive ssh processes
  (verified by pid start time and command line)
- Menu bar icon reflects aggregate state: all disconnected / partially connected / all connected / error
- Launch at login (`SMAppService`); bilingual UI in English and Simplified Chinese (follows system language)

## Build

[![CI](https://github.com/qianwch/ssh-tunnel/actions/workflows/ci.yml/badge.svg)](https://github.com/qianwch/ssh-tunnel/actions/workflows/ci.yml)

Requires macOS 13+ and Xcode Command Line Tools (Swift 5.9+).

```sh
make build   # swift build
make test    # swift test
make app     # package dist/SSH Tunnel.app (bash scripts/make_app.sh, ad-hoc signed)
```

## Install

Download `SSH-Tunnel-<version>.zip` from the [Releases](https://github.com/qianwch/ssh-tunnel/releases) page, unzip, and drag "SSH Tunnel.app" into /Applications.
The app is ad-hoc signed and not notarized, so on first launch right-click → Open, or run
`xattr -d com.apple.quarantine "/Applications/SSH Tunnel.app"`.

Or build it yourself:

```sh
make app
open dist   # drag "SSH Tunnel.app" into /Applications
```

After first launch a lock icon appears in the menu bar; the app does not occupy the Dock (LSUIElement).

## Usage

### Add a tunnel

Menu bar icon → Settings… → Tunnels tab → “+” at the bottom left, fill in the form and save.

### Mode examples

| Mode | Form fields | Equivalent command |
|---|---|---|
| SOCKS5 proxy | host `example.com`, local port `1080` | `ssh -N -D 1080 user@example.com` |
| Port forward | local port `8080`, remote target `10.0.0.5:80` | `ssh -N -L 8080:10.0.0.5:80 user@example.com` |

Once connected, use `curl --socks5 127.0.0.1:1080 https://…` (SOCKS5) or access `127.0.0.1:8080` (forwarding).

### Authentication methods

- **Default key**: no `-i` passed; uses the default keys in `~/.ssh` and your ssh config;
- **Key file**: browse for a private key (opens `~/.ssh` by default); with “key has passphrase” checked, the
  passphrase is stored in the Keychain and supplied automatically via askpass at connect time;
- **Password**: the login password is stored in the Keychain (leaving the password field empty keeps the
  stored password unchanged; it is never echoed back).

### Launch at login

Settings… → General → Launch at login. Install the packaged .app into /Applications before enabling;
toggling it when running via `swift run` reports an error (expected behavior).

## Notes

- First connections use `StrictHostKeyChecking=accept-new`: the host key is recorded on first sight;
  a later host key change puts the tunnel into the error state and stops reconnecting — clean up
  `known_hosts` manually after verifying the change;
- Error states (auth failure / port in use / host key changed / launch failure) do not auto-reconnect;
  fix the configuration and click the tunnel in the menu to reconnect manually;
- Saving edits to a running tunnel asks “Reconnect to apply?”; otherwise changes take effect on next connect;
- After an abnormal exit (crash / `kill -9`), relaunching adopts still-alive ssh processes — no duplicate
  launches, no orphans left unmanaged;
- A normal quit (menu “Quit” or logout SIGTERM) terminates all managed ssh processes, leaving no strays.

## Manual verification checklist

Beyond the automated tests, walk through these against a real SSH host before a release:

1. **SOCKS5 connectivity**: add a SOCKS5 tunnel (e.g. local port 1080) → turns green →
   `curl --socks5 127.0.0.1:1080 https://example.com` succeeds;
2. **Port forward connectivity**: add a forwarding tunnel (e.g. `8080 → remote 80`) →
   `curl 127.0.0.1:8080` returns the remote service response;
3. **Crash adoption**: while connected, `kill -9 $(pgrep -x "SSH Tunnel")` (the ssh process survives) →
   relaunch the app → the tunnel shows connected immediately (adopted), and the pid from
   `pgrep -f "ssh -N"` is unchanged;
4. **Clean quit**: after “Quit” from the menu, `pgrep -f "ssh -N"` prints nothing;
5. **Launch at login**: install the `make app` output into /Applications, enable launch at login in
   Settings → log out and back in → the app reappears in the menu bar (enabling it under `swift run`
   errors as expected);
6. **Error states**: deliberately use a wrong password / an occupied local port → the icon turns into a
   warning, the menu shows a red dot with the reason, and no auto-reconnect happens.

Integration testing note: the repo's unit/integration tests (`make test`) cover the state machine,
adoption, askpass, etc. with fake ssh scripts and mocked process handles — they pass without a real SSH host.

## Design

Architecture, state machine and error handling are described in [docs/design.md](docs/design.md).

## License

[MIT](LICENSE)
