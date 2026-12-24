//  zzuu-ssh — 服务器状态卡片图表 + 系统图标 + 服务器卡片（U8）
//
//  ServerStatusView：详情页卡片网格——CPU/内存环形图并排小卡、
//  磁盘宽卡进度条、网络上下行折线卡、负载折线卡（用户 2026-12-17
//  批准的预览方向）。未知数据显示“未知”，不猜 0；网络首采显示“采样中”。
//  DistroIconView / DistroBadgeView：按 environmentSnapshotJSON 的
//  id（优先精确匹配）/ os / prettyName 给圆形系统徽章——SwiftUI 代码
//  绘制的简化识别标记 + 品牌色圆底，不引图片资源、不引第三方库；
//  没检测过显示通用服务器图标占位，不空白。
//  ServerCardView：U8 卡片墙的一张卡（系统图标 + 国家旗 + 实时
//  CPU/内存/磁盘迷你条），自带 10 秒轮询，只在卡片可见时跑。

import SwiftUI

// MARK: - 发行版识别

/// 已识别的发行版（系统图标用）。resolve 先按 os-release ID 精确匹配，
/// 再按名称包含匹配兜底；都认不出为 .generic。
enum DistroKind: Equatable {
    case ubuntu, debian, centos, rocky, alma, rhel, fedora, arch, alpine
    case openSUSE, alibaba, tencentOS, amazon, generic

    /// idLike（os-release ID_LIKE，第 5 轮 L4）：ID 精确匹配不上时按
    /// 近亲词逐个试（如 ID=ol、ID_LIKE="fedora" 显示 Fedora 徽章）。
    static func resolve(id: String?, os: String?, prettyName: String?,
                        idLike: String? = nil) -> DistroKind {
        if let id = id?.lowercased().trimmingCharacters(in: .whitespaces), !id.isEmpty {
            switch id {
            case "ubuntu": return .ubuntu
            case "debian", "raspbian": return .debian
            case "centos": return .centos
            case "rocky": return .rocky
            case "almalinux", "alma": return .alma
            case "rhel": return .rhel
            case "fedora": return .fedora
            case "arch", "archlinux": return .arch
            case "alpine": return .alpine
            case "opensuse", "opensuse-leap", "opensuse-tumbleweed",
                 "sles", "sled", "suse": return .openSUSE
            case "alinux", "anolis", "alibaba": return .alibaba
            case "tencentos", "tlinux": return .tencentOS
            case "amzn", "amazon": return .amazon
            default: break
            }
        }
        if let idLike {
            for token in idLike.lowercased().split(separator: " ") {
                let kind = resolve(id: String(token), os: nil, prettyName: nil)
                if kind != .generic { return kind }
            }
        }
        let name = [os, prettyName].compactMap { $0 }.joined(separator: " ").lowercased()
        if name.contains("alibaba") || name.contains("anolis") || name.contains("alinux") { return .alibaba }
        if name.contains("tencent") { return .tencentOS }
        if name.contains("amazon") { return .amazon }
        if name.contains("ubuntu") { return .ubuntu }
        if name.contains("debian") { return .debian }
        if name.contains("centos") { return .centos }
        if name.contains("rocky") { return .rocky }
        if name.contains("alma") { return .alma }
        if name.contains("red hat") || name.contains("rhel") { return .rhel }
        if name.contains("fedora") { return .fedora }
        if name.contains("arch") { return .arch }
        if name.contains("alpine") { return .alpine }
        if name.contains("opensuse") || name.contains("suse") { return .openSUSE }
        return .generic
    }

    /// 品牌色圆底（简化识别用，非官方 logo 原图）。
    var brandColor: Color {
        switch self {
        case .ubuntu: return Color(hex: 0xE95420)
        case .debian: return Color(hex: 0xA80030)
        case .centos: return Color(hex: 0x932279)
        case .rocky: return Color(hex: 0x10B981)
        case .alma: return Color(hex: 0x0F4266)
        case .rhel: return Color(hex: 0xEE0000)
        case .fedora: return Color(hex: 0x51A2DA)
        case .arch: return Color(hex: 0x1793D1)
        case .alpine: return Color(hex: 0x0D597F)
        case .openSUSE: return Color(hex: 0x73BA25)
        case .alibaba: return Color(hex: 0xFF6A00)
        case .tencentOS: return Color(hex: 0x0052D9)
        case .amazon: return Color(hex: 0xFF9900)
        case .generic: return Color.mistSecondaryText
        }
    }

