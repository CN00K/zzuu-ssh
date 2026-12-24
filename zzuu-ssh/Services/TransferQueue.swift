//  zzuu-ssh — SFTP 传输队列（v2 F3）
//
//  只放内存里，不持久化：App 重启后任务不恢复（进行中的传输也会随进程结束而中断）。
//  一次跑 2 个并发，其余排队；速度按最近 3 秒滑动窗口算。
//
//  契约（与 Citadel 迁移对齐）：调用 SFTPClient 带 progress 回调的变体
//      download(remotePath:to:progress:) / upload(localURL:to:progress:)
//  其中 progress 是 (Int64, Int64) -> Void（已传字节，总字节；总字节未知时传 -1）。
//  注意：本机无 Swift 工具链，未编译过；如果迁移工人给的变体签名与这里用的
//  不一致，v3 CI 编译时以迁移工人的实际签名为准改这里，不要改 SFTPClient。
//  取消：取消队列侧的 Task，取消信号会传进 SFTPClient 的传输循环
//  （每块查一次取消），循环停下、抛 CancellationError；远端半成品由
//  SFTPClient 的失败清理删掉。取消后不要立刻重开同任务——旧代收尾前
//  新代不开（见 cancel / pump，第 2 轮审计 #4、#6）。

import Foundation

// MARK: - 任务模型

enum TransferDirection: String {
    case download = "下载"
    case upload = "上传"
}

enum TransferStatus: Equatable {
    case queued    // 排队中
    case running   // 进行中
    case done      // 已完成
    case failed(String)  // 失败（带原因）
    case cancelled // 已取消
}

struct TransferTask: Identifiable {
    let id = UUID()
    let direction: TransferDirection
    let fileName: String
    let remotePath: String
    /// 下载：目标本地 URL；上传：源本地 URL。
    let localURL: URL

    var status: TransferStatus = .queued
    /// 已传字节。
    var transferredBytes: Int64 = 0
    /// 总字节；-1 表示未知（服务器没给大小）。
    var totalBytes: Int64 = -1
    /// 最近 3 秒滑动窗口算出的速度（字节/秒），0 表示还没算出来。
    var speedBytesPerSecond: Double = 0
    /// 速度采样：(时间, 累计已传字节)，只保留最近 3 秒。
    var samples: [(date: Date, bytes: Int64)] = []

    /// 0...1；总字节未知时为 nil（进度条走不确定样式）。
    var progress: Double? {
        guard totalBytes > 0 else { return nil }
        return min(1, Double(transferredBytes) / Double(totalBytes))
    }

    /// 剩余时间（秒）；速度为 0 或总字节未知时为 nil，UI 显示“计算中”。
    var estimatedRemainingSeconds: Double? {
        guard totalBytes > 0, speedBytesPerSecond > 0 else { return nil }
        let remaining = Double(totalBytes - transferredBytes)
        guard remaining > 0 else { return 0 }
        return remaining / speedBytesPerSecond
    }

    var isActive: Bool {
        status == .queued || status == .running
    }
}

// MARK: - 队列

/// SFTP 传输队列：@Observable + @MainActor，UI 直接读状态。
/// 最大并发 2；任务只放内存，不持久化。
@Observable
@MainActor
final class TransferQueue {

    static let maxConcurrentTransfers = 2

    /// 是否允许重试失败/已取消的任务（第 13 轮 M01）：直传队列关掉。
    /// 直传的 runTransfer 会在两段之间把共享的 queue.sftpClient 从源切到
    /// 目标、结束时还关掉目标 client，而 retry 只改任务状态、不记 client——
    /// 直传失败后重试旧任务会读错 client（下载段可能静默取回另一台服务器
    /// 的文件，上传段撞上已关的 client 与已被 defer 删掉的临时文件）。
    /// 直传失败的正确重试是重新发起一笔直传。浏览器队列与 mini 面板队列
    /// 是单服务器的，重试仍有意义，默认开着，只有关重试的是直传队列。
    /// 注意：开关只决定按钮画不画，不动 retry() 本身（R2 的取消→重试
    /// 序列化不能动）；retry 的唯一调用方就是队列页的“重试”按钮。
    let allowsRetry: Bool

