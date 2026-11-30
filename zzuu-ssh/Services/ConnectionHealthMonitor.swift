//  zzuu-ssh — 连接健康提示（O7）
//
//  会话空闲时每 30 秒发一次轻量 exec（`true`）测往返：
//  回复慢（>2 秒）或失败时在终端顶栏安静提示一次（只翻一个状态位，
//  不弹 alert、不刷屏）；恢复后提示消失。
//  “空闲”按最后活动时间算：终端页在用户按键与收到输出时调 noteActivity()，
//  30 秒内有活动就不探。注意：每次探测都是一次新 exec（SSHConnectionManager
//  的 exec 每次新开一条独立连接），探测本身会建连——这是现有 API 的成本，
//  频率已压到空闲 30 秒一次；不要为了“轻量”改成在交互 shell 里发命令，
//  那会污染用户终端的输入/输出。
//  线程：探测在后台 Task 里跑，状态回主线程翻；终端页 onDisappear 时调 stop()。
//  注意：本机无 Swift 工具链，未编译过；exec 签名以
//  SSHConnectionManager.swift 为准已核对，v3 CI 编译时再核一次。

import Foundation

/// 连接健康状态：只在变化时翻，UI 据此显示/隐藏顶栏提示，不刷屏。
enum ConnectionHealth: Equatable {
    /// 正常（或还没探过）。
    case healthy
    /// 回复慢：上次探测往返 > 2 秒。
    case slow(TimeInterval)
    /// 探测失败（建连失败 / 超时 / 其它错误）。
    case failed(String)
}

/// 空闲探测器：一个终端会话一个（TerminalPageView 持有），start/stop 配对。
@MainActor
@Observable
final class ConnectionHealthMonitor {
    /// 当前健康状态（终端页据此显示顶栏提示）。
    private(set) var health: ConnectionHealth = .healthy
    /// 上次探测的往返（秒），失败时为 nil；调试 / 汇报用，UI 不显示。
    private(set) var lastRoundTrip: TimeInterval?

    /// 慢回复的阈值：>2 秒算慢。
    static let slowThreshold: TimeInterval = 2
    /// 空闲多久才探：30 秒。
    static let idleInterval: TimeInterval = 30

    private var server: Server?
    private var probeTask: Task<Void, Never>?
    private var lastActivity = Date()
    private var isLocal = false

    /// 用户按键 / 收到输出时调（终端页的 coordinator 里调），刷新空闲计时。
    func noteActivity() {
        lastActivity = Date()
    }

    /// 开始探测（远程会话用；本地 iSH 不走 SSH，不要调 start）。
    func start(server: Server) {
        stop()
        self.server = server
        isLocal = false
        lastActivity = Date()
        probeTask = Task { [weak self] in
            await self?.probeLoop()
        }
    }

    func stop() {
        probeTask?.cancel()
        probeTask = nil
        server = nil
        // 停掉时不翻 health：终端页消失了，状态没人看；下次 start 重置。
    }

    // MARK: 内部

    /// 探测循环：每 5 秒看一次，空闲满 30 秒才探一次；探完重置空闲计时，
    /// 这样两次探测至少隔 30 秒（不叠加）。
    private func probeLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 5 * 1_000_000_000)
            guard !Task.isCancelled, let server else { continue }
            guard Date().timeIntervalSince(lastActivity) >= Self.idleInterval else { continue }
            await probe(server: server)
            // 探完无论成败都把计时清掉，避免失败时 5 秒后立刻再探刷屏。
            lastActivity = Date()
        }
    }

    private func probe(server: Server) async {
        let start = Date()
        do {
            _ = try await SSHConnectionManager.shared.exec(server: server, command: "true")
            let roundTrip = Date().timeIntervalSince(start)
            lastRoundTrip = roundTrip
            // 只在状态变化时翻：healthy→healthy 不动，UI 不重绘。
            if roundTrip > Self.slowThreshold {
                if health != .slow(roundTrip) { health = .slow(roundTrip) }
            } else if health != .healthy {
                health = .healthy
            }
        } catch {
            lastRoundTrip = nil
            let message = error.localizedDescription
            if case .failed(let old) = health, old == message {
                // 同一条失败原因不重复翻状态，不刷屏。
            } else {
                health = .failed(message)
            }
        }
    }
}
