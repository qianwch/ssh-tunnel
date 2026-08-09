import Foundation

enum TunnelMode: String, Codable, CaseIterable {
    case socks5        // ssh -N -D localPort
    case localForward  // ssh -N -L localPort:remoteHost:remotePort
}

enum AuthMethod: Codable, Equatable {
    case defaultKey
    case keyFile(path: String, hasPassphrase: Bool)
    case password
}

struct TunnelConfig: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String = ""
    var mode: TunnelMode = .socks5
    var sshHost: String = ""
    var sshPort: Int = 22
    var username: String = ""      // 空 = 交给 ssh 默认/config
    var auth: AuthMethod = .defaultKey
    var localPort: Int = 1080
    var remoteHost: String = ""    // 仅 localForward
    var remotePort: Int = 0        // 仅 localForward
    var autoConnect: Bool = false
}
