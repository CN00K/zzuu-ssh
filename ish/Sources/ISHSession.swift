//  ISHSession.swift
//  zzuu-ssh — one live guest PTY session (pure Swift).
//
//  Thin wrapper over ISHKernel's per-session API (ISHKernel.h,
//  stage 5.3 multi-terminal): one ISHSession is one interactive
//  guest shell (e.g. /bin/bash) on its own fake PTY, with its own
//  input buffer, termios, winsize and output handler, routed by a
//  UUID session id. This is what the new app's terminal page opens
//  for its local iSH terminal (the remote SSH terminal uses the
//  same SwiftTerm view, a different data source).
//
//  Lifecycle: init() -> start(command:) -> sendInput/resize ->
//  close(). A session is single-use: after close(), open a new
//  ISHSession for a new shell. deinit closes the session.
//
//  The kernel caps live PTY sessions at ISHPtyMaxSessions (8,
//  interactive terminals + tty execs combined); starting past the
//  cap throws ISHSessionError.sessionCapReached.
//
//  Output: register `onOutput` BEFORE start() — no output can be
//  missed that way (output can only start after task_start, which
//  runs after start() returns, but registering first costs nothing).
//  The handler is called on the main queue with each drained batch
//  of that session's PTY bytes. Exit: `onExit` fires with the
//  decoded exit code (ISHDecodeWaitStatus) when the guest process
//  exits (ISHGuestExitedNotification, main queue), and the session
//  releases itself at that point (observer/handler removed, PTY
//  slot returned — R8-02); a later close() is a no-op.
//
//  Hard rules (ISHKernel.h): PID 1 never exits; close() only kills
//  pid >= 2 (the guest process group of this session) and never
//  touches pid 1. After stopGuest the kernel stays booted; a later
//  start() on a new ISHSession works again.

import Foundation

/// A failure to start a guest PTY session. The case names match the
/// executeCommand:pid:sessionId:fsContext:cols:rows: return codes
/// (ISHKernel.h): -1 not booted, -2 empty command, -3 start timed
/// out, -4 spawn failed, -5 session cap reached.
public enum ISHSessionError: Error, LocalizedError {
  case notBooted
  case emptyCommand
  case startTimeout
  case spawnFailed
  case sessionCapReached
  case alreadyStarted
  case unknown(Int32)

  init(returnCode rc: Int32) {
    switch rc {
    case -1: self = .notBooted
    case -2: self = .emptyCommand
    case -3: self = .startTimeout
    case -4: self = .spawnFailed
    case -5: self = .sessionCapReached
    default: self = .unknown(rc)
    }
  }

  public var errorDescription: String? {
    switch self {
    case .notBooted: return "iSH 内核未启动（先调用 ISHRuntime.shared.boot()）"
    case .emptyCommand: return "会话命令为空"
    case .startTimeout: return "会话启动超时"
    case .spawnFailed: return "会话进程创建失败"
    case .sessionCapReached: return "已达 PTY 会话上限（\(ISHSession.maxSessions) 个）"
    case .alreadyStarted: return "会话已启动（一个 ISHSession 只开一次）"
    case .unknown(let rc): return "会话启动失败（rc=\(rc)）"
    }
  }
}

/// One live guest PTY session.
public final class ISHSession {
  /// The UUID session id routed by the kernel. Unique among live
  /// sessions (the kernel refuses a duplicate live id).
  public let id: String

  /// Guest pid of the shell, once started.
  public private(set) var pid: Int32?

  /// True after close() (idempotent).
  public private(set) var isClosed = false

  /// Per-session output handler: called on the main queue with each
  /// drained batch of this session's PTY bytes. Set BEFORE start()
  /// so no output can be missed.
  public var onOutput: ((Data) -> Void)?

  /// Called on the main queue with the decoded exit code when the
  /// guest process exits (normal exit -> exit code, killed by
  /// signal N -> 128 + N).
  public var onExit: ((Int) -> Void)?

  /// Maximum live PTY sessions (ISHKernel.h: ISHPtyMaxSessions).
  public static var maxSessions: Int { Int(ISHPtyMaxSessions) }

  /// Current live PTY session count (for diagnostics / cap checks).
  public static var liveSessionCount: Int { Int(ISHKernel.shared.ptySessionCount()) }

