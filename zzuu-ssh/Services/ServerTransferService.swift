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
    let queue = TransferQueue()

    /// 最近一次失败的原因（成功时为 nil）；调用方用 .onChange 监听后弹提示。
    var lastError: String?

    /// 正在直传的文件名（没有进行中的直传时为 nil），供调用方显示状态。
    var currentFileName: String?

    /// 是否有进行中的直传（含排队中）。
    var hasActiveTransfer: Bool {
        queue.activeCount > 0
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
        // 中转临时文件：与 TransferQueue.enqueueDownload 用的路径一致
        //（临时目录 + 文件名），下载段写它，上传段读它。
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(entry.name)
        // 传完（成功/失败/取消）都清理临时文件，不留垃圾。
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            currentFileName = nil
        }

        // 第一段：源服务器 → 手机临时文件。
        queue.sftpClient = sourceClient
        let downloadID = queue.enqueueDownload(entry: entry)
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
    private func waitForTask(id: UUID) async -> TransferStatus? {
        while true {
            try? await Task.sleep(nanoseconds: 500_000_000)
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
