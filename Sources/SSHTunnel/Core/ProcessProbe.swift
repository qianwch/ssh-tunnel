import Darwin
import Foundation

/// Process probe: queries the start time and argv of a given PID (used for double verification before adoption, guarding against PID reuse).
protocol ProcessProbing {
    /// Returns nil if the process does not exist (or is unreadable)
    func info(pid: pid_t) -> (startTime: Date, argv: [String])?
}

/// Real implementation based on sysctl. Only works for processes with the same uid -- we only probe our own ssh child processes, which is sufficient.
struct SysctlProcessProbe: ProcessProbing {
    func info(pid: pid_t) -> (startTime: Date, argv: [String])? {
        guard pid > 0,
              let start = startTime(pid: pid),
              let argv = argv(pid: pid) else { return nil }
        return (start, argv)
    }

    private func startTime(pid: pid_t) -> Date? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var proc = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &proc, &size, nil, 0) == 0,
              size >= MemoryLayout<kinfo_proc>.stride,
              proc.kp_proc.p_pid == pid else { return nil }
        let tv = proc.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(tv.tv_sec) + TimeInterval(tv.tv_usec) / 1_000_000)
    }

    private func argv(pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0,
              size >= MemoryLayout<Int32>.size else { return nil }

        // Buffer layout: int32 argc | exec_path\0 | some padding \0 | argv[0]\0 argv[1]\0 ...
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0 else { return nil }
        var idx = MemoryLayout<Int32>.size
        // Skip exec_path
        while idx < size, buffer[idx] != 0 { idx += 1 }
        // Skip any number of padding NULs
        while idx < size, buffer[idx] == 0 { idx += 1 }

        var args: [String] = []
        var current: [UInt8] = []
        while idx < size, args.count < Int(argc) {
            if buffer[idx] == 0 {
                args.append(String(decoding: current, as: UTF8.self))
                current = []
            } else {
                current.append(buffer[idx])
            }
            idx += 1
        }
        guard args.count == Int(argc) else { return nil }
        return args
    }
}