    var label: String {
        switch self {
        case .ubuntu: return "Ubuntu"
        case .debian: return "Debian"
        case .centos: return "CentOS"
        case .rocky: return "Rocky Linux"
        case .alma: return "AlmaLinux"
        case .rhel: return "RHEL"
        case .fedora: return "Fedora"
        case .arch: return "Arch Linux"
        case .alpine: return "Alpine Linux"
        case .openSUSE: return "openSUSE"
        case .alibaba: return "Alibaba Cloud Linux"
        case .tencentOS: return "TencentOS"
        case .amazon: return "Amazon Linux"
        case .generic: return "未知系统"
        }
    }
}

/// 圆形系统徽章：品牌色圆底 + 白色简化标记，纯代码绘制。
struct DistroIconView: View {
    var kind: DistroKind
    var size: CGFloat = 42

    init(snapshot: EnvironmentSnapshot?, size: CGFloat = 42) {
        self.kind = DistroKind.resolve(id: snapshot?.id, os: snapshot?.os,
                                        prettyName: snapshot?.prettyName)
        self.size = size
    }

    init(kind: DistroKind, size: CGFloat = 42) {
        self.kind = kind
        self.size = size
    }

    var body: some View {
        ZStack {
            Circle().fill(kind.brandColor)
            glyph
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityLabel(kind.label)
    }

    @ViewBuilder
    private var glyph: some View {
        switch kind {
        case .ubuntu:
            // 圆环 + 三个点（朋友圈简化标记）
            ZStack {
                Circle().stroke(.white, lineWidth: size * 0.07)
                    .frame(width: size * 0.44, height: size * 0.44)
                ForEach(0..<3, id: \.self) { i in
                    Circle().fill(.white)
                        .frame(width: size * 0.13, height: size * 0.13)
                        .offset(y: -size * 0.30)
                        .rotationEffect(.degrees(Double(i) * 120))
                }
            }
        case .debian:
            // 漩涡：两段弧
            ZStack {
                Circle().trim(from: 0.05, to: 0.78)
                    .stroke(.white, style: StrokeStyle(lineWidth: size * 0.08, lineCap: .round))
                    .frame(width: size * 0.52, height: size * 0.52)
                    .rotationEffect(.degrees(-40))
                Circle().trim(from: 0.1, to: 0.7)
                    .stroke(.white, style: StrokeStyle(lineWidth: size * 0.07, lineCap: .round))
                    .frame(width: size * 0.28, height: size * 0.28)
                    .rotationEffect(.degrees(120))
            }
        case .centos:
            // 风车：四个旋转的菱形
            ZStack {
                ForEach(0..<4, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(.white.opacity(0.92))
                        .frame(width: size * 0.16, height: size * 0.34)
                        .offset(y: -size * 0.17)
                        .rotationEffect(.degrees(Double(i) * 90 + 45))
                }
            }
        case .rocky, .alpine:
            // 山峰
            Image(systemName: "mountain.2.fill")
                .font(.system(size: size * 0.42, weight: .semibold))
        case .alma:
            // 双环
            HStack(spacing: -size * 0.10) {
                Circle().stroke(.white, lineWidth: size * 0.07)
                    .frame(width: size * 0.34, height: size * 0.34)
                Circle().stroke(.white, lineWidth: size * 0.07)
                    .frame(width: size * 0.34, height: size * 0.34)
            }
        case .rhel:
            // 红帽简化：半圆 + 帽檐
            VStack(spacing: size * 0.03) {
                HalfCircleShape()
                    .fill(.white)
                    .frame(width: size * 0.46, height: size * 0.23)
                Capsule().fill(.white)
                    .frame(width: size * 0.60, height: size * 0.09)
            }
        case .fedora:
            Text("f").font(.system(size: size * 0.58, weight: .bold, design: .rounded))
        case .arch:
            // A 形尖顶
            ArchShape()
                .stroke(.white, style: StrokeStyle(lineWidth: size * 0.08, lineCap: .round, lineJoin: .round))
                .frame(width: size * 0.46, height: size * 0.52)
        case .openSUSE:
            Image(systemName: "leaf.fill")
                .font(.system(size: size * 0.44, weight: .semibold))
        case .alibaba:
            // 云 + 微笑弧
            ZStack {
                Image(systemName: "cloud.fill")
                    .font(.system(size: size * 0.52, weight: .semibold))
            }
        case .tencentOS:
            Text("T").font(.system(size: size * 0.52, weight: .bold, design: .rounded))
        case .amazon:
            VStack(spacing: 0) {
                Text("a").font(.system(size: size * 0.50, weight: .bold, design: .rounded))
                SmileArcShape()
                    .stroke(.white, style: StrokeStyle(lineWidth: size * 0.06, lineCap: .round))
                    .frame(width: size * 0.44, height: size * 0.14)
            }
        case .generic:
            Image(systemName: "server.rack")
                .font(.system(size: size * 0.42, weight: .semibold))
        }
    }
}

private struct HalfCircleShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.addArc(center: CGPoint(x: rect.midX, y: rect.maxY), radius: rect.width / 2,
                 startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        p.closeSubpath()
        return p
    }
}

