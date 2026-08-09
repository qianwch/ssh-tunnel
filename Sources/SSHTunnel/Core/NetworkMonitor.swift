import Foundation
import Network

/// NWPathMonitor 薄封装：网络可达性变化时回调（主队列，仅在状态变化时触发）。
final class NetworkMonitor {
    /// 参数：网络是否可达（path.status == .satisfied）
    var onChange: ((Bool) -> Void)?

    private var monitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "com.sshtunnel.network-monitor")
    private var lastSatisfied: Bool?

    func start() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            DispatchQueue.main.async {
                guard let self, self.lastSatisfied != satisfied else { return }
                self.lastSatisfied = satisfied
                self.onChange?(satisfied)
            }
        }
        m.start(queue: queue)
        monitor = m
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        lastSatisfied = nil
    }
}
