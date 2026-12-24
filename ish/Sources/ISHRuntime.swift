//  ISHRuntime.swift
//  zzuu-ssh — iSH guest lifecycle (pure Swift).
//
//  Pure-Swift port of dsh-go's ISHRuntime (app/ios/Runner/ISHRuntime.swift,
//  Stage 2 native bridge layer, design §3, step 2.3). The old plugin
//  shell is removed — no method/event channels, no channel call or
//  result types — the lifecycle is driven directly through the Swift
//  API below (boot/stop/restart/reset/status/getLogs).
//  Everything else is unchanged: the phase state machine, the
//  lifecycleBusy serialisation, the 100-entry log ring, the workspace
//  bind-mount and the /root backup-restore logic (M-7).
//
//  iSH's stop/restart are repeatable and must never inherit a terminal
//  "exited" semantic (in dsh-go this was Node's `nodeExited`: Node exit
//  is terminal and needs an app relaunch; iSH stop only stops the guest
//  (pid >= 2), the app lives, and a later boot() works again).
//
//  API:
//    status            -> {phase, booted, rootfsReady, rootfsVersion,
//                        kernelVersion, guestMemoryBytes,
//                        guestProcessCount, governors, error?}
//                        (governors: live snapshot — memory governor
//                        state, fork-guard counters, fork-rate stats,
//                        background CPU governor state)
//    boot / stop / restart -> async throws (idempotent)
//    reset(keepUserData:)  -> async throws
//    getLogs(lines:) / getLogSnapshot(lines:)
//                        -> [String] / (entries, throughSeq)
//
//  Events (closures, delivered on the main queue):
//    onStatusChange    <- status dict (error flattened to "code: message")
//    onLogEntry        <- {seq, line, stream} per log line
//
//  STARTUP ORDER: performBoot installs the iSH crash handler itself
//  before bootWithRootPath: (the kernel refuses with -3 if it is not
//  installed). If the host app installs its own signal handlers,
//  install them BEFORE calling boot(), so the iSH handler captures
//  them in g_prev and chains (same order requirement as dsh-go's
//  mitigation ①, design §6 risk 1 — there the handler had to capture
//  Node's handler; here it is the host app's).
//
//  THREADING: all lifecycle state is owned by the main queue.
//  boot/stop/restart/reset do their long work on a background queue
//  and resume the caller's continuation exactly once, on the main
//  queue, when done. A second lifecycle call while one is in flight
//  throws `ish_busy`. Lifecycle methods may be called from any queue;
//  dispatchLifecycle bounces to the main queue first.
//
//  LOGS: lifecycle/system events only, kept in a 100-entry ring
//  ({seq, line, stream}), each line truncated to 1024 chars.
//  (第 8 轮审计 R8-01) Guest PTY output (stdout) is NOT collected:
//  it used to arrive via ISHKernel.outputCallback, be decoded and
//  split into lines on the main queue and pushed through the ring
//  — every terminal byte paid main-thread decode/split/append, a
//  `cat` of a big file churned the ring and evicted the system
//  events anyone might actually read, and terminal content (which
//  can include secrets the user prints) sat in a log buffer nobody
//  reads. The outputCallback is now left nil (the kernel checks
//  for nil before fanning out), so per-session handlers are the
//  only output path. Trade-off: PID 1 / supervisor output, which
//  had no session and only reached this ring, is no longer logged.

import Foundation

/// An iSH lifecycle failure. `code` is the stable machine-readable code
/// (same strings the old `dsh/ish` channel returned); `message` is human
/// readable. Known codes: ish_busy, ish_workspace_missing,
/// ish_rootfs_io, ish_rootfs_broken_restart_app, ish_restart_app_meta_db,
/// ish_rootfs_upgrade_requires_reset, ish_rootfs_missing,
/// ish_rootfs_corrupt, ish_rootfs_kernel_booted, ish_rootfs_failed,
/// ish_crash_handler_failed, ish_boot_no_data, ish_boot_timeout,
/// ish_boot_crash_handler_missing, ish_boot_reset_flag, ish_boot_failed,
/// ish_stop_blocked, ish_reset_failed.
public struct ISHError: Error, LocalizedError, Equatable {
  public let code: String
  public let message: String

  public init(code: String, message: String) {
    self.code = code
    self.message = message
  }

  public var errorDescription: String? { "\(code): \(message)" }
}

