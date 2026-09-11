import Darwin
import Foundation

/// Managed process handle: a unified abstraction over direct child processes and adopted processes
protocol TunnelProcessHandle: AnyObject {
    var pid: pid_t { get }
    /// Exit callback (dispatched on the main queue); adopted processes cannot retrieve the exit code and report -1.
    /// If the process has already exited when this is set, the callback still fires once.
    var onExit: ((Int32) -> Void)? { get set }
    /// stderr tail (up to 4KB); empty string for adopted processes
    var stderrTail: String { get }
    func terminate()  // SIGTERM
    func kill9()      // SIGKILL
}

protocol ProcessLaunching {
    func launch(argv: [String], env: [String: String]) throws -> TunnelProcessHandle
    func adopt(pid: pid_t) -> TunnelProcessHandle
}

/// Real implementation: launches via Foundation Process / monitors adopted processes via DispatchSource
struct DefaultProcessLauncher: ProcessLaunching {
    func launch(argv: [String], env: [String: String]) throws -> TunnelProcessHandle {
        try LaunchedProcessHandle(argv: argv, env: env)
    }

    func adopt(pid: pid_t) -> TunnelProcessHandle {
        AdoptedProcessHandle(pid: pid)
    }
}

/// Direct child process: 4KB stderr ring buffer; terminationHandler calls back on the main queue
final class LaunchedProcessHandle: TunnelProcessHandle {
    private static let stderrCap = 4096

    private let process = Process()
    private let stderrPipe = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var exitStatus: Int32?          // non-nil = already exited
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
            // Set after exit: deliver the callback once
            if let code = alreadyExited, let callback = newValue {
                DispatchQueue.main.async { callback(code) }
            }
        }
    }

    init(argv: [String], env: [String: String]) throws {
        precondition(!argv.isEmpty, "argv must not be empty")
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
            self.appendToBufferLocked(data)
            self.lock.unlock()
        }

        process.terminationHandler = { [weak self] p in
            guard let self else { return }
            let status = p.terminationStatus
            // Remove the async read callback first, then synchronously drain the remaining pipe data,
            // so stderrTail already contains the final output (e.g. "Permission denied") when onExit fires
            let readHandle = self.stderrPipe.fileHandleForReading
            readHandle.readabilityHandler = nil
            let remaining = (try? readHandle.readToEnd()) ?? nil
            self.lock.lock()
            if let remaining, !remaining.isEmpty {
                self.appendToBufferLocked(remaining)
            }
            self.exitStatus = status
            let callback = self.onExitStorage
            self.lock.unlock()
            if let callback {
                DispatchQueue.main.async { callback(status) }
            }
        }

        try process.run()
    }

    /// Appends data and trims to the last 4KB. The lock must be held before calling.
    private func appendToBufferLocked(_ data: Data) {
        buffer.append(data)
        if buffer.count > Self.stderrCap {
            buffer.removeFirst(buffer.count - Self.stderrCap)
        }
    }

    func terminate() { signalIfRunning(SIGTERM) }
    func kill9() { signalIfRunning(SIGKILL) }

    /// Only sends the signal if the process has not exited yet, to avoid killing an innocent process after pid reuse
    private func signalIfRunning(_ sig: Int32) {
        lock.lock()
        let stillRunning = exitStatus == nil
        lock.unlock()
        if stillRunning {
            _ = Darwin.kill(pid, sig)
        }
    }
}

/// Adopted process: DispatchSource monitors exit (exit code unavailable, reports -1), no stderr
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

        // DispatchSource never fires for an already-dead pid: recheck liveness after resume.
        // If the process no longer exists (ESRCH), mark it exited immediately,
        // and let the onExit setter's "still deliver when set after exit" logic post the callback.
        if Darwin.kill(pid, 0) == -1 && errno == ESRCH {
            lock.lock()
            exited = true
            lock.unlock()
            src.cancel()
        }
    }

    deinit {
        source?.cancel()
    }

    func terminate() { signalIfRunning(SIGTERM) }
    func kill9() { signalIfRunning(SIGKILL) }

    /// Only sends the signal if the process has not exited yet, to avoid killing an innocent process after pid reuse
    private func signalIfRunning(_ sig: Int32) {
        lock.lock()
        let stillRunning = !exited
        lock.unlock()
        if stillRunning {
            _ = Darwin.kill(pid, sig)
        }
    }
}
