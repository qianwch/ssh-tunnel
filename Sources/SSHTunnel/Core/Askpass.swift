import Foundation

enum Askpass {
    /// ssh 以 SSH_ASKPASS 回调本二进制时的处理。返回 true 表示已处理（调用方应 exit）。
    static func runIfNeeded() -> Bool {
        guard let idStr = ProcessInfo.processInfo.environment["SSHTUNNEL_ASKPASS_ID"],
              let id = UUID(uuidString: idStr) else { return false }
        let prompt = CommandLine.arguments.dropFirst().first ?? ""
        // accept-new 下不应出现 yes/no 确认，防御性处理
        if prompt.localizedCaseInsensitiveContains("yes/no") { print("yes"); return true }
        // 注：try? 会展平 Optional，String?? -> String?
        if let secret = try? KeychainStore().get(id: id) {
            print(secret)
            return true
        }
        return true // 拿不到密码也要退出，让 ssh 认证失败而不是挂起
    }
}
