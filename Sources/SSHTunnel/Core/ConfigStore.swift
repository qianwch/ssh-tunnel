import Foundation

/// 项目级路径约定
enum AppPaths {
    /// 数据目录：默认 ~/Library/Application Support/SSH Tunnel/，
    /// 可用环境变量 SSHTUNNEL_DATA_DIR 覆盖（测试用）。目录不存在时自动创建。
    static var dataDir: URL {
        let url: URL
        if let override = ProcessInfo.processInfo.environment["SSHTUNNEL_DATA_DIR"] {
            url = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            url = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/SSH Tunnel", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var tunnelsFile: URL {
        dataDir.appendingPathComponent("tunnels.json")
    }

    /// Keychain 约定
    static let keychainService = "com.sshtunnel.app"
}

struct ConfigStore {
    func load() -> [TunnelConfig] {
        let file = AppPaths.tunnelsFile
        guard let data = try? Data(contentsOf: file) else { return [] }
        do {
            return try JSONDecoder().decode([TunnelConfig].self, from: data)
        } catch {
            // 损坏文件：改名为 .bak，返回空数组
            let bak = file.deletingPathExtension().appendingPathExtension("json.bak")
            try? FileManager.default.removeItem(at: bak)
            try? FileManager.default.moveItem(at: file, to: bak)
            return []
        }
    }

    func save(_ tunnels: [TunnelConfig]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(tunnels)
        try data.write(to: AppPaths.tunnelsFile, options: .atomic)
    }
}
