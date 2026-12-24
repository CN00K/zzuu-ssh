//  zzuu-ssh — 本地 iSH 终端管理（实现 TerminalDataSource）

import Foundation

/// 本地 iSH 终端：`ISHRuntime` boot 后开一个 `ISHSession`（/bin/bash）。
///
/// 只做转发，不做解析：
/// - `ISHSession.onOutput` 本来就在主队列按批投递，这里原样把每批字节
///   yield 进 `output` 流，不拆、不解析、不合并（按帧合并是视图层的事）。
/// - `send` / `resize` / `close` 直接转给 `ISHSession` 的同名方法。
///
/// 受限说明（现有模块决定的，做不到的如实写）：
/// - iSH 的 onOutput 回调本来就在主队列，所以这一路的字节到达主线程是
///   ISH 模块的设计，不是本文件能改的；本文件能保证的是不在回调里做
///   任何重型处理（只 yield），不让主线程多花一分钱。
/// - `close()` 只关 PTY 会话，不停 iSH 内核；内核要停时由终端页点“停止”，
///   再调 `stopRuntime()`。
public final class LocalTerminalManager: TerminalDataSource {

    public let title = "本地 · iSH"

    public let output: AsyncStream<Data>

    /// (第 3 轮 H01) 与远程会话同款：终局结果保存 + 注册时主线程重放，
    /// 本地 shell 在页面挂 handler 之前退出也不能丢通知。
    /// 全部读写都在 lock 后面，交付在锁外。
    public var onExit: ((Int?, String?) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onExit
        }
        set {
            let replay: (handler: (Int?, String?) -> Void, code: Int?, reason: String?)?
            lock.lock()
            _onExit = newValue
            if let newValue, let terminalExit {
                replay = (newValue, terminalExit.code, terminalExit.reason)
            } else {
                replay = nil
            }
            lock.unlock()
            if let replay {
                Task { @MainActor in
                    replay.handler(replay.code, replay.reason)
                }
            }
        }
    }
    private var _onExit: ((Int?, String?) -> Void)?
    /// 终局结果（退出码 + 原因）：只落一次，供晚注册的 handler 重放。
    private var terminalExit: (code: Int?, reason: String?)?

    private let continuation: AsyncStream<Data>.Continuation
    private var session: ISHSession?

    private let lock = NSLock()
    private var closed = false
    // 第 6 轮审计 I-15：二次调用守卫。同一 manager 调两次 startSession
    // 会建两个 bash，第二个覆盖 session，第一个失去持有者、deinit 关掉
    // 它时 onExit 调 finishStream() 把第二个会话的输出流也提前结束了。
    private var startCalled = false
    private var streamFinished = false

    public init() {
        var continuation: AsyncStream<Data>.Continuation!
        self.output = AsyncStream<Data> { continuation = $0 }
        self.continuation = continuation
    }

    deinit {
        close()
    }

    /// 启动本地终端：先 boot 内核（已 boot 时幂等返回），再开一个 bash 会话。
    /// `onOutput` / `onExit` 在 `start` 之前就挂好，不漏第一批输出。
    /// (第 6 轮 I-03) `ISHSession.start` 现在是 async，executeCommand 本身
    /// 在后台队列等 spawn，不再钉住主线程；observer 注册与 pid 赋值仍由
    /// start 内部在主队列做，所以这里直接 await，不用 MainActor.run 包着调。
    public func startSession() async throws {
        lock.lock()
        // 第 6 轮审计 I-15：二次调用直接拒绝（覆盖 session 会误杀第一个
        // 会话的输出流；见上 startCalled 注释）。
        guard !startCalled, !closed else {
            lock.unlock()
            throw ISHSessionError.alreadyStarted
        }
        startCalled = true
        lock.unlock()

        try await bootWithTimeout(seconds: 180)
        // Boot 没响应取消（第 4 轮 C-10），这里再检查一次：已取消就直接
        // 抛 CancellationError，不建会话、不进 running。
        try Task.checkCancellation()

        let ishSession = ISHSession()
        ishSession.onOutput = { [weak self] data in
            // 主队列按批投递：原样转发，不解析、不拆分。
            self?.continuation.yield(data)
        }
        ishSession.onExit = { [weak self] code in
            // (第 3 轮 H01) 走 finishLocal 落终局：handler 还没注册时
            // 结果先保存，注册当下重放，不再直接调可能为 nil 的 onExit。
            self?.finishLocal(code: code,
                              reason: code == 0 ? nil : "本地 shell 已退出（退出码 \(code)）")
        }
        // 中文键盘（必须）：本地 shell 跑在 C.UTF-8 语言环境下（musl 内置，
        // 不用装 locale），否则 bash 的 readline 会把中文当单字节处理。
        try await ishSession.start(command: ["/usr/bin/env", "LANG=C.UTF-8", "/bin/bash"], cols: 80, rows: 24)

        lock.lock()
        // 第 4 轮审计 C-09：赋值前先在锁内查 closed。close() 可能在
        // start() 返回后、赋值前抢跑（例如 deinit 在后台线程调 close，
        // 或第 6 轮 I-17 的取消按钮关掉 manager）：
        // 已关就立即关掉刚建好的会话，不赋值、不泄漏 PTY 位；
        // 抛 CancellationError 让调用方别建死 tab（启动被中止，不是启动失败）。
        if closed {
            lock.unlock()
            ishSession.close()
            throw CancellationError()
        }
        session = ishSession
        lock.unlock()
    }

    /// 停 iSH 内核（guest 进程全停，PID 1 不动；之后还能再 boot）。
    /// 不在 `close()` 里调：关一个终端页不等于停整个本地环境，
    /// 停内核是用户在终端页点“停止”时的显式操作。
    public func stopRuntime() async throws {
        try await ISHRuntime.shared.stop()
    }

    // MARK: TerminalDataSource

    public func send(_ data: Data) {
        withSession { $0.sendInput(data) }
    }

    public func resize(cols: Int, rows: Int) {
        withSession { $0.resize(cols: cols, rows: rows) }
    }

    public func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        let ishSession = session
        session = nil
        lock.unlock()

        // 只关 PTY 会话，不停内核（见 stopRuntime）。
        ishSession?.close()
        finishStream()
        // (第 3 轮 H01) 主动 close 也落终局（原因 nil）：会话从未启动
        // 或 shell 已不在路上时，晚注册的 handler 也能收到结束通知。
        // ishSession.close() 若同步触发 onExit，终局已由那条路落下，
        // 这里会被只跑一次的守卫挡住，保留真实退出码。
        finishLocal(code: nil, reason: nil)
    }

    /// 落终局（只跑一次）：保存结果、关输出流、主线程交付 onExit。
    private func finishLocal(code: Int?, reason: String?) {
        lock.lock()
        guard terminalExit == nil else {
            lock.unlock()
            return
        }
        terminalExit = (code: code, reason: reason)
        let handler = _onExit
        lock.unlock()
        finishStream()
        if let handler {
            Task { @MainActor in
                handler(code, reason)
            }
        }
    }

    // MARK: 内部

    /// (第 6 轮审计 I-17) boot 的总超时：rootfs 安装 + bootWithRootPath
    /// 的 30 秒等待之外没有上层超时，磁盘极慢 / zip 损坏时 startSession
    /// 会挂起几分钟甚至更久。180 秒总超时，超时后抛 ish_boot_timeout，
    /// phase 置回 failed；boot 本身不响应取消，仍在后台继续跑（第 4 轮
    /// C-10 已知），下次重试幂等复用。需 CI 编译验证（带锁守卫的单次 resume）。
    private func bootWithTimeout(seconds: UInt64) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var resumed = false
            var timeoutTask: Task<Void, Never>?
            func resumeOnce(_ result: Result<Void, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                // (第 19 轮 N01) 赢的那一路顺手取消超时 Task：boot 几秒就成功时，
                // 睡眠 Task 不再挂满 180 秒。只取消超时 Task，boot Task 不碰
                //（超时赢了之后 boot 仍在后台继续跑、重试幂等复用）。
                timeoutTask?.cancel()
                continuation.resume(with: result)
            }
            Task {
                do {
                    try await ISHRuntime.shared.boot()
                    resumeOnce(.success(()))
                } catch {
                    resumeOnce(.failure(error))
                }
            }
            timeoutTask = Task {
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                resumeOnce(.failure(ISHError(code: "ish_boot_timeout", message: "本地环境启动超时（\(seconds) 秒），请重试")))
            }
        }
    }

    private func withSession(_ body: (ISHSession) -> Void) {
        lock.lock()
        let ishSession = session
        lock.unlock()
        guard let ishSession else { return }
        body(ishSession)
    }

    private func finishStream() {
        lock.lock()
        defer { lock.unlock() }
        guard !streamFinished else { return }
        streamFinished = true
        continuation.finish()
    }
}
