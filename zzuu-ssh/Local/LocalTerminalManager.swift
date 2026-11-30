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

    public var onExit: ((Int?) -> Void)?

    private let continuation: AsyncStream<Data>.Continuation
    private var session: ISHSession?

    private let lock = NSLock()
    private var closed = false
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
    /// `ISHSession.start` 建议在主队列调，这里用 `MainActor.run` 包起来；
    /// `onOutput` / `onExit` 在 `start` 之前就挂好，不漏第一批输出。
    public func startSession() async throws {
        try await ISHRuntime.shared.boot()

        let ishSession = ISHSession()
        ishSession.onOutput = { [weak self] data in
            // 主队列按批投递：原样转发，不解析、不拆分。
            self?.continuation.yield(data)
        }
        ishSession.onExit = { [weak self] code in
            self?.onExit?(code)
            self?.finishStream()
        }
        try await MainActor.run {
            // 中文键盘（必须）：本地 shell 跑在 C.UTF-8 语言环境下（musl 内置，
            // 不用装 locale），否则 bash 的 readline 会把中文当单字节处理。
            try ishSession.start(command: ["/usr/bin/env", "LANG=C.UTF-8", "/bin/bash"], cols: 80, rows: 24)
        }

        lock.lock()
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
    }

    // MARK: 内部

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
