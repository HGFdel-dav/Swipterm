#if SIDELOAD && !JAILBREAK
import Combine
import Foundation
import SwiptermKit
import UIKit

/// Lives as long as AppServices, not the settings sheet or a terminal session.
/// All decisions to start/stop are serialized here. Only BSStore touches the mailbox.
@MainActor
final class BSController: ObservableObject {
    @Published private(set) var binding: BSBinding?
    @Published private(set) var changing = true
    @Published private(set) var working = false
    @Published private(set) var status = "正在读取设置…"
    @Published private(set) var lastResult: String?
    @Published private(set) var issue: String?
    @Published private(set) var lastScan: Date?

    private let system: ContainerSystem
    private let containers: ContainerStore
    private let files = BSStore()
    private var started = false
    private var receiver: Task<Void, Never>?
    private var probe: Task<[String: BSValue], any Error>?
    private var wait: Task<Void, Never>?
    private var stopReason: StopReason?
    private enum StopReason { case request, timeout, changed, access }

    init(system: ContainerSystem, containers: ContainerStore) {
        self.system = system
        self.containers = containers
    }

    var enabled: Bool { binding?.enabled == true }

    func startOnce() {
        guard !started else { return }
        started = true
        Task {
            defer { changing = false; schedule() }
            do {
                binding = try await files.load()
                status = binding == nil ? "尚未连接" : (enabled ? "正在恢复接收" : "接收已关闭")
            } catch { pause("无法读取连接设置。请检查设备存储或移除本机连接。") }
        }
    }

    func bind(_ url: URL) {
        guard !changing, !working, !enabled else { return }
        guard let current = containers.activeContainer, matches(current) else {
            issue = "请先启动已设置普通用户的 Ubuntu。"
            return
        }
        changing = true
        Task {
            defer { changing = false }
            do {
                binding = try await files.bind(url, containerID: current.id, user: current.metadata.defaultUser)
                lastScan = nil
                lastResult = nil
                issue = nil
                status = "已连接，接收未开启"
            } catch { issue = "未连接。请选择 Minis 已初始化的本地 BuildShare 文件夹。" }
        }
    }

    func setEnabled(_ value: Bool) {
        guard let saved = binding, value != saved.enabled, !changing else { return }
        if value && (working || !ready(saved)) {
            issue = "原绑定的 Ubuntu 和普通用户尚未就绪。"
            return
        }
        changing = true
        if !value {
            requestStop(.request)
            wait?.cancel()
        }
        Task {
            defer { changing = false; schedule() }
            do {
                binding = try await files.setEnabled(value, for: saved)
                issue = nil
                status = value ? "等待检查任务" : (working ? "正在停止" : "接收已关闭")
            } catch {
                pause(value ? "无法启用。请检查文件夹授权和配对编号。" : "未确认关闭设置已保存；本次已暂停。请再确认后退出。")
            }
        }
    }

    func forget() {
        guard !changing, !working, !enabled else { return }
        changing = true
        Task {
            defer { changing = false }
            do {
                try await files.forget()
                binding = nil
                lastScan = nil
                lastResult = nil
                issue = nil
                status = "尚未连接"
            } catch { issue = "无法移除本机连接，请检查设备存储。" }
        }
    }

    func scanNow() {
        guard enabled, !changing, !working else { return }
        issue = nil
        wait?.cancel()
        schedule()
    }

    func cancelActive() {
        guard working else { return }
        requestStop(.request)
    }

    private func matches(_ container: Container) -> Bool {
        let meta = container.metadata
        return meta.setupCompleted && meta.linux?.distributionID == "ubuntu" &&
            meta.defaultUser != "root" && Container.isValidUsername(meta.defaultUser) &&
            system.buildShareReady && containers.runtime === system.runtime?.linux
    }

    private func ready(_ saved: BSBinding) -> Bool {
        guard let current = containers.activeContainer else { return false }
        return current.id == saved.containerID && current.metadata.defaultUser == saved.user && matches(current)
    }

    private func pause(_ detail: String) {
        issue = detail
        status = "接收已暂停"
    }

    private func schedule() {
        guard receiver == nil, enabled, issue == nil, !changing else { return }
        receiver = Task { await self.listen() }
    }

    private func listen() async {
        defer { receiver = nil }
        while let saved = binding, saved.enabled, !changing, issue == nil {
            if ready(saved) {
                do {
                    let job = try await files.take(saved)
                    lastScan = Date()
                    if let job {
                        try await handle(job, saved)
                    } else if !changing, enabled {
                        status = "等待检查任务"
                    }
                } catch {
                    pause("请核对文件夹授权、配对和任务记录。不会自动重跑；确认后可重新核对。")
                    return
                }
            } else {
                status = "等待原绑定的 Ubuntu 恢复运行"
            }
            guard enabled, !changing, issue == nil else { return }
            // Opportunistic checks only. No wakeup, assertion, or extra background entitlement.
            let seconds: UInt64 = UIApplication.shared.applicationState == .background ? 8 : 5
            let delay = Task<Void, Never> { try? await Task.sleep(nanoseconds: seconds * 1_000_000_000) }
            wait = delay
            await delay.value
            wait = nil
        }
    }

