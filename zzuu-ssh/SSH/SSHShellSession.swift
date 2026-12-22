//  zzuu-ssh — 远程 SSH shell 会话（实现 TerminalDataSource，Citadel withPTY 壳）
//
//  v1 的 SSHSessionChannelHandler（手写 NIOSSH 子通道 handler）已随迁移删除，
//  本文件不再直接碰 NIO 通道。
//
//  形态变化（Citadel TTY.swift，ae8562f 实读）：withPTY 是闭包式的——
//  perform 闭包返回后它就关通道；TTYOutput 是单次迭代的 AsyncSequence，
//  元素是 ExecCommandOutput.stdout/.stderr。壳把闭包转成长驻会话：
//  - start() 起一个 Task 进 withPTY，perform 里一边泵 TTYOutput →
//    AsyncStream<Data>，一边等关闭信号；start() 挂起等 writer 就绪
//    （或 perform 进入前的失败）才返回，调用方拿到会话时 shell 已可用；
//  - send() → TTYStdinWriter.write，resize() → changeSize，
//    close() → 发关闭信号（perform 返回，withPTY 关通道）+ 关 SSHClient；
//  - onExit 的退出码：流正常结束记 0；流以 CommandFailed 终结时取其 exitCode；
//    用户主动 close() 时 perform 是被关闭信号打断的，退出码记 nil
//    （shell 没退出，是我们关的——与 v1 的 EOF 记 nil 同款语义）。
//
//  中文键盘（LANG=C.UTF-8）：Citadel 的 withPTY(environment:) 是在
//  PTY/Shell 请求之前逐条发 EnvironmentRequest，服务器拒收会整单失败
//  （_executeCommandStream 里是 try await，TTY.swift L447–451 实读），
//  而 v1 是拒收忽略、继续开 shell。壳的做法：先带 LANG 试一次；
//  只有 perform 还没进入就失败时，才不带 env 重试一次——
//  perform 进入后的失败一律不再重试（shell 已开，重试会开出第二个 shell）。
//
//  线程模型：收发都在 withPTY 的后台 Task 里；send / resize / close
//  可以在任意线程调（writer 存在 NSLock 盒子里，写操作起 Task 调 async
//  的 writer 方法，不占主线程）；onExit 回到主线程再调（终端页期望
//  onExit 在主队列，见 TerminalPageView 的注释）。

import Citadel
import Foundation
import NIO
import NIOSSH

/// SSHShellSession 自身的错误（与 Citadel 错误分开，调用方按中文文案显示）。
enum SSHShellSessionError: Error, LocalizedError {
    /// start() 只能调一次，第二次调抛这个错。
    case alreadyStarted
    /// start() 进行中会话被关了（markPerformEntered 时已 closed）。
    /// 第 4 轮审计 C-09：close 先赢时 start 不能再返回成功。
    case closed

    var errorDescription: String? {
        switch self {
        case .alreadyStarted:
            return "会话已启动，不能重复启动。"
        case .closed:
            return "会话已关闭。"
        }
    }
}

/// 一条交互式远程 shell：PTY + shell，输出经 `AsyncStream` 按批交给终端页。
///
/// 线程模型：所有 Citadel 调用都在后台 Task 里；`send` / `resize` / `close`
/// 可以在任意线程调；`output` 的 yield 在后台 Task 里发生
///（`AsyncStream.Continuation` 是线程安全的），视图层收到后再按自己的
/// 节拍合并渲染。
public final class SSHShellSession: TerminalDataSource {

    public let title: String

    public let output: AsyncStream<Data>

    public var onExit: ((Int?, String?) -> Void)?

    private let continuation: AsyncStream<Data>.Continuation
    private let client: Citadel.SSHClient

    private let lock = NSLock()
    private var closed = false
    private var streamFinished = false

    /// withPTY 的 perform 闭包里拿到的写端；start() 返回后一定已就绪。
    private var writer: TTYStdinWriter?
    /// perform 是否已进入：进入后的失败不再做 LANG 重试（见文件头）。
    private var performEntered = false
    /// start() 的等待者：writer 就绪时 resume()，perform 进入前失败时 resume(throwing:)。
    /// 与 startResult 配对，消除 runShell 与 start() 挂起之间的竞态：
    /// 无论哪边先到，结果都先记在 startResult 里，另一边按它恢复。
    private var startContinuation: CheckedContinuation<Void, Error>?
    private var startResult: Result<Void, Error>?
    /// finish() / onExit 是否已跑过（只跑一次的守卫）。
    private var onExitCalled = false

