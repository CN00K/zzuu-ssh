//  zzuu-ssh — 服务器间直传（v3）
//
//  A 服务器的文件直接传到 B 服务器，手机当中转：
//  源 SFTP 下载到临时文件 → 目标 SFTP 上传 → 传完清理临时文件。
//  两段都走 TransferQueue 的任务（进度/速度/取消/重试都在队列页看，
//  与普通上传/下载同一套 UI），不另起进度界面。
//
//  线程：@MainActor；传输本身在后台 Task 里跑（SFTPClient 的方法内部
//  已是 Task.detached），主线程只做状态更新。一次只跑一笔直传。
//
//  注意：
//  - 源 client 由调用方（SFTPBrowserView）传入并持有，本服务不 close 它；
//    目标 client 是本服务新开的，传完（成功/失败/取消）都 close。
//  - 调用方在用户离开 SFTP 页时会关源 client（v2 行为），那时进行中的
//    直传会失败并报错——直传期间请保持 SFTP 页打开（确认弹窗里已提示）。
//  - 目标服务器的主机指纹若未信任过，openSFTP 会抛错，错误原样进
//    lastError，调用方弹提示；用户需先在目标服务器的 SFTP 页信任一次。
//  - 本机无 Swift 工具链，未编译过；API 拿不准处已留注释，v3 CI 编译时核对。

import Foundation

/// 服务器间直传服务：@Observable + @MainActor，调用方（SFTPBrowserView）持有。
@Observable
@MainActor
final class ServerTransferService {

    /// “大文件”阈值：达到这个大小，直传前调用方必须先弹大小确认。
    static let largeFileThreshold: Int64 = 10 * 1024 * 1024

    /// 复用 v2 传输队列：下载段与上传段各是一条队列任务，进度在队列页看。
    /// (第 13 轮 M01) 直传队列不允许重试：见 TransferQueue.allowsRetry。
    let queue = TransferQueue(allowsRetry: false)

    /// 最近一次失败的原因（成功时为 nil）；调用方用 .onChange 监听后弹提示。
    var lastError: String?

    /// 正在直传的文件名（没有进行中的直传时为 nil），供调用方显示状态。
    var currentFileName: String?

    /// 是否有进行中的直传（含排队中）。
    /// (第 12 轮 R12-N01) 只读 queue.activeCount 是不够的：startTransfer
    /// 起 Task 后、任务尚未 enqueue 之前，以及两段之间（下载已 done、
    /// 上传未入队，正在 openSFTP 目标服务器）activeCount 都是 0，
    /// 第二笔直传能挤进来，两笔共用一个 queue.sftpClient，上传段可能
    /// 发往错误的目标服务器。所以再加一个同步置位的在途标记：
    /// startTransfer 里同步置 true，runTransfer 的 defer 里清 false。
    private var transferInFlight = false

    var hasActiveTransfer: Bool {
        transferInFlight || queue.activeCount > 0
    }

    /// 开始一笔直传（异步跑，立即返回；进度看 queue，失败看 lastError）。
    /// 调用方须先确认过文件大小（大文件弹过确认框）再调。
    /// - Parameters:
    ///   - entry: 源服务器上的文件条目（只支持文件，不支持目录）。
    ///   - sourceClient: 已打开的源服务器 SFTPClient（调用方持有，不 close）。
    ///   - targetServer: 目标服务器（会新开一条 SFTP 连接）。
    ///   - targetPath: 目标目录（绝对路径，如 "/" 或 "/home/user"）。
    func startTransfer(
        entry: SFTPEntry,
        sourceClient: SFTPClient,
        targetServer: Server,
        targetPath: String
    ) {
        guard !hasActiveTransfer else {
            lastError = "已有直传在进行中，请等它完成再传下一个"
            return
        }
        lastError = nil
        currentFileName = entry.name
        // (第 12 轮 R12-N01) 同步置位再起 Task：Task 是异步跑的，置位晚了
        // 就盖不住“起 Task 后、enqueue 之前”的空窗。
        transferInFlight = true
        Task {
            await runTransfer(
                entry: entry,
                sourceClient: sourceClient,
                targetServer: targetServer,
                targetPath: targetPath
            )
        }
    }

