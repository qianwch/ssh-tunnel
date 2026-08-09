import Foundation

/// running.json 中的一条受管进程记录
struct RunningRecord: Codable, Equatable {
    let tunnelID: UUID
    let pid: Int32
    let startTime: Date
    let argv: [String]
}

/// 受管 ssh 进程登记表：running.json 原子读写；启动时 reconcile 决定收养或清理。
final class ProcessRegistry {
    /// 启动时间核验容差：进程真实启动时刻与记录相差超过此值视为 PID 复用
    private static let startTimeTolerance: TimeInterval = 2

    private let probe: ProcessProbing
    private let file: URL

    init(probe: ProcessProbing, dataDir: URL) {
        self.probe = probe
        self.file = dataDir.appendingPathComponent("running.json")
    }

    func register(_ r: RunningRecord) throws {
        var records = read()
        records.removeAll { $0.tunnelID == r.tunnelID }
        records.append(r)
        try write(records)
    }

    func unregister(tunnelID: UUID) throws {
        var records = read()
        records.removeAll { $0.tunnelID == tunnelID }
        try write(records)
    }

    /// 逐条核验：PID 存活且 startTime（±2s）与 argv 均一致 → 可收养；
    /// 否则视为失效并从文件中清除。
    func reconcile() -> [UUID: RunningRecord] {
        let records = read()
        var adoptable: [UUID: RunningRecord] = [:]
        var kept: [RunningRecord] = []
        for record in records {
            guard let info = probe.info(pid: record.pid),
                  info.argv == record.argv,
                  abs(info.startTime.timeIntervalSince(record.startTime)) <= Self.startTimeTolerance
            else { continue }
            adoptable[record.tunnelID] = record
            kept.append(record)
        }
        if kept != records {
            try? write(kept)
        }
        return adoptable
    }

    func allPIDs() -> [pid_t] {
        read().map { $0.pid }
    }

    // MARK: - 文件读写

    private func read() -> [RunningRecord] {
        guard FileManager.default.fileExists(atPath: file.path),
              let data = try? Data(contentsOf: file),
              let records = try? JSONDecoder().decode([RunningRecord].self, from: data)
        else { return [] }
        return records
    }

    private func write(_ records: [RunningRecord]) throws {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(records).write(to: file, options: .atomic)
    }
}
