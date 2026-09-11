import Foundation

/// A single managed process record in running.json
struct RunningRecord: Codable, Equatable {
    let tunnelID: UUID
    let pid: Int32
    let startTime: Date
    let argv: [String]
}

/// Managed ssh process registry: atomic read/write of running.json; reconcile at startup decides adoption or cleanup.
final class ProcessRegistry {
    /// Start time verification tolerance: if the real process start time differs from the record by more than this, treat it as PID reuse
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

    /// Verifies each entry: PID alive and both startTime (within 2s) and argv match -> adoptable;
    /// otherwise treat it as stale and remove it from the file.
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

    // MARK: - File I/O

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