    // MARK: - 两段传输

    private func runTransfer(
        entry: SFTPEntry,
        sourceClient: SFTPClient,
        targetServer: Server,
        targetPath: String
    ) async {
        // (第 12 轮 R12-N01) 函数入口就登记清标记：任何 return 路径
        //（含下面取 tempURL 失败的那条，它在旧 defer 登记之前）都清掉，
        // 否则一次失败会把直传永久锁死。
        // (第 13 轮 N03) currentFileName 也并进来：以前它只在下面的临时文件
        // defer 里清，取 tempURL 失败的那条早退够不到，此后一直是上一笔
        // 直传的文件名，直到下一笔覆盖。两个 defer 的登记顺序不动（后进先出，
        // 入口 defer 最后跑，无依赖关系）。
        defer {
            transferInFlight = false
            currentFileName = nil
        }
        // 中转临时文件：取 enqueueDownload 生成的唯一路径（每个任务单独子目录），
        // 不要自己再拼“临时目录 + 文件名”（同名会撞，第 2 轮审计 #7）。
        let downloadID = queue.enqueueDownload(entry: entry)
        guard let tempURL = queue.tasks.first(where: { $0.id == downloadID })?.localURL else {
            lastError = "无法获取下载临时路径"
            return
        }
        // 传完（成功/失败/取消）都清理临时文件，不留垃圾。
        // 子目录是本任务独占的（UUID），文件删完后目录是空的，一并清掉。
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            try? FileManager.default.removeItem(at: tempURL.deletingLastPathComponent())
        }

        // 第一段：源服务器 → 手机临时文件。
        queue.sftpClient = sourceClient
        guard await waitForTask(id: downloadID) == .done else {
            // 失败/取消的原因已由 waitForTask 写进 lastError。
            return
        }

        // 第二段：手机临时文件 → 目标服务器（新开一条 SFTP 连接）。
        let targetClient: SFTPClient
        do {
            targetClient = try await SSHConnectionManager.shared.openSFTP(server: targetServer)
        } catch {
            lastError = error.localizedDescription
            return
        }
        defer { targetClient.close() }

        queue.sftpClient = targetClient
        let remotePath = joinPath(targetPath, entry.name)
        let uploadID = queue.enqueueUpload(localURL: tempURL, remotePath: remotePath)
        guard await waitForTask(id: uploadID) == .done else {
            return
        }
    }

    /// 轮询等一条队列任务结束（每 0.5 秒看一次状态；取消/失败也返回）。
    /// 返回 .done 表示该段成功；其余情况 lastError 已写好失败原因。
    /// 第 4 轮审计 C-12：加总超时与取消检查。以前 while true 无上限，
    /// 传输卡住（服务器不回包、不断流）就永远等下去，defer 清临时文件
    /// 与 hasActiveTransfer 守卫也永远不恢复。
    /// 超时为兜底上限（1 小时），与文件大小无关；超时后取消队列任务。
    private static let waitTimeoutSeconds: TimeInterval = 3600

    private func waitForTask(id: UUID) async -> TransferStatus? {
        let deadline = Date(timeIntervalSinceNow: Self.waitTimeoutSeconds)
        while true {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled {
                lastError = "传输已取消"
                return .cancelled
            }
            if Date() > deadline {
                queue.cancel(id: id)
                lastError = "传输超时"
                return nil
            }
            guard let task = queue.tasks.first(where: { $0.id == id }) else {
                lastError = "传输任务丢失"
                return nil
            }
            switch task.status {
            case .done:
                return .done
            case .failed(let reason):
                lastError = reason
                return task.status
            case .cancelled:
                lastError = "传输已取消"
                return task.status
            default:
                continue
            }
        }
    }

    private func joinPath(_ base: String, _ name: String) -> String {
        base == "/" ? "/" + name : base + "/" + name
    }
}
