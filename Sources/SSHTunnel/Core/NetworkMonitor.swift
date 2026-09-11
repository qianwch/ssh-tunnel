import Foundation
import Network

/// Thin NWPathMonitor wrapper: calls back on network reachability changes (main queue, only fires when the status changes).
final class NetworkMonitor {
    /// Parameter: whether the network is reachable (path.status == .satisfied)
    var onChange: ((Bool) -> Void)?

    private var monitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "io.github.qianwch.sshtunnel.network-monitor")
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