    private func handle(_ job: BSReceipt, _ saved: BSBinding) async throws {
        working = true
        defer { working = false; stopReason = nil }
        let outcome: BSReceipt
        if job.isFinal {
            outcome = job // already reconciled, or cancelled before claim
        } else if changing || !enabled || issue != nil || binding != saved {
            outcome = job.next("cancelled", "cancelled_before_start", 130)
            try await files.finish(saved, result: outcome)
        } else {
            let progress = try await files.begin(saved, accepted: job)
            if progress.isFinal {
                outcome = progress
            } else {
                status = "正在检查 Ubuntu · \(job.id.prefix(8))"
                outcome = await execute(progress, saved)
                try await files.finish(saved, result: outcome)
            }
        }
        let summary: String
        switch outcome.state {
        case "succeeded": summary = "检查成功"
        case "cancelled": summary = "已取消"
        case "interrupted": summary = "已中断，未重跑"
        default: summary = outcome.code == 124 ? "检查超时" : "检查失败"
        }
        lastResult = "\(summary) · \(job.id.prefix(8))"
        if issue == nil { status = enabled ? "等待检查任务" : "接收已关闭" }
    }

    private func requestStop(_ reason: StopReason) {
        guard working, stopReason == nil else { return }
        stopReason = reason
        status = "等待检查结束"
        probe?.cancel()
    }

    private func execute(_ job: BSReceipt, _ saved: BSBinding) async -> BSReceipt {
        do {
            if try await files.cancellationRequested(saved, running: job) {
                return job.next("cancelled", "cancelled_before_start", 130)
            }
        } catch { return job.next("failed", "mailbox_changed", 1) }
        guard !changing, enabled, binding == saved, stopReason == nil else {
            return job.next("cancelled", "cancelled_before_start", 130)
        }
        guard ready(saved), let instance = system.runtime?.linux else { return job.interrupted() }
        let operation = Task { @MainActor in
            try Task.checkCancellation()
            guard self.ready(saved), self.system.runtime?.linux === instance else { throw BSFault.changed }
            return try await BSProbe.run(system: self.system, store: self.containers,
                                         containerID: saved.containerID, user: saved.user)
        }
        probe = operation
        let timeout = Task { @MainActor in
            // Count runnable samples, not wall time. A long iOS suspension must not
            // consume the entire budget or turn a paused guest into a failed job.
            var remaining = 30
            while remaining > 0 {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard !Task.isCancelled, self.stopReason == nil else { return }
                guard self.system.runtime?.linux === instance else {
                    self.requestStop(.changed)
                    return
                }
                if self.system.buildShareReady { remaining -= 1 }
            }
            self.requestStop(.timeout)
        }
        let monitor = Task { @MainActor in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 500_000_000)
                    guard !Task.isCancelled, self.stopReason == nil else { return }
                    guard self.system.runtime?.linux === instance, self.system.state == .running,
                          self.containers.activeContainerID == saved.containerID,
                          self.containers.activeContainer?.metadata.defaultUser == saved.user else {
                        self.requestStop(.changed)
                        return
                    }
                    guard self.system.buildShareReady else { continue }
                    if try await self.files.cancellationRequested(saved, running: job) {
                        if !Task.isCancelled { self.requestStop(.request) }
                        return
                    }
                } catch {
                    if !Task.isCancelled { self.requestStop(.access) }
                    return
                }
            }
        }
        defer {
            monitor.cancel()
            timeout.cancel()
            probe = nil
        }
        do {
            // Never release the execution slot on a timer alone. The probe waits
            // for termination. A real, already completed success beats a late cancel.
            let result = try await operation.value
            return job.next("succeeded", "checked", 0, result)
        } catch is CancellationError {
            switch stopReason {
            case .request: return job.next("cancelled", "cancelled", 130)
            case .timeout: return job.next("failed", "timeout", 124)
            case .access: return job.next("failed", "mailbox_changed", 1)
            case .changed, nil: return job.interrupted()
            }
        } catch BSFault.changed {
            return job.interrupted()
        } catch {
            if system.runtime?.linux !== instance || containers.activeContainerID != saved.containerID ||
                containers.activeContainer?.metadata.defaultUser != saved.user {
                return job.interrupted()
            }
            return job.next("failed", "check_failed", 1)
        }
    }
}
#endif