private struct ArchShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.move(to: CGPoint(x: rect.minX + rect.width * 0.28, y: rect.maxY - rect.height * 0.32))
        p.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.28, y: rect.maxY - rect.height * 0.32))
        return p
    }
}

private struct SmileArcShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY),
                       control: CGPoint(x: rect.midX, y: rect.maxY * 1.8))
        return p
    }
}

/// 发行版徽标（兼容旧调用）：圆形图标 + 系统版本文字。
/// 旧签名 DistroBadgeView(os:) 仍可用；os 为空且无 id 时显示通用图标，
/// 不再空白（列表/详情占位口径）。
struct DistroBadgeView: View {
    var os: String?
    var id: String? = nil
    /// os-release ID_LIKE（第 5 轮 L4）：ID 认不出时图标兜底，旧调用不传。
    var idLike: String? = nil
    var version: String? = nil
    var prettyName: String? = nil
    var size: CGFloat = 28
    var showLabel: Bool = true

    private var kind: DistroKind {
        DistroKind.resolve(id: id, os: os, prettyName: prettyName, idLike: idLike)
    }

    private var labelText: String {
        let parts = [os, version].compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if !parts.isEmpty { return parts.joined(separator: " ") }
        if let prettyName, !prettyName.isEmpty { return prettyName }
        return kind == .generic ? "未知系统" : kind.label
    }

