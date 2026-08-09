import Foundation

/// 由 TunnelConfig 构造 ssh 子进程的 argv 与环境变量（纯函数，顺序确定）。
enum SSHCommandBuilder {
    /// 固定 -o 选项，顺序即 argv 顺序
    private static let fixedOptions = [
        "ServerAliveInterval=15",
        "ServerAliveCountMax=3",
        "ExitOnForwardFailure=yes",
        "ConnectTimeout=10",
        "StrictHostKeyChecking=accept-new",
    ]

    static func build(config: TunnelConfig) -> (argv: [String], env: [String: String]) {
        var argv = ["/usr/bin/ssh", "-N"]

        switch config.mode {
        case .socks5:
            argv += ["-D", String(config.localPort)]
        case .localForward:
            argv += ["-L", "\(config.localPort):\(config.remoteHost):\(config.remotePort)"]
        }

        argv += ["-p", String(config.sshPort)]
        for opt in fixedOptions {
            argv += ["-o", opt]
        }

        var needsAskpass = false
        switch config.auth {
        case .defaultKey:
            break
        case .keyFile(let path, let hasPassphrase):
            argv += ["-i", path]
            needsAskpass = hasPassphrase
        case .password:
            // 显式限定认证方式，避免 ssh 先尝试密钥浪费认证次数
            argv += [
                "-o", "NumberOfPasswordPrompts=1",
                "-o", "PreferredAuthentications=password,keyboard-interactive",
            ]
            needsAskpass = true
        }

        argv.append(config.username.isEmpty ? config.sshHost : "\(config.username)@\(config.sshHost)")

        // 继承当前环境（保留 SSH_AUTH_SOCK 等），按需注入 askpass 变量
        var env = ProcessInfo.processInfo.environment
        if needsAskpass {
            env["SSH_ASKPASS"] = URL(fileURLWithPath: CommandLine.arguments[0])
                .standardizedFileURL.path
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["SSHTUNNEL_ASKPASS_ID"] = config.id.uuidString
            env["DISPLAY"] = ":0"
        }
        return (argv, env)
    }
}
