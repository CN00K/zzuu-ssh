//  zzuu-ssh — SFTP 传输队列页（v2 F3）
//
//  列出 TransferQueue 里的任务：进度条、速度、剩余时间、取消/重试按钮。
//  只读队列状态，不直接碰 SFTP；所有操作都走 TransferQueue。

import SwiftUI

struct TransferQueueView: View {
    /// 调用方（SFTPBrowserView）持有的同一个队列实例。
    var queue: TransferQueue

    var body: some View {
        NavigationStack {
            Group {
                if queue.tasks.isEmpty {
                    emptyState
                } else {
                    List {
                        ForEach(queue.tasks) { task in
                            TransferTaskRow(task: task, queue: queue)
                                .listRowSeparator(.hidden)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .mistBackground()
            .navigationTitle("传输队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("清除已完成") { queue.clearFinished() }
                        .disabled(!queue.tasks.contains { !$0.isActive })
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("没有传输任务")
                .font(.headline)
            Text("从文件列表批量下载，或上传文件，任务会出现在这里")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 任务行

private struct TransferTaskRow: View {
    let task: TransferTask
    let queue: TransferQueue

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: task.direction == .download
                      ? "arrow.down.to.line" : "arrow.up.from.line")
                    .foregroundStyle(Color.mistAccent)
                Text(task.fileName)
                    .font(.body)
                    .lineLimit(1)
                Spacer()
                statusBadge
            }

            // 总字节未知时用不确定样式的进度条（iOS 17：ProgressView() 无 value 即不确定）。
            if let progress = task.progress {
                ProgressView(value: progress)
                    .tint(Color.mistAccent)
            } else if task.status == .running {
                ProgressView()
                    .tint(Color.mistAccent)
            }

            HStack(spacing: 8) {
                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                actionButtons
            }
        }
        .padding(.vertical, 4)
    }

    /// “已传 / 总量 · 速度 · 剩余时间”；按状态裁剪。
    private var detailText: String {
        switch task.status {
        case .done:
            if task.totalBytes > 0 {
                return TransferFormatting.bytes(task.totalBytes)
            }
            return "已完成"
        case .failed, .cancelled:
            return TransferFormatting.statusText(task.status)
        case .queued:
            return "排队中"
        case .running:
            let transferred = TransferFormatting.bytes(task.transferredBytes)
            let total = task.totalBytes > 0
                ? TransferFormatting.bytes(task.totalBytes) : "未知大小"
            return "\(transferred) / \(total) · "
                + TransferFormatting.speed(task.speedBytesPerSecond)
                + " · 剩余 " + TransferFormatting.remainingTime(task.estimatedRemainingSeconds)
        }
    }

    private var statusBadge: some View {
        let text: String
        let color: Color
        switch task.status {
        case .queued:
            text = "排队中"; color = .secondary
        case .running:
            text = "进行中"; color = .mistAccent
        case .done:
            text = "已完成"; color = .mistSuccess
        case .failed:
            text = "失败"; color = .mistDanger
        case .cancelled:
            text = "已取消"; color = .secondary
        }
        return Text(text)
            .font(.caption)
            .fontWeight(.semibold)
            .foregroundStyle(color)
    }

    /// 进行中/排队中给“取消”，失败/已取消给“重试”。
    @ViewBuilder
    private var actionButtons: some View {
        switch task.status {
        case .queued, .running:
            Button("取消") { queue.cancel(id: task.id) }
                .font(.caption)
                .buttonStyle(.bordered)
        case .failed, .cancelled:
            // (第 13 轮 M01) 直传队列不画“重试”按钮：重试旧任务会读错 client
            //（见 TransferQueue.allowsRetry）；直传失败请重新发起一笔直传。
            // 浏览器队列与 mini 面板队列仍可重试。
            if queue.allowsRetry {
                Button("重试") { queue.retry(id: task.id) }
                    .font(.caption)
                    .buttonStyle(.borderedProminent)
                    .tint(.mistAccent)
                    .foregroundStyle(Color.mistOnAccent)  // 鼠尾草底配对字：浅色纸白字、深色深墨字
            }
        case .done:
            EmptyView()
        }
    }
}