    var body: some View {
        HStack(spacing: 6) {
            DistroIconView(kind: kind, size: size)
            if showLabel {
                Text(labelText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - 卡片图表

struct ServerStatusView: View {
    /// 最新快照；nil = 还没拉到过。
    var status: ServerStatus?
    /// 最近采样历史（折线用，最多 60 点）；旧调用不传时为空。
    var history: [ServerStatus] = []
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
                HStack(spacing: 12) {
                    ringCard(
                        title: "CPU",
                        icon: "cpu",
                        trailing: status?.cpuCoreCount.map { "\($0) 核" },
                        percent: status?.cpuPercent,
                        centerText: status?.cpuPercent.map { String(format: "%.0f%%", $0) } ?? "未知",
                        subText: status?.cpuCoreCount.map { "\($0) 核 vCPU" } ?? "核数未知",
                        footer: loadFooterText,
                        tint: .mistAccent
                    )
                    ringCard(
                        title: "内存",
                        icon: "memorychip",
                        trailing: status?.memoryTotalMB.map { formatMB($0) },
                        percent: status?.memoryPercent,
                        centerText: status?.memoryPercent.map { String(format: "%.0f%%", $0) } ?? "未知",
                        subText: memoryText,
                        footer: memoryText,
                        tint: .mistAccent
                    )
                }
                diskCard
                networkCard
                loadCard
                if let status {
                    HStack {
                        Text("更新于 \(Self.timeFormatter.string(from: status.updatedAt))")
                        Spacer()
                        if let uptime = status.uptimeSeconds {
                            Text("在线 \(formatUptime(uptime))")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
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

    // MARK: 环形小卡

    private func ringCard(title: String, icon: String, trailing: String?, percent: Double?,
                          centerText: String, subText: String, footer: String, tint: Color) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                // 预览图卡头带小图标（CPU 芯片 / 内存条），鼠尾草色。
                Image(systemName: icon)
                    .font(.subheadline)
                    .foregroundStyle(Color.mistAccent)
                Text(title).font(.subheadline)
                Spacer()
                Text(trailing ?? "未知")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ZStack {
                Circle()
                    .stroke(Color.mistHairline, lineWidth: 10)
                if let percent {
                    Circle()
                        .trim(from: 0, to: max(0, min(1, percent / 100)))
                        .stroke(ringTint(percent: percent, base: tint),
                                style: StrokeStyle(lineWidth: 10, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                VStack(spacing: 2) {
                    Text(centerText)
                        .font(.title3.bold().monospacedDigit())
                    Text(subText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: 104, height: 104)
            .padding(.vertical, 2)
            // 预览图环下方有一行小字（CPU 是负载、内存是已用/总量）。
            Text(footer)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .chartCardBackground()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(centerText)，\(subText)")
    }

    private func ringTint(percent: Double, base: Color) -> Color {
        if percent >= 90 { return .mistDanger }
        if percent >= 70 { return .mistWarning }
        return base
    }

    // MARK: 磁盘宽卡

    private var diskCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "internaldrive")
                    .font(.subheadline)
                    .foregroundStyle(Color.mistAccent)
                Text("磁盘").font(.subheadline)
                Spacer()
                Text(diskText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(status?.diskPercentComputed.map { String(format: "%.0f%%", $0) } ?? "未知")
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.mistMutedBackground, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.mistHairline, lineWidth: 0.5))
            }
            ProgressView(value: (status?.diskPercentComputed ?? 0) / 100)
                .tint(status?.diskPercentComputed == nil
                      ? Color.mistSecondaryText.opacity(0.4)
                      : ringTint(percent: status?.diskPercentComputed ?? 0, base: .mistAccent))
            HStack {
                Text("系统 (/)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(diskAvailableText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .chartCardBackground()
    }

    // MARK: 网络宽卡

    private var networkCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.path.ecg")
                    .font(.subheadline)
                    .foregroundStyle(Color.mistAccent)
                Text("网络").font(.subheadline)
                Spacer()
                // 只有实时采样（60 点），不做预览图里 1h/24h 的假切换。
                Text("实时")
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.mistMutedBackground, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.mistHairline, lineWidth: 0.5))
            }
            HStack(spacing: 16) {
                rateRow(symbol: "arrow.up", text: rateText(status?.netTxBytesPerSec), label: "上行")
                rateRow(symbol: "arrow.down", text: rateText(status?.netRxBytesPerSec), label: "下行")
                Spacer()
            }
            SparklineView(
                series: [history.map(\.netRxBytesPerSec), history.map(\.netTxBytesPerSec)],
                colors: [.mistAccent, Color.mistSecondaryText.opacity(0.55)]
            )
            .frame(height: 72)
        }
        .padding(12)
        .chartCardBackground()
    }

    private func rateRow(symbol: String, text: String, label: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(Color.mistAccent)
            VStack(alignment: .leading, spacing: 0) {
                Text(text).font(.subheadline.bold().monospacedDigit()).lineLimit(1)
                Text(label).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: 负载卡

    private var loadCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("负载").font(.subheadline)
                Spacer()
                Text("1 分钟平均").font(.caption).foregroundStyle(.secondary)
            }
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(loadHeadline)
                        .font(.title3.bold().monospacedDigit())
                    Text(loadDetail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(width: 104, alignment: .leading)
                SparklineView(series: [history.map(\.load1)], colors: [.mistAccent])
                    .frame(height: 64)
            }
        }
        .padding(12)
        .chartCardBackground()
    }

    // MARK: 文案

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

    private var diskAvailableText: String {
        guard let used = status?.diskUsedGB, let available = status?.diskAvailableGB else {
            return "可用未知"
        }
        return String(format: "已用 %.1f GB · 可用 %.1f GB", used, available)
    }

    private var loadFooterText: String {
        func f(_ v: Double?) -> String { v.map { String(format: "%.2f", $0) } ?? "未知" }
        return "负载 \(f(status?.load1))  \(f(status?.load5))  \(f(status?.load15))"
    }

    private var loadHeadline: String {
        guard let load1 = status?.load1 else { return "未知" }
        if let cores = status?.cpuCoreCount {
            return String(format: "%.2f / %.2f", load1, Double(cores))
        }
        return String(format: "%.2f", load1)
    }

    private var loadDetail: String {
        func f(_ v: Double?) -> String { v.map { String(format: "%.2f", $0) } ?? "未知" }
        return "1m \(f(status?.load1)) · 5m \(f(status?.load5)) · 15m \(f(status?.load15))"
    }

    private func rateText(_ bytesPerSec: Double?) -> String {
        guard let status else { return "未知" }
        guard let value = bytesPerSec else {
            // 有累计计数但还没差分出速率 = 首采；连计数都没有 = 未知。
            return status.netRxBytesTotal == nil && status.netTxBytesTotal == nil
                ? "未知" : "采样中"
        }
        if value >= 1024 * 1024 {
            return String(format: "%.1f MB/s", value / 1024 / 1024)
        }
        if value >= 1024 {
            return String(format: "%.0f KB/s", value / 1024)
        }
        return String(format: "%.0f B/s", value)
    }

    private func formatMB(_ mb: Double) -> String {
        if mb >= 1024 {
            return String(format: "%.1f GB", mb / 1024)
        }
        return String(format: "%.0f MB", mb)
    }

    private func formatUptime(_ seconds: Double) -> String {
        // (第 5 轮 L5) 源头 parseUptime 已夹 100 年上限，这里再夹一层：
        // Int(Double) 超范围会 trap，展示层不信任入参。
        let total = Int(min(max(seconds, 0), 100 * 365.25 * 24 * 3600))
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let minutes = (total % 3600) / 60
        if days > 0 { return "\(days) 天 \(hours) 小时" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
        return "\(minutes) 分钟"
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter
    }()
}

private extension View {
    /// 图表子卡底：纸面实色（cardBackground）+ 发丝线描边，与预览图
    /// 纸卡一致，扁平无阴影。
    func chartCardBackground() -> some View {
        self.background(
            Color.cardBackground,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.mistHairline, lineWidth: 0.5)
        )
    }
}

/// 自绘折线（零依赖，兼容最低 iOS 17）：最多 60 点，归一化按全序列最大值。
/// 点不足 2 个时只画基线占位，不编造数据。
struct SparklineView: View {
    var series: [[Double?]]
    var colors: [Color]

    var body: some View {
        GeometryReader { geo in
            let maxValue = series.flatMap { $0 }.compactMap { $0 }.max() ?? 0
            ZStack {
                // 基线
                Path { p in
                    p.move(to: CGPoint(x: 0, y: geo.size.height - 1))
                    p.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height - 1))
                }
                .stroke(Color.mistHairline, lineWidth: 1)

                ForEach(Array(series.enumerated()), id: \.offset) { index, points in
                    let color = index < colors.count ? colors[index] : Color.mistAccent
                    if index == 0 {
                        areaPath(points: points, size: geo.size, maxValue: maxValue)
                            .fill(color.opacity(0.16))
                    }
                    linePath(points: points, size: geo.size, maxValue: maxValue)
                        .stroke(color, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func coords(points: [Double?], size: CGSize, maxValue: Double) -> [CGPoint] {
        let valid = points.enumerated().compactMap { i, v -> (Int, Double)? in
            guard let v, v.isFinite else { return nil }
            return (i, v)
        }
        guard valid.count >= 2, points.count >= 2 else { return [] }
        let denom = max(maxValue, 0.0001)
        return valid.map { i, v in
            CGPoint(
                x: size.width * CGFloat(i) / CGFloat(points.count - 1),
                y: size.height - 2 - (size.height - 6) * CGFloat(min(v / denom, 1))
            )
        }
    }

    private func linePath(points: [Double?], size: CGSize, maxValue: Double) -> Path {
        let pts = coords(points: points, size: size, maxValue: maxValue)
        var p = Path()
        guard let first = pts.first else { return p }
        p.move(to: first)
        for pt in pts.dropFirst() { p.addLine(to: pt) }
        return p
    }

    private func areaPath(points: [Double?], size: CGSize, maxValue: Double) -> Path {
        let pts = coords(points: points, size: size, maxValue: maxValue)
        var p = Path()
        guard let first = pts.first, let last = pts.last else { return p }
        p.move(to: CGPoint(x: first.x, y: size.height - 1))
        p.addLine(to: first)
        for pt in pts.dropFirst() { p.addLine(to: pt) }
        p.addLine(to: CGPoint(x: last.x, y: size.height - 1))
        p.closeSubpath()
        return p
    }
}

/// 一行进度条（保留：其他地方若引用不破；卡片图表已不用它）。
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
                .tint(percent == nil ? Color.mistSecondaryText.opacity(0.4) : tint)
        }
    }
}

// MARK: - U8 服务器卡片

/// 卡片墙里的一张卡：系统图标 + 国家旗 + 实时 CPU/内存/磁盘迷你条。
/// 点卡片进详情页（onOpenDetail），点“连接”走列表同款 connect(to:)
/// （调用方传进来，本文件不碰会话逻辑）。
/// 性能：每张卡自带一个 ServerStatusService，卡片出现时开始 10 秒轮询、
/// 消失时停掉；默认是列表视图，只有用户切到卡片墙才产生这些连接。
struct ServerCardView: View {
    let server: Server
    /// 列表是否可见（第 5 轮 H1）：被遮盖时停轮询，见 DashboardSectionView。
    var isActive: Bool = true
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
            HStack(spacing: 8) {
                DistroIconView(snapshot: snapshot, size: 36)
                    .overlay(alignment: .bottomTrailing) {
                        Circle()
                            .fill(server.lastKnownReachable ? Color.mistSuccess : Color.mistSecondaryText)
                            .frame(width: 9, height: 9)
                            .overlay(Circle().stroke(Color.primary.opacity(0.15), lineWidth: 0.5))
                            .offset(x: 2, y: 2)
                            .accessibilityLabel(server.lastKnownReachable ? "上次连通" : "未知")
                    }
                VStack(alignment: .leading, spacing: 1) {
                    Text(server.displayTitle)
                        .font(.headline)
                        .lineLimit(1)
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if let flag = server.flagEmoji {
                    Text(flag)
                }
            }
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
                    .foregroundStyle(Color.mistOnAccent)  // 鼠尾草底配对字：浅色纸白字、深色深墨字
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
            if scenePhase == .active, isActive {
                statusService.startPolling(server: server)
            }
        }
        .onChange(of: isActive) { _, active in
            // (第 5 轮 H1) 遮盖即停、露面即起；start/stop 幂等。
            if active {
                if scenePhase == .active {
                    statusService.startPolling(server: server)
                }
            } else {
                statusService.stopPolling()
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
            } else if phase == .active, isActive {
                // 回前台但仍被遮盖时不起，等 isActive 变 true（H1）。
                statusService.startPolling(server: server)
            }
        }
    }

    /// 副标题：地址 · 系统版本（没检测过只显示地址）。
    private var subtitleText: String {
        if let distro = snapshot?.distroDisplayText {
            return "\(server.displayAddress) · \(distro)"
        }
        return server.displayAddress
    }

    private func miniRow(title: String, text: String, percent: Double?) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .leading)
            ProgressView(value: percent ?? 0)
                .tint(percent == nil ? Color.mistSecondaryText.opacity(0.4) : Color.mistAccent)
                .frame(height: 4)
            Text(text)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)
        }
    }
}