  private let kernel = ISHKernel.shared
  private var exitObserver: NSObjectProtocol?
  /// (第 8 轮审计 R8-05) start 是否已被调用过。只看 pid == nil 挡不住
  /// 并发二次 start：第一次还在后台等 spawn（pid 未赋值）时第二次进来，
  /// 两个 observer 先后注册（前一个被覆盖、永远摘不掉）、两个 guest
  /// 先后 spawn，后赋值的 pid 盖掉先的，先 spawn 的那个失去关闭路径。
  /// 本类本就是 single-use（见文件头），start 失败也不重试同一实例，
  /// 失败后开新 ISHSession。只在主队列读写（start 的守卫与置位都在
  /// 第一个 MainActor.run 里，一步完成，无竞态窗口）。
  private var startCalled = false
  /// 第 6 轮审计 I-03：start 在后台等 spawn 时，guest 若瞬间退出，通知
  /// 可能在 pid 赋值前就投递到主队列——按 pid 过滤会把它丢掉。先按
  /// 通知里的 pid 暂存，pid 赋值时再核对投递。
  /// (第 8 轮审计 R8-04) 以前只暂存第一条（单个可选元组）：spawn 窗口内
  /// 若先有别的会话退出占了槽，本会话随后退出就被 `pendingExit == nil`
  /// 守卫丢掉，onExit 永远不发。改按 pid 建字典，窗口内每条退出各存
  /// 各的，pid 赋值时按 key 取本会话那条、其余整表丢弃。字典设上限
  /// 防窗口内大量 guest 退出把内存撑大（超限的新条目丢弃——与旧行为
  /// 同级降级，且 256 条远超 8 个 PTY 会话的现实退出量）。
  private var pendingExits: [Int32: Int] = [:]

  public init() {
    self.id = UUID().uuidString
  }

  deinit {
    close()
  }

