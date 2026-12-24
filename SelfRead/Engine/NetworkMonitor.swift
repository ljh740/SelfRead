import Foundation
import Network
import Observation

/// 网络连通性监听：断网时给出明确提示，恢复后通知等待方自动重试
@MainActor
@Observable
final class NetworkMonitor {
    static let shared = NetworkMonitor()

    private(set) var isOnline = true

    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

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
        for waiter in pending.values { waiter.resume() }
    }

    /// 等待网络恢复（已联网则立即返回）
    func waitUntilOnline() async {
        guard !isOnline, !Task.isCancelled else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiters[id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waiters.removeValue(forKey: id)?.resume()
            }
        }
    }

    /// 结合当前网络状态给出用户可读的错误说明
    func describe(_ error: Error, offlineHint: String = "网络不可用，请联网后重试") -> String {
        isOnline ? error.localizedDescription : offlineHint
    }
}