    init(allowsRetry: Bool = true) {
        self.allowsRetry = allowsRetry
    }

    /// 全部任务（新任务追加到末尾，按入队顺序跑）。
    private(set) var tasks: [TransferTask] = []

    /// 由 SFTPBrowserView 在 openSFTP 成功后设置；连接关闭后置 nil。
    /// 注意：这里故意不用 weak——@Observable 类里的 weak 存储属性在部分 Swift 版本
    /// 编译不过；强引用也没有循环（SFTPClient 不反向持有队列），onDisappear 会置 nil。
    /// SFTPClient 不是 Sendable，队列只在主线程持有它，
    /// 实际传输在后台 Task 里 await 它的方法。
    var sftpClient: SFTPClient?

    /// 已完成的上传数。浏览器用 `.onChange(of: finishedUploadCount)` 监听它来刷新目录。
    /// 注意：不用 onTaskFinished 闭包——闭包在 .task 里赋值时会捕获旧的 View 值，
    /// 里面的 sftp 是 nil，刷新调不起来；计数器是状态，监听它不会有 stale 捕获问题。
    var finishedUploadCount: Int {
        tasks.filter { $0.direction == .upload && $0.status == .done }.count
    }

    /// 运行中的 Task 句柄（id -> Task），取消时用。
    private var runningTasks: [UUID: Task<Void, Never>] = [:]

    // MARK: 派生状态（供工具栏 / 队列页读）

    /// 进行中（含排队中）的任务数。
    var activeCount: Int {
        tasks.filter { $0.isActive }.count
    }

    /// 全部进行中任务的总体进度（0...1）；没有已知总字节的进行中任务时为 nil。
    var overallProgress: Double? {
        let active = tasks.filter { $0.isActive && $0.totalBytes > 0 }
        guard !active.isEmpty else { return nil }
        // 用 Double 累加：服务端谎报接近 Int64.max 的大小时，
        // Int64 累加会溢出 trap，Double 只丢精度不崩。
        let transferred = active.reduce(0.0) { $0 + Double($1.transferredBytes) }
        let total = active.reduce(0.0) { $0 + Double($1.totalBytes) }
        guard total > 0 else { return nil }
        return min(1, transferred / total)
    }

    // MARK: 入队

    /// 下载进队列：本地目标放在临时目录下本任务独占的子目录里（文件名保持原名）。
    /// 同名文件（不同目录 / 不同服务器）同时下载时，共用“临时目录 + 文件名”
    /// 会互相覆盖；每个任务单独一个子目录就撞不上了（第 2 轮审计 #7）。
    /// 子目录名是随机 UUID，不依赖任务 id（任务 id 在 init 里才生成）。
    @discardableResult
    func enqueueDownload(entry: SFTPEntry) -> UUID {
        let localURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(entry.name)
        let task = TransferTask(
            direction: .download,
            fileName: entry.name,
            remotePath: entry.path,
            localURL: localURL,
            // (第 8 轮 L-05) UInt64 → Int64 直接转会 trap（同 SFTPClient）。
            totalBytes: entry.size.map { Int64(clamping: $0) } ?? -1
        )
        tasks.append(task)
        pump()
        return task.id
    }

    /// 上传进队列：localURL 是待上传的本地文件，remotePath 是远端目标完整路径。
    @discardableResult
    func enqueueUpload(localURL: URL, remotePath: String) -> UUID {
        var total: Int64 = -1
        if let size = try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber {
            total = size.int64Value
        }
        let task = TransferTask(
            direction: .upload,
            fileName: localURL.lastPathComponent,
            remotePath: remotePath,
            localURL: localURL,
            totalBytes: total
        )
        tasks.append(task)
        pump()
        return task.id
    }

    // MARK: 取消 / 重试 / 清理

