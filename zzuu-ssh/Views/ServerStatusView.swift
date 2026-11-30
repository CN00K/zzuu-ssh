//  zzuu-ssh — 服务器状态展示（v3）+ 发行版徽标 + 服务器卡片（U8）
//
//  ServerStatusView：详情页里的 CPU / 内存 / 磁盘三行进度条。
//  字段为 nil 时显示“未知”，不崩、不猜 0。
//  DistroBadgeView：按 environmentSnapshotJSON 的 os 字段给发行版徽标——
//  内置 SF Symbols 映射 + 文字，不引图片资源；os 未知时不显示、不占位。
//  ServerCardView：U8 卡片式主页的一张卡（实时 CPU/内存/磁盘 + 系统 logo
//  + 国家旗），自带 10 秒轮询，只在卡片可见时跑（.task 起、.onDisappear 停）。

import SwiftUI

// MARK: - 状态三行

struct ServerStatusView: View {
    /// 最新快照；nil = 还没拉到过。
    var status: ServerStatus?
    /// 只有第一次拉取时为 true。
    var isLoading: Bool
    /// 最近一次失败的中文原因；nil = 没有失败。
    var errorMessage: String?

    var body: some View {
        VStack(spacing: 12) {
            if isLoading && status == nil {
                ProgressView("正在读取状态…")
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                StatusMeterRow(
                    title: "CPU",
                    valueText: status?.cpuPercent.map { String(format: "%.0f%%", $0) } ?? "未知",
                    percent: status?.cpuPercent.map { $0 / 100 },
                    tint: .mistAccent
                )
                StatusMeterRow(
                    title: "内存",
                    valueText: memoryText,
                    percent: status?.memoryPercent.map { $0 / 100 },
                    tint: .mistSuccess
                )
                StatusMeterRow(
                    title: "磁盘",
                    valueText: diskText,
                    percent: status?.diskPercentComputed.map { $0 / 100 },
                    tint: .mistWarning
                )
                if let status {
                    Text("更新于 \(Self.timeFormatter.string(from: status.updatedAt))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let errorMessage {
                Text("状态读取失败：\(errorMessage)")
                    .font(.caption)
                    .foregroundStyle(Color.mistDanger)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var memoryText: String {
        guard let used = status?.memoryUsedMB, let total = status?.memoryTotalMB else {
            return "未知"
        }
        return "\(formatMB(used)) / \(formatMB(total))"
    }

    private var diskText: String {
        guard let used = status?.diskUsedGB, let total = status?.diskTotalGB else {
            return "未知"
        }
        return String(format: "%.1f GB / %.1f GB", used, total)
    }

    private func formatMB(_ mb: Double) -> String {
        if mb >= 1024 {
            return String(format: "%.1f GB", mb / 1024)
        }
        return String(format: "%.0f MB", mb)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter
    }()
}

/// 一行进度条：标题 + 数值 + 条。percent 为 nil 时条走 0，但数值写“未知”。
struct StatusMeterRow: View {
    var title: String
    var valueText: String
    /// 0–1；nil = 未知。
    var percent: Double?
    var tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.subheadline)
                Spacer()
                Text(valueText)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: percent ?? 0)
                .tint(percent == nil ? Color.gray.opacity(0.4) : tint)
        }
    }
}

// MARK: - 发行版徽标

/// 发行版徽标：SF Symbol + os 原文。os 为空 / 未知发行版时——
/// os 为空不显示；os 有值但不在映射里时用通用 server.rack + 原文，
/// 保证详情页 / 卡片上总有个可认的标记。
struct DistroBadgeView: View {
    /// environmentSnapshotJSON 里解出的 os，如 "Ubuntu"；nil/空不显示。
    var os: String?

