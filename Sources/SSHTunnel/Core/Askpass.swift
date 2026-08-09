import Foundation

enum Askpass {
    /// ssh 以 SSH_ASKPASS 回调本二进制时的处理。返回 true 表示已处理（调用方应 exit）。
    /// env/args/secretLookup 可注入以便测试；secretLookup 为 nil 时读钥匙串。
    static func runIfNeeded(
        env: [String: String] = ProcessInfo.processInfo.environment,
        args: [String] = CommandLine.arguments,
        secretLookup: ((UUID) -> String?)? = nil
    ) -> Bool {
        guard let idStr = env["SSHTUNNEL_ASKPASS_ID"],
              let id = UUID(uuidString: idStr) else { return false }
        let prompt = args.dropFirst().first ?? ""
        // accept-new 下不应出现 yes/no 确认，防御性处理
        if prompt.localizedCaseInsensitiveContains("yes/no") { print("yes"); return true }
        // 注：try? 会展平 Optional，String?? -> String?
        let lookup = secretLookup ?? { try? KeychainStore().get(id: $0) }
        if let secret = lookup(id) {
            print(secret)
            return true
        }
        return true // 拿不到密码也要退出，让 ssh 认证失败而不是挂起
    }
}
