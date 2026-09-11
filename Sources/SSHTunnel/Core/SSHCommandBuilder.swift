import Foundation

/// Builds the ssh child process argv and environment variables from a TunnelConfig (pure function, deterministic order).
enum SSHCommandBuilder {
    /// Fixed -o options; their order is the argv order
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
            // Explicitly restrict the auth method so ssh does not waste auth attempts trying keys first
            argv += [
                "-o", "NumberOfPasswordPrompts=1",
                "-o", "PreferredAuthentications=password,keyboard-interactive",
            ]
            needsAskpass = true
        }

        argv.append(config.username.isEmpty ? config.sshHost : "\(config.username)@\(config.sshHost)")

        // Inherit the current environment (keeps SSH_AUTH_SOCK etc.), injecting askpass variables as needed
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