  /// Start the session: run `command` (default /usr/bin/env LANG=C.UTF-8 /bin/bash,
  /// so the guest shell runs in a UTF-8 locale — required for Chinese keyboard
  /// input, otherwise bash readline treats multibyte chars as single bytes)
  /// as a child of init (pid >= 2) on its own fake PTY. Registers the output
  /// handler before executing, so no output can be missed. Throws
  /// ISHSessionError on failure (including .sessionCapReached past
  /// the 8-session cap, and .notBooted before ISHRuntime.boot()).
  ///
  /// (第 6 轮审计 I-03) async：executeCommand 在调用线程上同步等 spawn
  /// 最长 10 秒，以前 start 跑在主队列，主线程会被钉住 10 秒。现在
  /// observer 注册与 pid 赋值仍在主队列（保持“通知投递在 pid 赋值之后”
  /// 的时序），只有 executeCommand 本身放后台队列跑；guest 若在 pid
  /// 赋值前进退出，通知先暂存（pendingExit），赋值时再按 pid 核对投递。
  public func start(command: [String] = ["/usr/bin/env", "LANG=C.UTF-8", "/bin/bash"], cols: Int = 80, rows: Int = 24) async throws {
    // 主队列上的准备工作：守卫、observer 注册（都在 spawn 之前）。
    // 注意：输出 handler 不在这里注册——会话记录是 executeCommand 内部
    // 才创建的，在此之前调 setPtyOutputHandler 会因查不到记录被静默丢弃
    //（ISHKernel.m：if (!record) return;），终端收不到任何输出。
    try await MainActor.run {
      // (R8-05) startCalled 与守卫检查同在主队列一步完成：并发二次
      // start 必有一个先置位，另一个在这里被拒，不会双 spawn。
      guard !startCalled, pid == nil, !isClosed else { throw ISHSessionError.alreadyStarted }
      startCalled = true
      // 退出观察者要在 spawn 之前就注册好（第 2 轮审计 #14）：guest 若瞬间退出，
      // 通知可能在 executeCommand 返回前就发出来，注册晚了会漏掉 onExit。
      // 闭包在投递时才读 self.pid（按 pid 过滤）；pid 没赋值时先暂存通知，
      // 赋值时再核对投递（第 6 轮 I-03），不会误判、不会漏接。
      exitObserver = NotificationCenter.default.addObserver(
        forName: NSNotification.Name.ISHGuestExited, object: nil, queue: .main
      ) { [weak self] note in
        guard let self,
              let exitedPid = note.userInfo?["pid"] as? NSNumber else { return }
        let code = (note.userInfo?["code"] as? NSNumber)?.intValue ?? 0
        let decoded = Int(ISHDecodeWaitStatus(Int32(code)))
        if let pid = self.pid {
          guard exitedPid.int32Value == pid else { return }
          // (R8-02) 退出即释放会话（摘 observer / 清 handler /
          // closePtySession 归还 PTY 位），不再等调用方 close()。
          self.releaseAfterExit(code: decoded)
        } else if self.pendingExits[exitedPid.int32Value] != nil
                    || self.pendingExits.count < 256 {
          // (R8-04) 按 pid 各存各的，不再被先到的别的会话占槽。
          self.pendingExits[exitedPid.int32Value] = decoded
        }
      }
    }
    // executeCommand 在后台等 spawn（最长 10 秒），不占主线程。
    // 需 CI 编译验证（detached 任务捕获 kernel/command/id）。
    let (rc, outPid): (Int32, Int32) = await Task.detached(priority: .userInitiated) { [kernel, command, id, cols, rows] in
      var outPid: Int32 = 0
      let rc = kernel.executeCommand(command, pid: &outPid, sessionId: id,
                                     fsContext: 0, cols: Int32(cols), rows: Int32(rows))
      return (rc, outPid)
    }.value
    // 回主队列：失败清理或 pid 赋值（都在主队列，与 observer 投递串行）。
    try await MainActor.run {
      guard rc == 0 else {
        kernel.setPtyOutputHandler(nil, forSession: id)
        if let observer = exitObserver {
          NotificationCenter.default.removeObserver(observer)
          exitObserver = nil
        }
        pendingExits.removeAll()
        // 第 6 轮审计 I-02：失败也要释放 PTY 注册位，否则每次失败重试都
        // 永久占一位（上限 8），几次失败就报 sessionCapReached。
        // closePtySession 对未知 id 是 no-op；ObjC 侧三条失败路径里已有
        // discard 的，再调一次也不会 double-free。
        kernel.closePtySession(id)
        throw ISHSessionError(returnCode: rc)
      }
      // (第 13 轮 M03) spawn 返回后复核 isClosed：启动中点“取消启动”时，
      // close() 对尚未创建的会话是 no-op，spawn 随后成功却无人再关，
      // 会留下孤儿 bash + 永久少一个 PTY 位（上限 8）。已关时按失败分支
      // 同款清理（清 handler + 摘 observer + 丢 pendingExit + 释放 PTY 位），
      // 再抛错，不赋值 pid、不投递 pendingExit。
      guard !isClosed else {
        kernel.setPtyOutputHandler(nil, forSession: id)
        if let observer = exitObserver {
          NotificationCenter.default.removeObserver(observer)
          exitObserver = nil
        }
        pendingExits.removeAll()
        kernel.closePtySession(id)
        throw ISHSessionError.alreadyStarted
      }
      pid = outPid
      // 输出 handler 必须在这里注册（executeCommand 成功之后）：会话记录
      // 是 executeCommand 内部创建的，在此之前调 setPtyOutputHandler 会
      // 因查不到记录被静默丢弃（真机 bug：终端一片空白、打字没反应——输入
      // 其实进了 bash，只是回显与输出没有任何投递目标，屏幕上什么都不显示）。
      // guest 只能在 task_start 之后才开始输出，而 task_start 跑在
      // executeCommand 返回之后，所以这里注册不会丢输出；再 drain 一次，
      // 把注册前已进缓冲的字节也补出来（handler 与 drain 是同一缓冲的两种
      // 视图，字节只会投递一次，不会重复，见 ISHKernel.h）。
      kernel.setPtyOutputHandler({ [weak self] data in self?.onOutput?(data) }, forSession: id)
      let buffered = kernel.drainOutput(forSession: id)
      if !buffered.isEmpty { onOutput?(buffered) }
      // (R8-04) 暂存的提前退出按 pid 取本会话那条，其余（别的会话的）
      // 整表丢弃。(R8-02) 取到即走 releaseAfterExit 释放会话——注意这
      // 发生在 start() 返回之前：调用方随后持有的已是已释放会话，
      // onExit 已投递、PTY 位已归还，start() 本身仍正常返回（spawn
      // 是成功的，只是 guest 瞬间退出了）。
      let pendingCode = pendingExits[outPid]
      pendingExits.removeAll()
      if let pendingCode {
        releaseAfterExit(code: pendingCode)
      }
    }
  }

