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
//  exits (ISHGuestExitedNotification, main queue).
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
  public func start(command: [String] = ["/usr/bin/env", "LANG=C.UTF-8", "/bin/bash"], cols: Int = 80, rows: Int = 24) throws {
    guard pid == nil else { throw ISHSessionError.alreadyStarted }
    guard !isClosed else { throw ISHSessionError.alreadyStarted }
    kernel.setPtyOutputHandler({ [weak self] data in self?.onOutput?(data) }, forSession: id)
    var outPid: Int32 = 0
    let rc = kernel.executeCommand(command, pid: &outPid, sessionId: id,
                                   fsContext: 0, cols: Int32(cols), rows: Int32(rows))
    guard rc == 0 else {
      kernel.setPtyOutputHandler(nil, forSession: id)
      throw ISHSessionError(returnCode: rc)
    }
    pid = outPid
    exitObserver = NotificationCenter.default.addObserver(
      forName: ISHGuestExitedNotification, object: nil, queue: .main
    ) { [weak self] note in
      guard let self,
            let exitedPid = note.userInfo?["pid"] as? NSNumber,
            exitedPid.int32Value == self.pid else { return }
      let code = (note.userInfo?["code"] as? NSNumber)?.intValue ?? 0
      self.onExit?(Int(ISHDecodeWaitStatus(Int32(code))))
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
    guard !isClosed else { return }
    isClosed = true
    if let observer = exitObserver {
      NotificationCenter.default.removeObserver(observer)
      exitObserver = nil
    }
    kernel.closePtySession(id)
  }
}