    /// 关闭信号：close() 发出，perform 里等它的 Task 收到后返回。
    /// withCheckedContinuation 不响应 Task 取消，所以 pump 结束时也要
    /// 主动 signalClose() 一次，防止等信号的 Task 永远挂起。
    private var closeContinuation: CheckedContinuation<Void, Never>?
    private var closeSignaled = false

    /// shell 退出码：流正常结束记 0，CommandFailed 记其 exitCode，
    /// 用户主动 close() 时保持 nil。
    private var exitCode: Int?
    /// 断开原因（中文）：流出错 / shell 秒退 / 通道被关时记下，
    /// finish 时随 onExit 给终端页显示。以前这些错误全在 pump 里
    /// 被吞，只剩退出码 nil，终端页只能显示光秃秃的「已断开」。
    private var disconnectReason: String?
    /// 是否收到过任何远端输出：shell 刚启动就结束且零输出是典型
    /// 异常（登录 shell 配置出错、账号被限制、服务器秒踢），要标明。
    private var receivedAnyOutput = false
    /// 传输层是否已断（Citadel onDisconnect）：与 shell 正常退出
    /// 区分——正常退出服务器也会关连接，所以只在没有退出码、
    /// 没有更具体错误时才用它解释原因。
    private var transportDropped = false

    private var shellTask: Task<Void, Never>?
    /// start() 是否已调过（只允许一次，与 ISHSession 的 alreadyStarted 同款守卫）。
    private var started = false

    /// 只由 `SSHConnectionManager` 构造：此时 Citadel 连接已建好，
    /// shell 通道由 `start()` 里的 withPTY 再开。
    init(title: String, client: Citadel.SSHClient) {
        self.title = title
        self.client = client
        var continuation: AsyncStream<Data>.Continuation!
        self.output = AsyncStream<Data> { continuation = $0 }
        self.continuation = continuation
        // 传输层断开单独记一笔（Citadel-verification.md 实读：
        // SSHClient.onDisconnect(perform:)）。用户主动 close() 也会
        // 触发它，靠 closed 标志区分，不误报成网络断开。
        client.onDisconnect { [weak self] in
            guard let self else { return }
            self.locked {
                if !self.closed { self.transportDropped = true }
            }
        }
    }

    deinit {
        close()
    }

    /// 进 withPTY 开 shell，成功后才返回（writer 已就绪，send 可直接用）。
    /// PTY 参数照搬 v1：xterm-256color，初始 80x24，terminalModes 默认空。
    /// 只允许调一次：第二次调直接抛错（第 2 轮审计 #20）——重复 start 会再开
    /// 一个 shell，两个 shellTask 抢 startResult / startContinuation。
    func start(cols: Int = 80, rows: Int = 24) async throws {
        let firstStart = locked {
            guard !started else { return false }
            started = true
            return true
        }
        guard firstStart else { throw SSHShellSessionError.alreadyStarted }
        shellTask = Task { [weak self] in
            await self?.runShell(cols: cols, rows: rows)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if let result = startResult {
                // runShell 先结束了（极快失败或极快进入 perform）：按记下的结果恢复。
                lock.unlock()
                switch result {
                case .success:
                    continuation.resume()
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
                return
            }
            startContinuation = continuation
            lock.unlock()
        }
    }

    // MARK: TerminalDataSource

    public func send(_ data: Data) {
        guard !data.isEmpty else { return }
        enqueueOutbound { writer in
            var buffer = ByteBufferAllocator().buffer(capacity: data.count)
            buffer.writeBytes(data)
            try? await writer.write(buffer)
        }
    }

    public func resize(cols: Int, rows: Int) {
        enqueueOutbound { writer in
            try? await writer.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0)
        }
    }

    /// 出站串行化（第 4 轮审计 C-02）：每次 send/resize 都链到上一次写
    /// 完成之后再写，保证按键顺序。以前每一次按键起一个无序 Task，
    /// 背压下后按的键可能先于先按的键到达远端，终端里出现字符错位。
    /// 链式 Task：每个新写先 await 上一条的 value（已完成的立即返回，
    /// 不阻塞）；写端已关时 send/resize 直接丢弃（guard writer）。
    /// 需 CI 编译验证（Task 里捕获非 Sendable 的 writer/work 闭包）。
    private var outboundTail: Task<Void, Never>?

