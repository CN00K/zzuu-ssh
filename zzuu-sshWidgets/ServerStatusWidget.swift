//  zzuu-sshWidgets — F13 小组件：服务器状态（中号）+ 快捷连接（小号）
//
//  选服务器：AppIntentConfiguration + WidgetServerEntity（AppEntity），
//  用户在小组件设置里挑一台服务器；缓存里没有该服务器时回落到第一台，
//  缓存全空时显示“还没有服务器状态”（去 App 里连一次服务器就有了）。
//  数据来源：WidgetServerCache（App Groups 共享区，主 App 的详情页 /
//  卡片墙轮询时写，见 WidgetServerCache.swift 文件头的调用点说明）。
//  点按进 App：widgetURL，深链 scheme zzuu-ssh（见 WidgetDeepLink），
//  App 侧接 URL 的入口由协调人接进 zzuu-sshApp.swift 的 onOpenURL。
//
//  样式：纸感深墨底（#101613 + 浅鼠尾草 #A9C6A4），
//  主 App 的 MistGlass 主题文件不在 extension target 里，这里用色值硬编码。
//
//  注意：本机无 Swift 工具链，未编译过；AppIntents / WidgetKit 的 API 签名
//  以 Xcode 16 + iOS 17 SDK 为准，v3 CI 编译时核对；
//  特别是 DisplayRepresentation(title:) 的插值写法与
//  EntityQuery.defaultResult() 是否需要显式实现，CI 时以编译器结论为准。

import AppIntents
import SwiftUI
import WidgetKit

// MARK: - 选服务器的 Intent 与 Entity

/// 小组件设置里可选的服务器（AppEntity，选项来自共享缓存）。
struct WidgetServerEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "服务器"
    static var defaultQuery = WidgetServerQuery()

    var id: UUID
    var name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
}

/// 从共享缓存里查服务器列表（给小组件设置页的选项与默认项）。
struct WidgetServerQuery: EntityQuery {
    func entities(for identifiers: [UUID]) async throws -> [WidgetServerEntity] {
        let all = WidgetServerCache.readAll()
        return identifiers.compactMap { id in
            all.first { $0.id == id }.map { WidgetServerEntity(id: $0.id, name: $0.name) }
        }
    }

    func suggestedEntities() async throws -> [WidgetServerEntity] {
        WidgetServerCache.readAll().map { WidgetServerEntity(id: $0.id, name: $0.name) }
    }

    func defaultResult() async -> WidgetServerEntity? {
        try? await suggestedEntities().first
    }
}

/// 小组件配置 Intent：只一个参数——显示 / 连接哪台服务器。
struct ServerChoiceIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "选择服务器"
    static var description: IntentDescription = "选择要在小组件里显示的服务器。"

    @Parameter(title: "服务器")
    var server: WidgetServerEntity?
}

// MARK: - 时间线

/// 时间线条目：选中的服务器快照（没有为 nil，显示空状态）+ 缓存里的服务器总数。
struct ServerStatusEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetServerSnapshot?
    let serverCount: Int
    /// (第 7 轮 M-06) 配置里选了服务器、但缓存里已经没有它（已删/未轮询过）：
    /// 空状态文案与“还没有服务器状态”区分开，提示重新选择。
    let serverGone: Bool

    init(date: Date, snapshot: WidgetServerSnapshot?, serverCount: Int, serverGone: Bool = false) {
        self.date = date
        self.snapshot = snapshot
        self.serverCount = serverCount
        self.serverGone = serverGone
    }
}

/// 两个小组件共用一个 Provider：读共享缓存，15 分钟刷新一次时间线
///（主 App 写缓存后还会主动推一次，见 WidgetServerCache）。
struct ServerStatusProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> ServerStatusEntry {
        ServerStatusEntry(date: Date(), snapshot: .placeholder, serverCount: 1)
    }

    func snapshot(for configuration: ServerChoiceIntent, in context: Context) async -> ServerStatusEntry {
        entry(for: configuration)
    }

    func timeline(for configuration: ServerChoiceIntent, in context: Context) async -> Timeline<ServerStatusEntry> {
        Timeline(
            entries: [entry(for: configuration)],
            policy: .after(Date().addingTimeInterval(WidgetServerCache.timelineRefreshInterval))
        )
    }

    /// 选中的服务器快照；没选 / 缓存里没有该服务器时 snapshot 为 nil（视图显示空状态）。
    /// (第 7 轮 M-06) 以前没选到就回落到第一台：用户以为看的是 A，实际是 B，
    /// 状态点/数值全是另一台的。现在选了但缓存里没有时不回落，走空状态。
    /// 没选服务器时仍显示第一台（新用户默认就有内容，这个默认行为不动）。
    private func entry(for configuration: ServerChoiceIntent) -> ServerStatusEntry {
        let snapshots = WidgetServerCache.readAll()
        let selected = configuration.server.flatMap { entity in
            snapshots.first { $0.id == entity.id }
        }
        let serverGone = configuration.server != nil && selected == nil
        return ServerStatusEntry(
            date: Date(),
            snapshot: selected ?? (configuration.server == nil ? snapshots.first : nil),
            serverCount: snapshots.count,
            serverGone: serverGone
        )
    }
}

// MARK: - 两个 Widget 定义