    /// 取消任务：排队中的直接标取消；进行中的取消其 Task。
    /// 注意：底层 SFTP 请求没有取消接口，取消只是不再等结果（见文件头注释）。
    /// 关键：取消后不要立刻从 runningTasks 里删——旧代传输还在收尾，
    /// 它的完成回调要跑完才算结束；删早了，重试会立刻开新代，两代同跑、
    /// 旧代的完成回调会把新代的状态改乱（第 2 轮审计 #4）。
    /// 旧代收尾时 runTransfer 末尾会自己删 + pump，排队的重试那时才启动。
    func cancel(id: UUID) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        switch tasks[index].status {
        case .queued:
            tasks[index].status = .cancelled
        case .running:
            runningTasks[id]?.cancel()
            // runTransfer 的 defer / catch 里会把状态标成 .cancelled 并 pump；
            // 这里先标上，UI 立刻有反馈。
            tasks[index].status = .cancelled
        default:
            break
        }
    }

    /// 失败 / 已取消的任务重试：清进度、回排队、重新 pump。
    func retry(id: UUID) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        switch tasks[index].status {
        case .failed, .cancelled:
            tasks[index].status = .queued
            tasks[index].transferredBytes = 0
            tasks[index].speedBytesPerSecond = 0
            tasks[index].samples = []
            pump()
        default:
            break
        }
    }

    /// 清掉已完成 / 已失败 / 已取消的任务（进行中的不动）。
    /// (第 12 轮 R12-N02) 顺手清掉这些任务的临时文件：以前只删任务结构，
    /// 批量下载完的文件永久留在 tmp UUID 子目录里，“清除已完成”名不副实。
    /// 只删落在临时目录里的 localURL——uploadLocalFile（Documents 里的源文件）
    /// 是直接进队列的，删了等于删用户文件；直传中转文件已有自己的 defer，
    /// 这里重复删只是 try? 无害。父目录只在它是 tmp 下的子目录且已空时才删。
    func clearFinished() {
        let tmp = FileManager.default.temporaryDirectory
        for task in tasks where !task.isActive {
            guard task.localURL.path.hasPrefix(tmp.path + "/") else { continue }
            try? FileManager.default.removeItem(at: task.localURL)
            let parent = task.localURL.deletingLastPathComponent()
            if parent != tmp,
               (try? FileManager.default.contentsOfDirectory(atPath: parent.path))?.isEmpty == true {
                try? FileManager.default.removeItem(at: parent)
            }
        }
        tasks.removeAll { !$0.isActive }
    }

    // MARK: 调度

    /// 有空闲并发位就启动排在最前面的排队任务。
    private func pump() {
        let runningCount = tasks.filter { $0.status == .running }.count
        guard runningCount < Self.maxConcurrentTransfers else { return }
        // 只启动“没有在跑代次”的排队任务：刚取消的任务旧代还在收尾时跳过它，
        // 等旧代结束（runTransfer 末尾的 pump）再启动重试，避免两代同跑、
        // 旧代完成回调改乱新代状态（第 2 轮审计 #4）。其他任务不受影响。
        guard let next = tasks.first(where: { $0.status == .queued && runningTasks[$0.id] == nil }) else { return }
        start(next)
        // 刚启动了一个，递归看还能不能再启动一个（最多 2 个）。
        pump()
    }

    private func start(_ task: TransferTask) {
        // 双重保险：同一 id 已有在跑的代次时不开新代（pump 已过滤，这里防直接调用）。
        guard runningTasks[task.id] == nil else { return }
        guard let index = tasks.firstIndex(where: { $0.id == task.id }) else { return }
        tasks[index].status = .running
        // Task.detached：传输本身在后台跑，不占主线程；
        // runTransfer 是 @MainActor 方法，await 时会切回主线程只做状态更新。
        let work = Task.detached { [weak self] in
            guard let self else { return }
            await self.runTransfer(id: task.id)
        }
        runningTasks[task.id] = work
    }

    /// 跑一个任务：调 SFTPClient 带 progress 的变体，结束时更新状态并 pump 下一个。
    private func runTransfer(id: UUID) async {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        let task = tasks[index]
        guard let sftp = sftpClient else {
            tasks[index].status = .failed("SFTP 连接已关闭")
            runningTasks.removeValue(forKey: id)
            pump()
            return
        }
        do {
            switch task.direction {
            case .download:
                // 契约签名：download(remotePath:to:progress:)，progress (Int64, Int64) -> Void。
                try await sftp.download(
                    remotePath: task.remotePath,
                    to: task.localURL,
                    progress: makeProgressHandler(for: id)
                )
            case .upload:
                // 契约签名：upload(localURL:to:progress:)，progress (Int64, Int64) -> Void。
                try await sftp.upload(
                    localURL: task.localURL,
                    to: task.remotePath,
                    progress: makeProgressHandler(for: id)
                )
            }
            // 取消后 SFTP 调用可能仍正常返回：以任务当前状态为准，不把已取消的标成完成。
            if let current = tasks.firstIndex(where: { $0.id == id }),
               tasks[current].status == .running {
                tasks[current].status = .done
                tasks[current].transferredBytes = tasks[current].totalBytes > 0
                    ? tasks[current].totalBytes : tasks[current].transferredBytes
                tasks[current].speedBytesPerSecond = 0
            }
        } catch is CancellationError {
            if let current = tasks.firstIndex(where: { $0.id == id }),
               tasks[current].status == .running {
                tasks[current].status = .cancelled
            }
        } catch {
            if let current = tasks.firstIndex(where: { $0.id == id }),
               tasks[current].status == .running {
                tasks[current].status = .failed(error.localizedDescription)
            }
        }
        runningTasks.removeValue(forKey: id)
        pump()
    }

    // MARK: 进度

    /// 给 SFTPClient progress 回调用的 handler。
    /// nonisolated：progress 回调在 SFTP 的后台传输 Task 里触发，
    /// 不能直接碰 @MainActor 的队列状态，所以这里只包一层 Task 切回主线程。
    nonisolated func makeProgressHandler(for id: UUID) -> (Int64, Int64) -> Void {
        { [weak self] sent, total in
            Task { @MainActor in
                self?.recordProgress(id: id, sent: sent, total: total)
            }
        }
    }

    /// 更新一个任务的已传字节 / 总字节，并按最近 3 秒滑动窗口重算速度。
    func recordProgress(id: UUID, sent: Int64, total: Int64) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        guard tasks[index].status == .running else { return }
        tasks[index].transferredBytes = sent
        if total >= 0 {
            tasks[index].totalBytes = total
        }
        // 滑动窗口：追加采样，丢掉 3 秒以前的。
        let now = Date()
        tasks[index].samples.append((date: now, bytes: sent))
        tasks[index].samples.removeAll { now.timeIntervalSince($0.date) > 3 }
        // 窗口内有足够时间跨度才重算速度，否则保留上一次的速度。
        if let first = tasks[index].samples.first,
           let last = tasks[index].samples.last {
            let elapsed = last.date.timeIntervalSince(first.date)
            if elapsed >= 0.5 {
                let delta = last.bytes - first.bytes
                if delta >= 0 {
                    tasks[index].speedBytesPerSecond = Double(delta) / elapsed
                }
            }
        }
    }
}

