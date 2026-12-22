import Network
import Observation

/// 网络连通性监听：断网时给出明确提示，恢复后通知等待方自动重试
@MainActor
@Observable
final class NetworkMonitor {
    static let shared = NetworkMonitor()

    private(set) var isOnline = true

    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []

    private init() {
        monitor.pathUpdateHandler = { path in
            let online = path.status == .satisfied
            Task { @MainActor in NetworkMonitor.shared.update(online) }
        }
        monitor.start(queue: DispatchQueue(label: "twkan.network-monitor"))
    }

    private func update(_ online: Bool) {
        isOnline = online
        guard online else { return }
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    /// 等待网络恢复（已联网则立即返回）
    func waitUntilOnline() async {
        if isOnline { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// 结合当前网络状态给出用户可读的错误说明
    func describe(_ error: Error, offlineHint: String = "网络不可用，请联网后重试") -> String {
        isOnline ? error.localizedDescription : offlineHint
    }
}