/// (a) 服务器状态小组件（中号）：一台服务器的 CPU/内存/磁盘 + 状态点，
/// 点开进 App 对应服务器（zzuu-ssh://server/<id>）。
struct ServerStatusWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: "ServerStatusWidget",
            intent: ServerChoiceIntent.self,
            provider: ServerStatusProvider()
        ) { entry in
            ServerStatusWidgetView(entry: entry)
        }
        .configurationDisplayName("服务器状态")
        .description("显示一台服务器的 CPU、内存、磁盘使用率与在线状态。")
        .supportedFamilies([.systemMedium])
    }
}

/// (b) 快捷连接小组件（小号）：一键连接某台服务器，
/// 点按进 App 并打开对应会话（zzuu-ssh://connect/<id>）。
struct QuickConnectWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: "QuickConnectWidget",
            intent: ServerChoiceIntent.self,
            provider: ServerStatusProvider()
        ) { entry in
            QuickConnectWidgetView(entry: entry)
        }
        .configurationDisplayName("快捷连接")
        .description("一键连接一台服务器并打开终端会话。")
        .supportedFamilies([.systemSmall])
    }
}

// MARK: - 视图

/// (a) 中号视图：名字 + 地址 + 状态点，三行 CPU/内存/磁盘，底部更新时间。
private struct ServerStatusWidgetView: View {
    var entry: ServerStatusEntry

    var body: some View {
        Group {
            if let snapshot = entry.snapshot {
                // (第 7 轮 L-04) 数据超过 30 分钟就显性标旧：数值置灰，
                // 底部时间后加“数据较旧”，不要只靠一行小字让用户自己发现。
                let stale = Date().timeIntervalSince(snapshot.updatedAt) > 30 * 60
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(snapshot.reachable ? Color(hex: 0x5CB98A) : Color(hex: 0xA8B3A8))
                            .frame(width: 8, height: 8)
                            .accessibilityLabel(snapshot.reachable ? "在线" : "离线")
                        Text(snapshot.name)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Spacer()
                        Text(snapshot.displayAddress)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                    }
                    statusRow(title: "CPU", percent: snapshot.cpuPercent)
                        .opacity(stale ? 0.5 : 1)
                    statusRow(title: "内存", percent: snapshot.memoryPercent)
                        .opacity(stale ? 0.5 : 1)
                    statusRow(title: "磁盘", percent: snapshot.diskPercent)
                        .opacity(stale ? 0.5 : 1)
                    Spacer(minLength: 0)
                    Text("更新于 \(snapshot.updatedAt, style: .time)\(stale ? " · 数据较旧" : "")")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.5))
                }
                .widgetURL(WidgetDeepLink.openServer(id: snapshot.id).url)
            } else {
                // 无缓存：提示去 App 里连一次服务器（没 widgetURL，点按直接进 App）。
                VStack(alignment: .leading, spacing: 6) {
                    Text(entry.serverGone ? "该服务器已删除或暂无状态" : "还没有服务器状态")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(entry.serverGone ? "请在小组件设置里重新选择一台服务器。" : "打开 App 连接一次服务器，这里就会显示 CPU、内存、磁盘。")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                    Spacer(minLength: 0)
                }
            }
        }
        .containerBackground(Color(hex: 0x101613), for: .widget)
    }

    /// 一行：标题 + 细进度条 + 百分比；读不到显示“未知”。
    private func statusRow(title: String, percent: Double?) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.8))
                .frame(width: 28, alignment: .leading)
            ProgressView(value: (percent ?? 0) / 100)
                .tint(percent == nil ? Color(hex: 0xA8B3A8).opacity(0.4) : Color(hex: 0xA9C6A4))
                .frame(height: 4)
            Text(percent.map { String(format: "%.0f%%", $0) } ?? "未知")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.8))
                .frame(width: 36, alignment: .trailing)
        }
    }
}

/// (b) 小号视图：服务器名 + 地址 + “连接”按钮样子，点按直接连。
private struct QuickConnectWidgetView: View {
    var entry: ServerStatusEntry

    var body: some View {
        Group {
            if let snapshot = entry.snapshot {
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: "terminal.fill")
                        .font(.title3)
                        .foregroundStyle(Color(hex: 0xA9C6A4))
                    Text(snapshot.name)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(snapshot.displayAddress)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Label("连接", systemImage: "bolt.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(hex: 0x101613))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(hex: 0xA9C6A4), in: Capsule())
                }
                .widgetURL(WidgetDeepLink.connectServer(id: snapshot.id).url)
            } else {
                // 无缓存：按 serverGone 分两路（中号同款，第 18 轮 N03）。
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: "terminal.fill")
                        .font(.title3)
                        .foregroundStyle(Color(hex: 0xA9C6A4))
                    Text(entry.serverGone ? "该服务器已删除或暂无状态" : "还没有服务器")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(entry.serverGone ? "请在小组件设置里重新选择一台服务器。" : "打开 App 添加一台服务器。")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                    Spacer(minLength: 0)
                }
            }
        }
        .containerBackground(Color(hex: 0x101613), for: .widget)
    }
}

// MARK: - 小组件内用的十六进制颜色（主 App 的 MistGlass 主题不在本 target 里）

private extension Color {
    /// 例：Color(hex: 0xA9C6A4)
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}