/// iSH guest lifecycle, driven directly from Swift.
public final class ISHRuntime: NSObject {
  public static let shared = ISHRuntime()

  /// Pinned ish-arm64 commit (third_party/ish/source.json).
  private static let kernelVersion = "0fd17a13"

  /// Host workspace shared into the guest at /home/workspace
  /// (same directory DSH uses as its working directory).
  /// Shared with FilesPlugin.resolveGuest: guest paths under
  /// /home/workspace map here, not under RootfsManager.dataURL —
  /// keep this the single definition of the location.
  static var hostWorkspaceURL: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("runtime/rootfs/root/workspace", isDirectory: true)
  }

  /// Called on the main queue whenever the status changes (phase,
  /// error, ...). The dict is the `status` payload below, with the
  /// error flattened to a "code: message" string.
  public var onStatusChange: (([String: Any]) -> Void)?

  /// Called on the main queue for each new log entry
  /// {seq, line, stream}.
  public var onLogEntry: (([String: Any]) -> Void)?

  private let files = FileManager.default
  private let kernel = ISHKernel.shared

  private var phase: String = ISHRuntime.initialPhase()
  private var lastError: [String: String]?
  private var logs: [[String: Any]] = []
  private var logSequence = 0
  private var lifecycleBusy = false

  private static func initialPhase() -> String {
    if ISHKernel.shared.isBooted { return "running" }
    return RootfsManager.isInstalled ? "installed" : "notInstalled"
  }

  override init() {
    super.init()
    // (R8-01) Deliberately do NOT set kernel.outputCallback: guest
    // stdout must not enter the log ring (see LOGS note at top).
    // Leaving it nil also stops the kernel fanning every session
    // batch out to a second main-queue consumer.
  }

  // MARK: - Public API

  /// Current lifecycle status. Same dictionary shape as the old
  /// `dsh/ish` channel's `status` (minus the loopback diagnostics —
  /// the loopback service is not part of this module).
  public var status: [String: Any] {
    readOnMain {
      var count: Int32 = 0
      var anon: UInt64 = 0
      let n = kernel.getGuestProcessCount(&count, anonBytes: &anon)
      var value: [String: Any] = [
        "phase": phase,
        "booted": kernel.isBooted,
        "rootfsReady": RootfsManager.isInstalled,
        "kernelVersion": Self.kernelVersion,
        "guestMemoryBytes": n >= 0 ? Int(anon) : 0,
        "guestProcessCount": Int(n),
        "governors": kernel.resourceGovernorStatus(),
      ]
      if let hash = RootfsManager.installedHash() { value["rootfsVersion"] = hash }
      if let error = lastError { value["error"] = error }
      return value
    }
  }

  /// Last `lines` log lines (newest last). Default 100 (the whole ring).
  public func getLogs(lines: Int = 100) -> [String] {
    readOnMain {
      let count = max(0, lines)
      return Array(logs.suffix(count)).compactMap { $0["line"] as? String }
    }
  }

  /// Last `lines` log entries ({seq, line, stream}) plus the sequence
  /// number they run through.
  public func getLogSnapshot(lines: Int = 100) -> (entries: [[String: Any]], throughSeq: Int) {
    readOnMain {
      let count = max(0, lines)
      return (Array(logs.suffix(count)), logSequence)
    }
  }

  /// Ensure the host workspace directory exists and is bind-mounted
  /// into the guest at /home/workspace (idempotent). Throws
  /// `ish_workspace_missing` when the directory cannot be created.
  /// NOT a lifecycle operation: no `ish_busy` guard, safe to call on
  /// demand right before opening a terminal.
  /// (第 6 轮审计 I-16) 以前成功不保证挂载：bindMountPath 返回非 0 时
  /// ensureHostWorkspace() 只记一条日志，仍返回 true。现在已 boot 时
  /// 复调一次 bindMountPath（幂等：先清旧链接再建），失败就抛
  /// ish_workspace_missing；未 boot 时 bindMountPath 本来就返回 -1
  /// （没有 rootfs 可挂），所以 boot 前调只保证目录，不保证挂载。
  /// boot 路径本身用的 ensureHostWorkspace() 不动，挂载失败在 boot 里
  /// 保持非致命降级。当前零调用方，需 CI 编译验证。
  public func ensureWorkspace() throws {
    guard ensureHostWorkspace() else { throw reportWorkspaceMissing() }
    guard kernel.isBooted else { return }
    let mountRc = kernel.bindMountPath("/home/workspace", toHostPath: Self.hostWorkspaceURL.path, readOnly: false)
    guard mountRc == 0 else {
      let message = "工作目录挂载失败（rc=\(mountRc)）：/home/workspace 不共享"
      DispatchQueue.main.async { [weak self] in
        self?.setPhase("error", error: ["code": "ish_workspace_missing", "message": message])
        self?.log("workspace 挂载失败：\(message)")
      }
      throw ISHError(code: "ish_workspace_missing", message: message)
    }
  }

  /// Boot the guest (installs the rootfs on first run, installs the
  /// crash handler, boots the kernel). Idempotent: a booted kernel
  /// returns successfully (repairing a broken tree in place when
  /// needed). Throws an ISHError on failure.
  public func boot() async throws {
    try await withCheckedThrowingContinuation { continuation in
      dispatchLifecycle(.boot, keepUserData: false) { continuation.resume(with: $0) }
    }
  }

  /// Stop the guest (SIGTERM then SIGKILL to pid >= 2; PID 1 never
  /// exits). Idempotent: returns successfully when already stopped.
  /// Throws `ish_stop_blocked` when the guest does not stop within 5 s.
  public func stop() async throws {
    try await withCheckedThrowingContinuation { continuation in
      dispatchLifecycle(.stop, keepUserData: false) { continuation.resume(with: $0) }
    }
  }

  /// Restart the guest (stop, then run again — the kernel stays booted,
  /// so no relaunch is needed). When not booted, restart is just a boot.
  public func restart() async throws {
    try await withCheckedThrowingContinuation { continuation in
      dispatchLifecycle(.restart, keepUserData: false) { continuation.resume(with: $0) }
    }
  }

  /// Delete the rootfs (fresh install on the next boot). When the
  /// kernel is booted, the reset-while-booted path runs instead
  /// (stops the guest, deletes the rootfs synchronously; the next boot
  /// reinstalls it from the bundled zip — no relaunch required).
  /// When `keepUserData` is true, Guest /root is backed up first and
  /// restored by the next boot.
  public func reset(keepUserData: Bool = false) async throws {
    try await withCheckedThrowingContinuation { continuation in
      dispatchLifecycle(.reset, keepUserData: keepUserData) { continuation.resume(with: $0) }
    }
  }

  // MARK: - Lifecycle dispatch

  private enum LifecycleMethod {
    case boot, stop, restart, reset
  }

  /// Serialize lifecycle operations: a second call while one is in
  /// flight fails with `ish_busy` instead of racing the phase machine.
  /// May be called from any queue — the guard runs on the main queue
  /// (all lifecycle state is main-queue owned); the work itself runs
  /// on a background queue and `completion` is called exactly once,
  /// on the main queue.
  private func dispatchLifecycle(_ method: LifecycleMethod, keepUserData: Bool,
                                 completion: @escaping (Result<Void, Error>) -> Void) {
    guard Thread.isMainThread else {
      DispatchQueue.main.sync {
        dispatchLifecycle(method, keepUserData: keepUserData, completion: completion)
      }
      return
    }
    guard !lifecycleBusy else {
      completion(.failure(ISHError(code: "ish_busy",
                                   message: "An iSH lifecycle operation is already in progress.")))
      return
    }
    lifecycleBusy = true
    DispatchQueue.global(qos: .userInitiated).async {
      // Strong capture: the operation must call `completion` exactly
      // once (the async/throws wrapper's continuation depends on it).
      // ISHRuntime is a singleton, and GCD always runs the block.
      switch method {
      case .boot: self.performBoot(completion: completion)
      case .stop: self.performStop(completion: completion)
      case .restart: self.performRestart(completion: completion)
      case .reset: self.performReset(keepUserData: keepUserData, completion: completion)
      }
    }
  }

  /// Clear the busy flag on the main queue, then call the completion
  /// exactly once with `error` (nil = success).
  private func finish(_ completion: @escaping (Result<Void, Error>) -> Void, _ error: ISHError?) {
    // 第 4 轮审计 C-19：先同步清 busy 标志，再 async 调 completion。
    // 以前清标志包在 main.async 里，操作已完成、清标志的块还没跑的
    // 那个 runloop 空档里，第二次 boot()/stop() 会误报 ish_busy。
    // finish 只在 perform*（后台队列）里调，main.sync 安全；
    // 万一以后在主队列调，先判 Thread.isMainThread 防死锁。
    if Thread.isMainThread {
      lifecycleBusy = false
    } else {
      DispatchQueue.main.sync { [weak self] in self?.lifecycleBusy = false }
    }
    DispatchQueue.main.async {
      if let error { completion(.failure(error)) } else { completion(.success(())) }
    }
  }

  /// 在主队列上读一段状态（phase/lastError/logs 是主队列拥有的）。
  /// 已在主队列就直接跑，不在就同步切过去（第 4 轮审计 C-19：
  /// status/getLogs/getLogSnapshot 直接读会与主队列的 setPhase
  /// 形成数据竞争）。需 CI 编译验证（闭包的 Sendable 标注）。
  private func readOnMain<T>(_ body: () -> T) -> T {
    if Thread.isMainThread {
      return body()
    }
    return DispatchQueue.main.sync { body() }
  }

  // MARK: - Status

  private func setPhase(_ next: String, error: [String: String]? = nil) {
    phase = next
    lastError = error
    publishStatus()
  }

  private func publishStatus() {
    var value = status
    if let reason = value["error"] as? [String: String] {
      value["error"] = [reason["code"], reason["message"]].compactMap { $0 }.joined(separator: ": ")
    }
    onStatusChange?(value)
  }

  private func error(_ code: String, _ message: String) -> ISHError {
    ISHError(code: code, message: message)
  }

  // MARK: - Logs

  /// Log-ring caps (R8-01): at most 100 entries, each line at most
  /// 1024 chars — a single huge system line (e.g. an error embedding
  /// a long path list) must not blow up the ring's memory either.
  private static let maxLogEntries = 100
  private static let maxLogLineChars = 1024

  private func log(_ line: String, stream: String = "system") {
    // (R8-01) stdout never enters the ring, even if a future caller
    // tries: terminal content is not lifecycle logging.
    guard stream != "stdout" else { return }
    // All channel state is main-queue owned; the rootfs progress
    // closure is documented main-queue, but never trust a callback.
    if !Thread.isMainThread {
      DispatchQueue.main.async { [weak self] in self?.log(line, stream: stream) }
      return
    }
    let capped = line.count > Self.maxLogLineChars
      ? String(line.prefix(Self.maxLogLineChars)) + "…（已截断）"
      : line
    logSequence += 1
    let entry: [String: Any] = ["seq": logSequence, "line": capped, "stream": stream]
    logs.append(entry)
    onLogEntry?(entry)
    if logs.count > Self.maxLogEntries {
      logs.removeFirst(logs.count - Self.maxLogEntries)
    }
    NSLog("ish: %@", capped)
  }

  // MARK: - Boot

  /// Ensure the host workspace directory exists and is bind-mounted
  /// into the guest at /home/workspace (design §2.6; idempotent —
  /// safe to call again after boot). The terminal layer validates this
  /// directory before creating a terminal session; if it is missing
  /// the terminal fails with "working-directory: directory does not
  /// exist" (build 43 device test 23:03).
  /// (Build 44) This used to live only in the fresh-boot path, so
  /// the kernel.isBooted early-return branch never created the
  /// directory or the mount — same class of bug as build 42 (the
  /// loopback service was not restarted in that branch either).
  /// (Build 45) Returns whether the directory exists after the
  /// attempt, so a silent create failure surfaces as a clear boot
  /// error instead of a cryptic terminal error later. The
  /// bind-mount itself stays non-fatal (the guest boots without it).
  @discardableResult
  private func ensureHostWorkspace() -> Bool {
    do {
      try files.createDirectory(at: Self.hostWorkspaceURL, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
    } catch {
      DispatchQueue.main.async { [weak self] in
        self?.log("/home/workspace 宿主目录创建失败：\(error.localizedDescription)")
      }
      return false
    }
    guard files.fileExists(atPath: Self.hostWorkspaceURL.path) else {
      DispatchQueue.main.async { [weak self] in
        self?.log("/home/workspace 宿主目录创建后仍不存在")
      }
      return false
    }
    let mountRc = kernel.bindMountPath("/home/workspace", toHostPath: Self.hostWorkspaceURL.path, readOnly: false)
    if mountRc != 0 {
      DispatchQueue.main.async { [weak self] in
        self?.log("/home/workspace 挂载失败（rc=\(mountRc)），终端可用但 workspace 不共享")
      }
    }
    return true
  }

  /// Build the workspace-missing error and report it (phase -> error,
  /// log line). Shared by ensureWorkspace() and the boot path.
  private func reportWorkspaceMissing() -> ISHError {
    let message = "工作目录创建失败：\(Self.hostWorkspaceURL.path) 不存在，终端无法启动"
    DispatchQueue.main.async { [weak self] in
      self?.setPhase("error", error: ["code": "ish_workspace_missing", "message": message])
      self?.log("boot 失败：\(message)")
    }
    return ISHError(code: "ish_workspace_missing", message: message)
  }

  /// Fail performBoot with a clear error when the host workspace
  /// directory cannot be created (build 45): without it the terminal
  /// layer rejects every terminal with the cryptic "working-directory:
  /// directory does not exist", so surface the cause here instead.
  private func failWorkspaceMissing(completion: @escaping (Result<Void, Error>) -> Void) {
    let error = reportWorkspaceMissing()
    finish(completion, error)
  }

  /// Restore a pending /root backup, if any (M-7). Returns false when
  /// the restore failed, after failing the boot: the backup is kept
  /// and the next boot retries. The shipped tree is intact on this
  /// path, so the boot fails WITHOUT clearing it. Both booted-branch
  /// paths use this — the intact-tree early return used to skip it,
  /// so a backup left behind by a failed restore could never be
  /// retried.
  private func restorePendingUserRootBackup(completion: @escaping (Result<Void, Error>) -> Void) -> Bool {
    do {
      try RootfsManager.restoreLatestUserRootBackup()
      return true
    } catch let caught {
      // NOTE: the binding must NOT be named `error` — a bare `catch`
      // binds the caught error as `error`, which would shadow this
      // file's `error(_:_:)` helper and break the call below
      // (build 50: "cannot call value of non-function type 'any Error'").
      let message = caught.localizedDescription
      NSLog("ISHRuntime: /root 备份恢复失败：%@", message)
      DispatchQueue.main.async { [weak self] in
        self?.setPhase("error", error: ["code": "ish_rootfs_io", "message": message])
      }
      finish(completion, error("ish_rootfs_io", message))
      return false
    }
  }

  private func performBoot(completion: @escaping (Result<Void, Error>) -> Void) {
    // (Retired 2026-11-15: the didResetWhileBooted refusal is gone.
    // Reset is now synchronous and self-healing; the next boot just
    // reinstalls the rootfs from the bundled zip. See
    // ISHKernel.resetRootfsWhileBooted.)
    if kernel.isBooted {
      // (Build 40) The old build-39 path deleted the broken tree and
      // asked for an app restart — but tapping the app icon does not
      // kill the process, so the kernel stayed booted, the files
      // stayed gone, and the restart error fired forever (build 39
      // device test 18:42: "重开也没有用"). The kernel reads guest
      // files on demand, so restore the missing files in place and
      // keep running: the next shell spawn then succeeds, no restart
      // needed. Only if the restore itself fails — or meta.db itself
      // was replaced (T-4, cold restart below) — do we fall back to
      // the restart error.
      // (H-3) The critical files alone are not enough: a missing
      // meta.db makes every bind-mount registration fail
      // (sqlite3_open has no CREATE), so the tree must go through
      // restoreMissingFiles() below instead of reporting running
      // with a dead workspace.
      if RootfsManager.criticalFilesPresent()
        && FileManager.default.fileExists(atPath: RootfsManager.metaDBURL.path) {
        // (Build 44) The host workspace must be created here too:
        // create the directory and bind-mount it, or the terminal
        // layer rejects the terminal with "working-directory:
        // directory does not exist" (build 43 device test 23:03).
        // (Build 45) Fail loudly if the directory still cannot be
        // created, instead of letting the terminal fail cryptically.
        // (M-7, second gap) This early return used to skip the pending
        // /root backup restore: a backup left behind by a failed
        // restore could then never be retried, because the next boot
        // also lands here and reports running. Restore it first, with
        // the same failure semantics as the restore path below (fail
        // the boot, keep the backup for a retry).
        guard restorePendingUserRootBackup(completion: completion) else { return }
        guard ensureHostWorkspace() else {
          failWorkspaceMissing(completion: completion)
          return
        }
        DispatchQueue.main.async { [weak self] in
          // 上次 stop 超时（stopBlocked）时不要把 running 盖上去：停止失败还没
          // 解决，盖掉就等于悄悄忘掉它；保持 stopBlocked，等一次成功的 stop /
          // restart 再清（第 2 轮审计 #9b）。boot 本身仍成功（内核已在跑）。
          if self?.phase != "stopBlocked" { self?.setPhase("running") }
        }
        finish(completion, nil)
        return
      }
      NSLog("ISHRuntime: 内核已启动但缺关键文件，正在原地补回")
      // (T-4) Whether meta.db itself was replaced: the root mount
      // still holds the deleted old inode, so a replaced database
      // needs a cold restart below. A file-only restore needs none.
      let metaDBRestored: Bool
      do {
        metaDBRestored = try RootfsManager.restoreMissingFiles()
      } catch let restoreError {
        NSLog("ISHRuntime: 原地补回失败：%@，回退到重启提示", restoreError.localizedDescription)
        kernel.stopGuest()
        try? RootfsManager.clearBrokenInstallForRestart()
        let message = "Linux 沙箱损坏已清除，请重启 App 完成重装"
        DispatchQueue.main.async { [weak self] in
          self?.setPhase("error", error: ["code": "ish_rootfs_broken_restart_app", "message": message])
        }
        finish(completion, error("ish_rootfs_broken_restart_app", message))
        return
      }
      // (M-7) The kernel is still booted after a reset-while-booted
      // (_isBooted is never cleared), so this branch — not
      // ensureInstalled — is the next boot after a reset. Restore the
      // /root backup here too (see restorePendingUserRootBackup: on
      // failure the shipped tree is intact, so the boot fails WITHOUT
      // clearing it — the backup is kept and a boot retry re-attempts
      // the restore).
      guard restorePendingUserRootBackup(completion: completion) else { return }
      // (T-4) meta.db was replaced under the running kernel: the root
      // mount's sqlite connection still points at the deleted old
      // inode (fake_db_init opens once per mount; there is no
      // in-process re-open — bootWithRootPath: no-ops once _isBooted
      // and stopGuest only kills pid >= 2). Stop the guest so nothing
      // keeps writing the stale database, and fail the boot asking
      // for an App restart: the relaunch tears the kernel down and
      // re-mounts on the new database. The restored tree is kept (NOT
      // cleared like the restore-failure path above), so the next
      // launch boots on it instead of reinstalling.
      if metaDBRestored {
        kernel.stopGuest()
        let message = "Linux 沙箱数据库已恢复，需重启 App 完成冷重启"
        NSLog("ISHRuntime: meta.db 已补回，需重启 App 冷重启 guest")
        DispatchQueue.main.async { [weak self] in
          self?.setPhase("error", error: ["code": "ish_restart_app_meta_db", "message": message])
          self?.log("boot 失败：\(message)")
        }
        finish(completion, error("ish_restart_app_meta_db", message))
        return
      }
      // (Build 44) Same for the host workspace: create the directory
      // and bind-mount it (see above).
      // (Build 45) Fail loudly if the directory still cannot be created.
      guard ensureHostWorkspace() else {
        failWorkspaceMissing(completion: completion)
        return
      }
      DispatchQueue.main.async { [weak self] in self?.setPhase("running") }
      finish(completion, nil)
      return
    }

    DispatchQueue.main.async { [weak self] in self?.setPhase("installing") }
    do {
      let installed = try RootfsManager.ensureInstalled { [weak self] fraction in
        self?.log("rootfs 安装进度 \(Int(fraction * 100))%")
      }
      DispatchQueue.main.async { [weak self] in
        self?.log(installed == .alreadyInstalled ? "rootfs 已安装（同哈希幂等）" : "rootfs 已安装")
      }
    } catch let err as RootfsError {
      let code: String
      switch err {
      case .upgradeRequiresReset: code = "ish_rootfs_upgrade_requires_reset"
      case .missingZip: code = "ish_rootfs_missing"
      case .corruptZip: code = "ish_rootfs_corrupt"
      case .ioError: code = "ish_rootfs_io"
      case .kernelBooted: code = "ish_rootfs_kernel_booted"
      }
      let message = err.localizedDescription
      DispatchQueue.main.async { [weak self] in
        self?.setPhase("error", error: ["code": code, "message": message])
        self?.log("rootfs 安装失败：\(message)")
      }
      finish(completion, error(code, message))
      return
    } catch {
      let message = error.localizedDescription
      DispatchQueue.main.async { [weak self] in
        self?.setPhase("error", error: ["code": "ish_rootfs_failed", "message": message])
      }
      finish(completion, self.error("ish_rootfs_failed", message))
      return
    }

    // Install the crash handler BEFORE boot (bootWithRootPath:
    // refuses with -3 if the handler is not installed). The handler
    // chains the previously installed one via g_prev — so if the host
    // app installs its own signal handlers, install them before
    // calling boot() (see the STARTUP ORDER note at the top).
    if ish_crash_handler_install() != 0 {
      let message = "iSH 信号 handler 安装失败"
      DispatchQueue.main.async { [weak self] in
        self?.setPhase("error", error: ["code": "ish_crash_handler_failed", "message": message])
      }
      finish(completion, error("ish_crash_handler_failed", message))
      return
    }

    DispatchQueue.main.async { [weak self] in self?.setPhase("booting") }
    let rc = kernel.boot(withRootPath: RootfsManager.rootfsURL.path)
    guard rc == 0 else {
      let (code, message): (String, String) = switch rc {
      case -1: ("ish_boot_no_data", "rootfs 缺失 data/，无法 boot")
      case -2: ("ish_boot_timeout", "PID 1 supervisor 启动超时（30s）")
      case -3: ("ish_boot_crash_handler_missing", "iSH 信号 handler 未安装")
      case -100: ("ish_boot_reset_flag", "rootfs 已重置，需重启 App")
      default: ("ish_boot_failed", "iSH boot 失败（rc=\(rc)）")
      }
      DispatchQueue.main.async { [weak self] in
        self?.setPhase("error", error: ["code": code, "message": message])
        self?.log("boot 失败：\(message)")
      }
      finish(completion, error(code, message))
      return
    }

    // Share the DSH workspace into the guest at /home/workspace
    // (design §2.6; idempotent — safe to call again after boot).
    // (Build 45) Fail loudly if the directory still cannot be created.
    guard ensureHostWorkspace() else {
      failWorkspaceMissing(completion: completion)
      return
    }

    DispatchQueue.main.async { [weak self] in
      self?.setPhase("running")
      self?.log("iSH 已 boot（PID 1 supervisor 已挂起）")
    }
    finish(completion, nil)
  }

  // MARK: - Stop / restart

  /// Stop the guest (SIGTERM then SIGKILL to pid >= 2) and wait up to
  /// 5 s for the process count to drop to 1 (only PID 1). Returns true
  /// when the guest is stopped, false on timeout (phase stopBlocked).
  /// Must be called from a background queue (it sleeps).
  private func stopGuestAndWait() -> Bool {
    kernel.stopGuest()
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
      var count: Int32 = 0
      if kernel.getGuestProcessCount(&count, anonBytes: nil) == 1 { return true }
      Thread.sleep(forTimeInterval: 0.1)
    }
    var count: Int32 = 0
    return kernel.getGuestProcessCount(&count, anonBytes: nil) == 1
  }

  private func performStop(completion: @escaping (Result<Void, Error>) -> Void) {
    guard kernel.isBooted else {
      // 已停（或从未启动）：成功返回，但把 phase 里残留的旧 error 归一掉——
      // 上次 boot 失败留下的 "error" 不应一直挂在 UI 上（第 2 轮审计 #9a）。
      // 只动 "error"，未装/已装等状态不动；读 phase 在主队列做（phase 归主队列所有）。
      DispatchQueue.main.async { [weak self] in
        if self?.phase == "error" { self?.setPhase("stopped") }
      }
      finish(completion, nil) // Already stopped (or never booted).
      return
    }
    DispatchQueue.main.async { [weak self] in self?.setPhase("stopping") }
    if stopGuestAndWait() {
      DispatchQueue.main.async { [weak self] in
        self?.setPhase("stopped")
        self?.log("Guest 已 stop（仅剩 PID 1），可再次 boot")
      }
      finish(completion, nil)
    } else {
      let message = "stop 超时：5s 后 Guest 仍有残留进程"
      DispatchQueue.main.async { [weak self] in
        self?.setPhase("stopBlocked", error: ["code": "ish_stop_blocked", "message": message])
        self?.log(message)
      }
      finish(completion, error("ish_stop_blocked", message))
    }
  }

  private func performRestart(completion: @escaping (Result<Void, Error>) -> Void) {
    guard kernel.isBooted else {
      // Not booted: restart is just a boot.
      performBoot(completion: completion)
      return
    }
    DispatchQueue.main.async { [weak self] in self?.setPhase("stopping") }
    if stopGuestAndWait() {
      // The kernel stays booted (PID 1 never exits); a stopped guest
      // is ready to run again immediately — no relaunch needed. This
      // is the core difference from a terminal "exited" semantic.
      DispatchQueue.main.async { [weak self] in
        self?.setPhase("running")
        self?.log("Guest 已 restart（stop 后内核仍在，可直接跑命令）")
      }
      finish(completion, nil)
    } else {
      let message = "restart 失败：stop 超时，Guest 仍有残留进程"
      DispatchQueue.main.async { [weak self] in
        self?.setPhase("stopBlocked", error: ["code": "ish_stop_blocked", "message": message])
      }
      finish(completion, error("ish_stop_blocked", message))
    }
  }

  // MARK: - Reset

  private func performReset(keepUserData: Bool, completion: @escaping (Result<Void, Error>) -> Void) {
    if kernel.isBooted {
      // Booted kernel: back up Guest /root first when asked, then the
      // reset-while-booted path (stops the guest, deletes the rootfs
      // synchronously; the next boot reinstalls it from the bundled
      // zip). No relaunch required — reset is self-healing now
      // (retired the didResetWhileBooted flag, 2026-11-15).
      // (M-7) The backup is restored by the next boot (see
      // RootfsManager.restoreLatestUserRootBackup).
      // (第 6 轮审计 I-06) keepUserData 时备份失败必须拒绝重置，不能只记
      // 日志就继续删——备份失败最常见的原因就是磁盘满，而用户想重置腾
      // 空间时恰恰最可能磁盘满；继续删等于静默丢 /root。
      if keepUserData {
        do {
          try backupUserRootIfNeeded()
        } catch {
          let message = "备份 Guest /root 失败，未重置：\(error.localizedDescription)"
          DispatchQueue.main.async { [weak self] in
            self?.setPhase("error", error: ["code": "ish_reset_failed", "message": message])
            self?.log("reset：\(message)")
          }
          finish(completion, self.error("ish_reset_failed", message))
          return
        }
      }
      kernel.resetRootfsWhileBooted()
      // (第 2 轮审计 #9c) resetRootfsWhileBooted 是 void、无返回值：内核仍挂着
      // rootfs 时删除可能失败（ObjC 侧会尽力改名兜底），这里用 isInstalled 再验
      // 一次——还装着就说明重置没生效，报 error 而不是无条件报 notInstalled
      //（否则下次 boot 会误以为已重装，看到残破树）。
      if RootfsManager.isInstalled {
        let message = "rootfs 重置未生效：旧文件仍在，请重试或重启 App。"
        DispatchQueue.main.async { [weak self] in
          self?.setPhase("error", error: ["code": "ish_reset_failed", "message": message])
          self?.log("reset：\(message)")
        }
        finish(completion, error("ish_reset_failed", message))
        return
      }
      let message = "rootfs 已重置，下次启动时将从内置包重装。"
      DispatchQueue.main.async { [weak self] in
        self?.setPhase("notInstalled")
        self?.log("reset：\(message)")
      }
      finish(completion, nil)
      return
    }
    do {
      // (M-7) The unbooted branch used to delete /root without any
      // backup — keepUserData never reached RootfsManager.reset().
      // Back up first; the next boot restores it.
      // (第 6 轮 I-06) 备份失败直接抛，本分支的 catch 报 ish_reset_failed，
      // 不继续删。
      if keepUserData { try backupUserRootIfNeeded() }
      try RootfsManager.reset()
      DispatchQueue.main.async { [weak self] in
        self?.setPhase("notInstalled")
        self?.log("rootfs 已删除（下次 boot 重新安装）")
      }
      finish(completion, nil)
    } catch {
      let message = error.localizedDescription
      DispatchQueue.main.async { [weak self] in
        self?.setPhase("error", error: ["code": "ish_reset_failed", "message": message])
      }
      finish(completion, self.error("ish_reset_failed", message))
    }
  }

  /// Back up Guest /root when asked (M-7); throws on failure — the
  /// caller must refuse the reset instead of deleting /root without
  /// a backup (第 6 轮审计 I-06：以前失败只记日志、重置照常删，静默丢数据）。
  /// The backup is restored by the next boot
  /// (see RootfsManager.restoreLatestUserRootBackup).
  private func backupUserRootIfNeeded() throws {
    if let backup = try RootfsManager.backupUserRoot() {
      DispatchQueue.main.async { [weak self] in
        self?.log("Guest /root 已备份到 \(backup.lastPathComponent)")
      }
    }
  }
}
