/// 单条隧道的运行状态（见设计文档 §6 状态机）
enum TunnelState: Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case error(FailureKind)
}
