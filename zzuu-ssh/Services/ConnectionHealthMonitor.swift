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

    /// 探测代次：每次 start/stop 加 1；在途的旧 probe 回来后先核对代次，
    /// 过期了就丢弃结果，不写 health（第 4 轮审计 C-18：stop 只 cancel
    /// 句柄，正在跑的 exec 停不掉，旧探测结果盖掉新探测）。
    private var probeGeneration = 0

    /// 用户按键 / 收到输出时调（终端页的 coordinator 里调），刷新空闲计时。
    /// (第 10 轮 H04) 节流到最多每秒记一次：输出洪峰时每批输出都会调这里，
    /// lastActivity 是 @Observable 的存储属性，逐批赋值会逐批触发观察失效；
    /// 空闲判定是 30 秒粒度，1 秒节流的误差可忽略。持续活动时每秒仍会
    /// 刷新一次，不会误判空闲。
    func noteActivity() {
        let now = Date()
        guard now.timeIntervalSince(lastActivity) >= 1 else { return }
        lastActivity = now
    }

    /// 开始探测（远程会话用；本地 iSH 不走 SSH，不要调 start）。
    func start(server: Server) {
        stop()
        // (第 10 轮 M10) start 必须重置状态：stop() 故意不翻 health，
        // 上一会话的 slow/failed 会被新会话继承，顶栏一进页就误报。
        health = .healthy
        lastRoundTrip = nil
        self.server = server
        isLocal = false
        lastActivity = Date()
        probeGeneration += 1
        let generation = probeGeneration
        probeTask = Task { [weak self] in
            await self?.probeLoop(generation: generation)
        }
    }

    func stop() {
        probeTask?.cancel()
        probeTask = nil
        server = nil
        // 代次加 1：在途的旧 probe 回来后代次对不上，丢弃结果（C-18）。
        probeGeneration += 1
        // 停掉时不翻 health：终端页消失了，状态没人看；下次 start 重置。
    }

    // MARK: 内部

    /// 探测循环：每 5 秒看一次，空闲满 30 秒才探一次；探完重置空闲计时，
    /// 这样两次探测至少隔 30 秒（不叠加）。
    private func probeLoop(generation: Int) async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 5 * 1_000_000_000)
            guard !Task.isCancelled, let server else { continue }
            guard Date().timeIntervalSince(lastActivity) >= Self.idleInterval else { continue }
            await probe(server: server, generation: generation)
            // 探完无论成败都把计时清掉，避免失败时 5 秒后立刻再探刷屏。
            lastActivity = Date()
        }
    }

    private func probe(server: Server, generation: Int) async {
        let start = Date()
        do {
            // (第 13 轮 N04) 传 30 秒短超时（与前台轮询同款）：以前走 exec
            // 默认 600 秒，死服务器上一次探测最长挂 600 秒，“轻量探测”名不副实。
            _ = try await SSHConnectionManager.shared.exec(server: server, command: "true", timeoutSeconds: 30)
            // 旧代的 probe 回来了：丢弃，不写 health（C-18）。
            guard generation == probeGeneration else { return }
            let roundTrip = Date().timeIntervalSince(start)
            lastRoundTrip = roundTrip
            // 只在状态变化时翻：healthy→healthy 不动，UI 不重绘。
            if roundTrip > Self.slowThreshold {
                if health != .slow(roundTrip) { health = .slow(roundTrip) }
            } else if health != .healthy {
                health = .healthy
            }
        } catch {
            guard generation == probeGeneration else { return }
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
