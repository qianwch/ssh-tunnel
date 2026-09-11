import Foundation

/// Project-level path conventions
enum AppPaths {
    /// Data directory: defaults to ~/Library/Application Support/SSH Tunnel/,
    /// overridable via the SSHTUNNEL_DATA_DIR environment variable (for tests). This property has no side effects;
    /// call `ensureDataDir()` when the directory must exist.
    static var dataDir: URL {
        if let override = ProcessInfo.processInfo.environment["SSHTUNNEL_DATA_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SSH Tunnel", isDirectory: true)
    }

    /// Ensures the data directory exists (writers call this before writing files).
    @discardableResult
    static func ensureDataDir() throws -> URL {
        let dir = dataDir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var tunnelsFile: URL {
        dataDir.appendingPathComponent("tunnels.json")
    }

    /// Keychain conventions
    static let keychainService = "io.github.qianwch.sshtunnel"
}

struct ConfigStore {
    func load() -> [TunnelConfig] {
        let file = AppPaths.tunnelsFile
        let fm = FileManager.default
        // Missing file = first run; return empty normally
        guard fm.fileExists(atPath: file.path) else { return [] }
        // File exists but is unreadable or undecodable: rename to .bak to preserve it, so a later save() does not overwrite and lose data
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
