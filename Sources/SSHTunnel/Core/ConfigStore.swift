import Foundation

/// 项目级路径约定
enum AppPaths {
    /// 数据目录：默认 ~/Library/Application Support/SSH Tunnel/，
    /// 可用环境变量 SSHTUNNEL_DATA_DIR 覆盖（测试用）。本属性无副作用；
    /// 需要确保目录存在时调用 `ensureDataDir()`。
    static var dataDir: URL {
        if let override = ProcessInfo.processInfo.environment["SSHTUNNEL_DATA_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SSH Tunnel", isDirectory: true)
    }

    /// 确保数据目录存在（写入方在写文件前调用）。
    @discardableResult
    static func ensureDataDir() throws -> URL {
        let dir = dataDir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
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
        let fm = FileManager.default
        // 文件不存在 = 首次运行，正常返回空
        guard fm.fileExists(atPath: file.path) else { return [] }
        // 文件存在但读不出或解不开：改名 .bak 保留现场，避免后续 save() 覆盖丢数据
        guard let data = try? Data(contentsOf: file),
              let configs = try? JSONDecoder().decode([TunnelConfig].self, from: data) else {
            let bak = file.deletingPathExtension().appendingPathExtension("json.bak")
            try? fm.removeItem(at: bak)
            try? fm.moveItem(at: file, to: bak)
            return []
        }
        return configs
    }

    func save(_ tunnels: [TunnelConfig]) throws {
        try AppPaths.ensureDataDir()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(tunnels)
        try data.write(to: AppPaths.tunnelsFile, options: .atomic)
    }
}
