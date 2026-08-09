import Darwin
import Foundation

/// 进程探测：查询指定 PID 的启动时间与 argv（用于收养前双重核验，防 PID 复用）。
protocol ProcessProbing {
    /// 返回 nil 表示进程不存在（或不可读）
    func info(pid: pid_t) -> (startTime: Date, argv: [String])?
}

/// 基于 sysctl 的真实实现。仅对同 uid 进程有效——我们只探测自己的 ssh 子进程，足够。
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

        // 缓冲区布局：int32 argc | exec_path\0 | 若干填充\0 | argv[0]\0 argv[1]\0 ...
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0 else { return nil }
        var idx = MemoryLayout<Int32>.size
        // 跳过 exec_path
        while idx < size, buffer[idx] != 0 { idx += 1 }
        // 跳过可能的多个填充 NUL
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