    /// 出站门的关闭标记（第 8 轮 M-06）：close() 后排队的写直接丢弃。
    /// 单独一个小对象、不用 self 的字段做代次——出站 Task 里不能强持有
    /// self（self 还通过 outboundTail 持有 Task，会成环泄漏）；门对象
    /// 不持有 Task，只记一个“已关”位，Task 只捕获门。
    /// 队头阻塞（一次写挂住堵死后面全部输入）本次不修：给单次写加超时也
    /// 拦不住——TaskGroup / 链式 await 都要等挂住的子任务结束，而 Citadel
    /// 的写是否响应取消未经核实；等 Citadel 行为核实后再定（见报告）。
    private final class OutboundGate: @unchecked Sendable {
        private let lock = NSLock()
        private var _closed = false
        var isClosed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _closed
        }
        func close() {
            lock.lock()
            defer { lock.unlock() }
            _closed = true
        }
    }
    private let outboundGate = OutboundGate()

    private func enqueueOutbound(_ work: @escaping (TTYStdinWriter) async -> Void) {
        let writer = locked { self.writer }
        guard let writer else { return }  // start() 返回后 writer 一定在；未就绪的发送直接丢弃
        let gate = outboundGate
        // (第 15 轮 N01) 读前驱、建 Task、写新尾收进同一把锁：以前读与写之间
        // 隔了一次锁外的 Task 创建，两路 send 并发时可能读到同一前驱、并行写，
        // C-02 的串行链在窗口里失效。Task 初始化本身不同步跑任务体，持锁创建
        // 是安全的；await 只在任务体内，不进锁。
        locked {
            let previous = outboundTail
            outboundTail = Task {
                await previous?.value
                // close() 后排队的写直接丢弃：close 只清 writer 字段时，已创建
                // 的 Task 闭包里还拿着旧 writer，会往已关通道写（错误被 try? 吞
                // 掉、看似无害，但属于关闭后仍有 I/O 的泄漏窗口）。
                guard !gate.isClosed else { return }
                await work(writer)
            }
        }
    }

    public func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        // 已关：writer 清掉，后续 send / resize 直接丢弃（第 2 轮审计 #20），
        // 不再往已关的通道写，也不断着一个无用的写端引用。
        writer = nil
        // (第 8 轮 M-06) 关出站门 + 摘掉队尾引用：已排队的 Task 在写之前
        // 核对门、过期直接丢弃，不再往已关通道写；outboundTail 不再留着
        // 最后一个已关会话的 Task 引用。
        outboundGate.close()
        outboundTail = nil
        lock.unlock()

        finishStream()
        signalClose()
        // 关 SSH 连接（withPTY 的通道也随之关；重复关是幂等的）。
        // client.close() 是 async throws：起 Task 在后台关，不占主线程。
        let client = self.client
        Task {
            try? await client.close()
        }
    }

    // MARK: withPTY 壳

    /// 后台 Task 主体：进 withPTY，perform 未进入就失败时做一次 LANG 重试。
    private func runShell(cols: Int, rows: Int) async {
        do {
            try await enterPTY(cols: cols, rows: rows, environment: [langEnvironmentRequest()])
        } catch {
            let entered = locked { performEntered }
            if !entered {
                // perform 还没进入：可能是服务器拒收 LANG（AcceptEnv 未开），
                // 不带 env 再试一次；第二次失败才是真失败。
                do {
                    try await enterPTY(cols: cols, rows: rows, environment: [])
                } catch {
                    completeStart(with: error)
                    finish(exitCode: exitCodeFromError(error),
                           reason: "shell 启动失败（PTY/shell 请求被拒或通道被关）：\(SSHConnectionManager.describeTransportError(error))")
                    return
                }
            } else {
                // perform 已进入后 withPTY 抛错：shell 通道中途被关 /
                // 连接中断。原因记下给横幅，不再吞成「已断开」。
                finish(exitCode: exitCodeFromError(error),
                       reason: reasonFromStreamError(error))
                return
            }
        }
        // withPTY 正常返回：shell 已退出或 close() 发了关闭信号。
        finish(exitCode: locked { exitCode })
    }

    /// 一次 withPTY 进入：perform 里记 writer、泵输出、等关闭信号。
    private func enterPTY(
        cols: Int,
        rows: Int,
        environment: [SSHChannelRequestEvent.EnvironmentRequest]
    ) async throws {
        // v3 CI 核对：fork 的 PseudoTerminalRequest 初始化器参数
        //（wantReply / term / 宽高 / 像素宽高 / terminalModes）；
        // terminalModes 是必填参数，传空映射 = 不设特殊终端模式，用服务器默认。
        let request = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: "xterm-256color",
            terminalCharacterWidth: cols,
            terminalRowHeight: rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:]))
        // 门禁已过：withPTY 标 `@available(macOS 15.0, *)`，按 Swift 官方
        // 文档 `*` 表示其余所有平台可用，iOS 17 可调；最终以 v3 CI 编译为准。
        try await client.withPTY(request, environment: environment) { [weak self] inbound, writer in
            guard let self else { return }
            self.markPerformEntered(writer: writer)
            await self.pump(inbound: inbound)
        }
    }

    /// LANG=C.UTF-8：远端 shell 跑在 UTF-8 语言环境下，否则 readline/vim
    /// 会把中文当单字节处理（退格一次删一个字节、光标按字节跳）。
    /// v3 CI 核对：fork 的 EnvironmentRequest 初始化器参数
    ///（wantReply / name / value）是否与 v1 用的一致。
    private func langEnvironmentRequest() -> SSHChannelRequestEvent.EnvironmentRequest {
        SSHChannelRequestEvent.EnvironmentRequest(wantReply: true, name: "LANG", value: "C.UTF-8")
    }

    /// perform 入口：记下 writer、唤醒 start()（成功）、标记已进入。
    private func markPerformEntered(writer: TTYStdinWriter) {
        lock.lock()
        // 第 4 轮审计 C-09：close() 先赢了就别再把 writer 装回去。
        // 以前这里不查 closed，close 后 perform 进入会把 writer 重新装回，
        // start() 对一个已关的会话返回成功，tab 看起来“连上了”实际是死的。
        // 走 completeStart 记失败（只记一次、只恢复一次，与原有守卫一致）。
        if closed {
            lock.unlock()
            completeStart(with: SSHShellSessionError.closed)
            return
        }
        self.writer = writer
        performEntered = true
        startResult = .success(())
        let continuation = startContinuation
        startContinuation = nil
        lock.unlock()
        continuation?.resume()
    }

    /// perform 进入前失败：唤醒 start() 抛错（只记一次结果）。
    private func completeStart(with error: Error) {
        lock.lock()
        guard startResult == nil else {
            lock.unlock()
            return
        }
        startResult = .failure(error)
        let continuation = startContinuation
        startContinuation = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }

    /// 泵输出 + 等关闭信号，两边先结束的一边说了算。
    private func pump(inbound: TTYOutput) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                guard let self else { return }
                do {
                    for try await event in inbound {
                        switch event {
                        case .stdout(var buffer):
                            let data = buffer.readData(length: buffer.readableBytes) ?? Data()
                            if !data.isEmpty {
                                self.locked { self.receivedAnyOutput = true }
                                self.continuation.yield(data)
                            }
                        case .stderr(var buffer):
                            let data = buffer.readData(length: buffer.readableBytes) ?? Data()
                            if !data.isEmpty {
                                self.locked { self.receivedAnyOutput = true }
                                self.continuation.yield(data)
                            }
                        }
                    }
                    // 流正常结束：shell 以 0 退出（见 TTY.swift
                    // _executeCommandStream 的 .eof 分支：exitCode 非 0 时
                    // 流以 CommandFailed 终结，正常结束只对应 0 或无退出码）。
                    self.recordExitCode(0)
                } catch let failed as SSHClient.CommandFailed {
                    self.recordExitCode(failed.exitCode)
                    if failed.exitCode != 0 {
                        self.recordDisconnectReason(
                            "远端 shell 已退出（退出码 \(failed.exitCode)）\(self.noOutputHint())")
                    }
                } catch {
                    // 取消（close 赢了竞跑）或其他流错误：退出码保持原值
                    //（close 时为 nil，符合“用户主动关”的语义）。
                    // 非取消的流错误是真断开原因，必须记下——以前这里
                    // 直接吞掉，是「已断开」没原因的源头之一。
                    if !(error is CancellationError) {
                        self.recordExitCode(nil)
                        self.recordDisconnectReason(self.reasonFromStreamError(error))
                    }
                }
            }
            group.addTask { [weak self] in
                guard let self else { return }
                await self.waitForClose()
            }
            // 先结束的一方返回后：唤醒另一方（等信号的 Task 用
            // withCheckedContinuation，不响应取消，必须显式 resume），
            // 再取消另一方（泵输出的 for-await 响应 Task 取消而结束）。
            _ = await group.next()
            signalClose()
            group.cancelAll()
        }
    }

    /// 等 close() 的关闭信号（只恢复一次，由 signalClose 唤醒）。
    private func waitForClose() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if closeSignaled {
                lock.unlock()
                continuation.resume()
                return
            }
            closeContinuation = continuation
            lock.unlock()
        }
    }

    /// 发关闭信号（close() 与 pump 结束时都调，幂等）。
    private func signalClose() {
        lock.lock()
        closeSignaled = true
        let continuation = closeContinuation
        closeContinuation = nil
        lock.unlock()
        continuation?.resume()
    }

    private func recordExitCode(_ code: Int?) {
        lock.lock()
        defer { lock.unlock() }
        // 先记录的有效：close 竞跑赢了之后泵侧的取消不应覆盖已有值。
        if exitCode == nil { exitCode = code }
    }

    /// 零输出提示：shell 秒退且什么都没输出时附上，帮定位是
    /// 登录 shell / 账号限制问题，而不是网络或认证问题。
    private func noOutputHint() -> String {
        locked { receivedAnyOutput }
            ? ""
            : "，且没有任何输出——可能是登录 shell 配置出错、账号被限制或服务器主动断开"
    }

    private func recordDisconnectReason(_ reason: String) {
        lock.lock()
        defer { lock.unlock() }
        if disconnectReason == nil { disconnectReason = reason }
    }

    /// 流 / 通道错误翻成中文原因（带原始描述，截图能定位层级）。
    private func reasonFromStreamError(_ error: Error) -> String {
        if let failed = error as? SSHClient.CommandFailed {
            return "远端 shell 已退出（退出码 \(failed.exitCode)）\(noOutputHint())"
        }
        return "连接中断：\(SSHConnectionManager.describeTransportError(error))\(noOutputHint())"
    }

    private func exitCodeFromError(_ error: Error) -> Int? {
        if let failed = error as? SSHClient.CommandFailed {
            return failed.exitCode
        }
        return nil
    }

    // MARK: 内部

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// 收尾（只跑一次）：关输出流，在主线程调 onExit（带断开原因）。
    /// runShell 的两条路（成功返回 / 失败返回）互斥，onExitCalled 再守一道。
    /// 原因优先级：显式传入 / pump 记下的流错误 > 退出码推导 >
    /// 传输层断开 > 零输出秒退。用户主动 close() 不报原因。
    private func finish(exitCode: Int?, reason: String? = nil) {
        finishStream()
        signalClose()
        let (shouldCall, finalReason): (Bool, String?) = locked {
            if onExitCalled { return (false, nil) }
            onExitCalled = true
            if closed { return (true, nil) }
            if let reason { return (true, reason) }
            if let disconnectReason { return (true, disconnectReason) }
            if let exitCode, exitCode != 0 {
                return (true, "远端 shell 已退出（退出码 \(exitCode)）")
            }
            if transportDropped && exitCode == nil {
                return (true, "网络连接已断开\(receivedAnyOutput ? "" : "，且没有任何输出")")
            }
            if !receivedAnyOutput {
                return (true, "远端 shell 刚启动就结束了，没有任何输出——可能是登录 shell 配置出错、账号被限制或服务器主动断开")
            }
            return (true, nil)
        }
        guard shouldCall else { return }
        if let handler = onExit {
            Task { @MainActor in
                handler(exitCode, finalReason)
            }
        }
    }

    private func finishStream() {
        lock.lock()
        defer { lock.unlock() }
        guard !streamFinished else { return }
        streamFinished = true
        continuation.finish()
    }
}
