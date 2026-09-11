/// Runtime state of a single tunnel (see design doc §6 state machine)
enum TunnelState: Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case error(FailureKind)
}
