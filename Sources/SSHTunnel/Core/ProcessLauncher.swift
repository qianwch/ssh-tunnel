import Darwin
import Foundation

/// 受管进程句柄：直接子进程与收养进程的统一抽象
protocol TunnelProcessHandle: AnyObject {
    var pid: pid_t { get }
    /// 退出回调（主队列派发）；收养进程无法取回退出码，报 -1。
    /// 若设置时进程已退出，回调仍会触发一次。
    var onExit: ((Int32) -> Void)? { get set }
    /// stderr 尾部（最多 4KB）；收养进程为空串
    var stderrTail: String { get }
    func terminate()  // SIGTERM
    func kill9()      // SIGKILL
}

protocol ProcessLaunching {
    func launch(argv: [String], env: [String: String]) throws -> TunnelProcessHandle
    func adopt(pid: pid_t) -> TunnelProcessHandle
}

/// 真实实现：Foundation Process 拉起 / DispatchSource 监控收养进程
struct DefaultProcessLauncher: ProcessLaunching {
    func launch(argv: [String], env: [String: String]) throws -> TunnelProcessHandle {
        try LaunchedProcessHandle(argv: argv, env: env)
    }

    func adopt(pid: pid_t) -> TunnelProcessHandle {
        AdoptedProcessHandle(pid: pid)
    }
}

/// 直接子进程：stderr 环形缓冲 4KB；terminationHandler 主队列回调
final class LaunchedProcessHandle: TunnelProcessHandle {
    private static let stderrCap = 4096

    private let process = Process()
    private let stderrPipe = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var exitStatus: Int32?          // 非 nil = 已退出
    private var onExitStorage: ((Int32) -> Void)?

    var pid: pid_t { process.processIdentifier }

    var stderrTail: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: buffer, as: UTF8.self)
    }

    var onExit: ((Int32) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return onExitStorage
        }
        set {
            lock.lock()
            onExitStorage = newValue
            let alreadyExited = exitStatus
            lock.unlock()
            // 设置晚于退出：补一次回调
            if let code = alreadyExited, let callback = newValue {
                DispatchQueue.main.async { callback(code) }
            }
        }
    }

    init(argv: [String], env: [String: String]) throws {
        precondition(!argv.isEmpty, "argv 不能为空")
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        process.environment = env
        process.standardError = stderrPipe
        process.standardOutput = FileHandle.nullDevice

        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { // EOF
                handle.readabilityHandler = nil
                return
            }
            guard let self else { return }
            self.lock.lock()
            self.buffer.append(data)
            if self.buffer.count > Self.stderrCap {
                self.buffer.removeFirst(self.buffer.count - Self.stderrCap)
            }
            self.lock.unlock()
        }

        process.terminationHandler = { [weak self] p in
            guard let self else { return }
            let status = p.terminationStatus
            self.lock.lock()
            self.exitStatus = status
            let callback = self.onExitStorage
            self.lock.unlock()
            if let callback {
                DispatchQueue.main.async { callback(status) }
            }
        }

        try process.run()
    }

    func terminate() { _ = Darwin.kill(pid, SIGTERM) }
    func kill9() { _ = Darwin.kill(pid, SIGKILL) }
}

/// 收养进程：DispatchSource 监控退出（退出码不可得，报 -1），无 stderr
final class AdoptedProcessHandle: TunnelProcessHandle {
    let pid: pid_t
    let stderrTail = ""

    private let lock = NSLock()
    private var exited = false
    private var onExitStorage: ((Int32) -> Void)?
    private var source: DispatchSourceProcess?

    var onExit: ((Int32) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return onExitStorage
        }
        set {
            lock.lock()
            onExitStorage = newValue
            let alreadyExited = exited
            lock.unlock()
            if alreadyExited, let callback = newValue {
                DispatchQueue.main.async { callback(-1) }
            }
        }
    }

    init(pid: pid_t) {
        self.pid = pid
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let firstTime = !self.exited
            self.exited = true
            let callback = self.onExitStorage
            self.lock.unlock()
            self.source?.cancel()
            if firstTime, let callback { callback(-1) }
        }
        src.resume()
        self.source = src
    }

    deinit {
        source?.cancel()
    }

    func terminate() { _ = Darwin.kill(pid, SIGTERM) }
    func kill9() { _ = Darwin.kill(pid, SIGKILL) }
}