  /// Write raw bytes into the session's PTY (the guest shell's
  /// stdin). No-op for a closed session (the kernel drops input for
  /// unknown sessions).
  public func sendInput(_ data: Data) {
    kernel.sendInput(data, sessionId: id)
  }

  /// Convenience for sendInput(_:) with a UTF-8 string.
  public func sendInput(_ string: String) {
    kernel.sendInputString(string, sessionId: id)
  }

  /// Resize the session's PTY (cols x rows) and deliver SIGWINCH to
  /// the foreground process group. Call with the SwiftTerm view's
  /// actual size after start() (the 80x24 default is only a
  /// placeholder until the view reports its size).
  public func resize(cols: Int, rows: Int) {
    kernel.setTerminalSize(Int32(cols), rows: Int32(rows), sessionId: id)
  }

  /// Drain and return all output buffered for this session since the
  /// last drain (or since the last onOutput batch — the two are two
  /// views of the same buffer; a byte is delivered exactly once, by
  /// whichever drains first). Use only when no onOutput handler is
  /// set; with a handler set, output arrives there instead.
  public func drainOutput() -> Data {
    kernel.drainOutput(forSession: id)
  }

  /// Exit code of the guest process (decoded), or nil when it has
  /// not exited yet.
  public func exitCode() -> Int? {
    guard let pid, let raw = kernel.exitCode(forGuestPid: pid) else { return nil }
    return Int(ISHDecodeWaitStatus(raw.int32Value))
  }

  /// Close the session: marks it closed, removes the output handler
  /// and the exit observer, kills the guest process group, and
  /// unregisters it. Idempotent; never touches pid 1.
  public func close() {
    // 第 4 轮审计 C-09：start() 约定在主队列调，close() 也要回主队列，
    // 否则 isClosed/pid 的读写与 start() 竞争。deinit 可能在任意线程
    // 触发（LocalTerminalManager.deinit → close()），先切回主队列。
    guard Thread.isMainThread else {
      DispatchQueue.main.sync { [weak self] in self?.close() }
      return
    }
    guard !isClosed else { return }
    isClosed = true
    if let observer = exitObserver {
      NotificationCenter.default.removeObserver(observer)
      exitObserver = nil
    }
    pendingExits.removeAll()
    // 显式清 output handler（closePtySession 也会清，双保险；会话
    // 记录尚未创建时——start 还在 spawn——这一调会被内核静默丢弃，
    // 无副作用，spawn 成功后由 start 的 isClosed 复核分支再清一次）。
    kernel.setPtyOutputHandler(nil, forSession: id)
    kernel.closePtySession(id)
  }

  /// (第 8 轮审计 R8-02) guest 退出后的释放：以前 onExit 只通知、
  /// 不释放，PTY 注册位（上限 8）、observer、output handler 全留着，
  /// 直到调用方 close()/deinit——shell 里敲 exit 后若 tab 一直开着，
  /// 位子就一直占着，敲几次 exit 开几个新 tab 就能顶到上限。
  /// 现在退出投递时就地释放：先置 isClosed（防 onOutput/onExit 回调
  /// 里重入 close() 双重释放，也保证 onExit 只投递一次），摘
  /// observer，drain 最后一批缓冲输出投给 onOutput（不丢尾巴），
  /// 再清 handler + closePtySession 归还注册位，最后才调 onExit。
  /// 注意 closePtySession 会杀 guest 进程组：shell 退出后组内残留的
  /// 后台任务随之被杀——与远程 SSH 断开同语义，会话已结束。
  /// 只在主队列调（observer 投递与 start 的 pid 赋值都在主队列）。
  /// 调用方侧（LocalTerminalManager 把 session 置 nil 等）不在本文件
  /// 范围：manager 仍持有本实例，但它已 isClosed，send/resize 经
  /// 内核对未知会话 no-op，close() 幂等，不会误杀新会话（id 每
  /// 实例唯一）。
  private func releaseAfterExit(code: Int) {
    guard !isClosed else { return }
    isClosed = true
    if let observer = exitObserver {
      NotificationCenter.default.removeObserver(observer)
      exitObserver = nil
    }
    pendingExits.removeAll()
    let buffered = kernel.drainOutput(forSession: id)
    if !buffered.isEmpty { onOutput?(buffered) }
    kernel.setPtyOutputHandler(nil, forSession: id)
    kernel.closePtySession(id)
    onExit?(code)
  }
}
