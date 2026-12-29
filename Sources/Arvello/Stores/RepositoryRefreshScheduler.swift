import Foundation

/// 周期循环不持有自身。定时与手动刷新共用互斥入口，允许停止后重启。
@MainActor
final class PollingTask {
    private var timer: Task<Void, Never>?
    private var running = false

    deinit { timer?.cancel() }

    func start(interval: Duration, immediately: Bool = false,
               action: @escaping @MainActor () async -> Void) {
        guard timer == nil else { return }
        timer = Task {
            if immediately && !Task.isCancelled { await action() }
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                if !Task.isCancelled { await action() }
            }
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    func runIfIdle(_ operation: @MainActor () async -> Void) async {
        guard !running, !Task.isCancelled else { return }
        running = true
        defer { running = false }
        await operation()
    }
}

@MainActor
enum RepositoryRefreshScheduler {
    /// 复用三路并发上限。每完成一个仓库才启动下一个，取消后不再派发。
    static func refreshRepositories<Item: Sendable>(
        _ repositories: [Item],
        operation: @escaping @MainActor @Sendable (Item) async -> Void
    ) async {
        await withTaskGroup(of: Void.self) { group in
            var iterator = repositories.makeIterator()
            func enqueue() {
                guard !Task.isCancelled, let repository = iterator.next() else { return }
                group.addTask { await operation(repository) }
            }
            for _ in 0..<3 { enqueue() }
            while await group.next() != nil {
                if Task.isCancelled { group.cancelAll(); return }
                enqueue()
            }
        }
    }
}