// MARK: - 显示用的格式化

enum TransferFormatting {

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter
    }()

    static func bytes(_ count: Int64) -> String {
        byteFormatter.string(fromByteCount: count)
    }

    /// 速度：字节/秒 → “1.2 MB/s”。
    static func speed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return "计算中" }
        // Int64(Double) 超范围会 trap，先夹到安全范围。
        let clamped = Int64(min(bytesPerSecond, 9_000_000_000_000_000_000))
        return byteFormatter.string(fromByteCount: clamped) + "/s"
    }

    /// 剩余时间：秒 → “12 秒” / “3 分 20 秒” / “1 小时 5 分”；nil 显示“计算中”。
    static func remainingTime(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite else { return "计算中" }
        let total = Int(min(max(seconds.rounded(), 0), 9_000_000_000_000_000))
        if total < 60 { return "\(total) 秒" }
        if total < 3600 { return "\(total / 60) 分 \(total % 60) 秒" }
        return "\(total / 3600) 小时 \((total % 3600) / 60) 分"
    }

    static func statusText(_ status: TransferStatus) -> String {
        switch status {
        case .queued: return "排队中"
        case .running: return "进行中"
        case .done: return "已完成"
        case .failed(let reason): return "失败：\(reason)"
        case .cancelled: return "已取消"
        }
    }
}
