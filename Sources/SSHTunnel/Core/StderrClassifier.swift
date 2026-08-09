import Foundation

/// ssh 退出后按 stderr 尾部内容分类失败原因
enum FailureKind: Equatable {
    case authFailed      // 认证失败：停止重连，防触发服务端 fail2ban
    case portInUse       // 本地端口占用 / 转发建立失败：停止重连
    case hostKeyChanged  // 远端主机密钥变更：停止重连并提示用户处理
    case transient       // 其余视为瞬时故障：走退避重连
    case launchFailed    // 进程拉起失败（如 ssh 二进制不存在）：停止重连（设计文档 §9）
}

enum StderrClassifier {
    static func classify(_ tail: String) -> FailureKind {
        // 快速失败特征优先于瞬时噪音；hostKeyChanged 最高优先
        if tail.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
            return .hostKeyChanged
        }
        if tail.contains("Permission denied") || tail.contains("Too many authentication failures") {
            return .authFailed
        }
        if tail.contains("Address already in use") {
            return .portInUse
        }
        return .transient
    }
}