    var body: some View {
        if let os, !os.trimmingCharacters(in: .whitespaces).isEmpty {
            Label(os, systemImage: Self.symbol(for: os))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    /// os（大小写不敏感）→ SF Symbol。v3 CI 核对：单字母 circle 符号
    /// （如 u.circle.fill）在 iOS 17 上均存在；若某个符号缺失，
    /// SF Symbol 会静默不画图标，只剩文字，不崩。
    static func symbol(for os: String) -> String {
        let lower = os.lowercased()
        if lower.contains("ubuntu") { return "u.circle.fill" }
        if lower.contains("debian") { return "d.circle.fill" }
        if lower.contains("centos") { return "c.circle.fill" }
        if lower.contains("alpine") { return "a.circle.fill" }
        if lower.contains("fedora") { return "f.circle.fill" }
        if lower.contains("arch") { return "a.circle.fill" }
        if lower.contains("rocky") || lower.contains("alma") { return "r.circle.fill" }
        if lower.contains("opensuse") || lower.contains("suse") { return "s.circle.fill" }
        if lower.contains("red hat") || lower.contains("rhel") { return "h.circle.fill" }
        if lower.contains("mint") { return "m.circle.fill" }
        return "server.rack"
    }
}

// MARK: - U8 服务器卡片

/// 卡片墙里的一张卡：系统 logo + 国家旗 + 实时 CPU/内存/磁盘迷你条。
/// 点卡片进详情页（onOpenDetail），点“连接”走列表同款 connect(to:)
/// （调用方传进来，本文件不碰会话逻辑）。
/// 性能：每张卡自带一个 ServerStatusService，卡片出现时开始 10 秒轮询、
/// 消失时停掉；默认是列表视图，只有用户切到卡片墙才产生这些连接。
struct ServerCardView: View {
    let server: Server
    var onConnect: () -> Void
    var onOpenDetail: () -> Void

    @State private var statusService = ServerStatusService()

    /// 前台/后台感知（第 9 轮 H-02）：切后台即停轮询，回前台即启；
    /// 与 ContentView 的 M-08 补跑共用同一个 scenePhase 信号，不另起
    /// 新的触发机制。
    @Environment(\.scenePhase) private var scenePhase

    private var snapshot: EnvironmentSnapshot? {
        EnvironmentSnapshot.decode(json: server.environmentSnapshotJSON)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(server.lastKnownReachable ? Color.mistSuccess : Color.gray)
                    .frame(width: 8, height: 8)
                    // 第 5 轮 U-16：卡片状态点补 label，与列表行同一份文案。
                    .accessibilityLabel(server.lastKnownReachable ? "上次连通" : "未知")
                Text(server.displayTitle)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                if let flag = server.flagEmoji {
                    Text(flag)
                }
            }
            Text(server.displayAddress)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            DistroBadgeView(os: snapshot?.os)
            if let location = server.location, !location.isEmpty {
                Text(location)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            // 迷你三行：数值小字 + 细进度条；未知显示“未知”。
            miniRow(
                title: "CPU",
                text: statusService.status?.cpuPercent.map { String(format: "%.0f%%", $0) } ?? "未知",
                percent: statusService.status?.cpuPercent.map { $0 / 100 }
            )
            miniRow(
                title: "内存",
                text: statusService.status?.memoryPercent.map { String(format: "%.0f%%", $0) } ?? "未知",
                percent: statusService.status?.memoryPercent.map { $0 / 100 }
            )
            miniRow(
                title: "磁盘",
                text: statusService.status?.diskPercentComputed.map { String(format: "%.0f%%", $0) } ?? "未知",
                percent: statusService.status?.diskPercentComputed.map { $0 / 100 }
            )
            HStack(spacing: 8) {
                Button("连接", action: onConnect)
                    .buttonStyle(.borderedProminent)
                    .tint(.mistAccent)
                    .controlSize(.small)
                Button("详情", action: onOpenDetail)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Spacer()
            }
        }
        .padding(12)
        .mistGlassCard()
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpenDetail)
        .task {
            // (第 9 轮 H-02) 后台启动时不轮询：BGTask 拉起若挂载场景，
            // 卡片 .task 也会跑，N 路轮询挤占 25 秒后台预算；只在前台启动，
            // 回到前台时由下面的 onChange 补起。
            if scenePhase == .active {
                statusService.startPolling(server: server)
            }
        }
        // v4 状态告警 + 小组件缓存：每次轮询拿到新快照就判断一次阈值
        // （只做比较，不另起轮询），并把快照写进 App Groups 共享缓存供小组件读。
        .onChange(of: statusService.status) { _, newStatus in
            if let newStatus {
                StatusAlertService.shared.evaluate(server: server, status: newStatus)
                WidgetServerCache.record(WidgetServerSnapshot(
                    id: server.id, name: server.displayTitle,
                    host: server.host, port: server.port,
                    reachable: server.lastKnownReachable,
                    cpuPercent: newStatus.cpuPercent,
                    memoryPercent: newStatus.memoryPercent,
                    memoryUsedMB: newStatus.memoryUsedMB,
                    memoryTotalMB: newStatus.memoryTotalMB,
                    diskPercent: newStatus.diskPercentComputed,
                    diskUsedGB: newStatus.diskUsedGB,
                    diskTotalGB: newStatus.diskTotalGB,
                    updatedAt: newStatus.updatedAt))
            }
        }
        // (第 8 轮 M-01) 轮询失败时 status 不变、上面的 onChange 不触发，
        // 小组件会一直显示“在线 + 旧数值”；errorMessage 变化时记一笔离线。
        // 代次安全：fetchOnce 里 errorMessage 的写本身已被 C-04 的代次守卫
        // 管着，旧代的失败到不了这里。
        .onChange(of: statusService.errorMessage) { _, newError in
            if newError != nil {
                WidgetServerCache.recordOffline(serverID: server.id, name: server.displayTitle, host: server.host, port: server.port)
            }
        }
        .onDisappear {
            statusService.stopPolling()
        }
        .onChange(of: scenePhase) { _, phase in
            // (第 9 轮 H-02) 切后台即停（不清快照，只停节拍）、回前台即启；
            // start/stop 本身幂等，重复触发不重复起任务。注意：卡片在
            // NavigationStack 里被详情页盖住时仍挂载（push 时 onDisappear
            // 是否触发未经真机验证），回前台时它也会重起——与今天
            // “详情页打开期间卡片照常轮询”的行为相同，不更差。
            if phase == .background {
                statusService.stopPolling()
            } else if phase == .active {
                statusService.startPolling(server: server)
            }
        }
    }

    private func miniRow(title: String, text: String, percent: Double?) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .leading)
            ProgressView(value: percent ?? 0)
                .tint(percent == nil ? Color.gray.opacity(0.4) : Color.mistAccent)
                .frame(height: 4)
            Text(text)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)
        }
    }
}
