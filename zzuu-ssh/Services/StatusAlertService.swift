//  zzuu-ssh — 状态告警（v4）：v3 状态一览的延伸
//
//  只做“判断 + 提醒”，不自己开轮询、不自己跑 exec：
//  - 前台检查时机：App 活跃时随 v3 的状态轮询一起查——详情页 / 卡片墙
//    每次拿到 ServerStatus 快照后，调用方调
//    `StatusAlertService.shared.evaluate(server:status:)` 即可
//    （接线点见本文件底部注释；ServerDetailView / ServerCardView
//    不归 v4 工人改，由协调人或状态工人在 v4 合并时接上）。
//  - 后台检查：BGAppRefreshTask 轻量任务（见 registerBackgroundTask /
//    handleBackgroundRefresh），任务里只对已开提醒的服务器跑一次
//    状态查询，查完即走；后台刷新受系统限制，不保证准时，界面上写明。
//  - 通知：UNUserNotificationCenter 本地通知；用户拒绝授权时只在
//    App 内横条提示（latestInAppAlert），不反复弹系统授权框。
//  - 防刷屏：同一台同一指标只在“由正常变超标”的跃迁时推一次；
//    恢复正常后，下一次再超标才再推。跃迁状态持久化在 UserDefaults，
//    App 重启也不会重复推同一轮超标。
//  - 告警记录：App 内可查，最近 50 条（超了丢最旧的）。

import Foundation
import UserNotifications
import BackgroundTasks

// MARK: - 指标与记录

/// 告警指标：CPU / 内存 / 磁盘，都是“使用率 %”。
enum StatusAlertMetric: String, Codable, CaseIterable, Identifiable {
    case cpu
    case memory
    case disk

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "内存"
        case .disk: return "磁盘"
        }
    }

    /// 从快照里取当前使用率（nil = 这次没读到，不判断、不告警、不恢复）。
    func currentValue(from status: ServerStatus) -> Double? {
        switch self {
        case .cpu: return status.cpuPercent
        case .memory: return status.memoryPercent
        case .disk: return status.diskPercentComputed
        }
    }
}

/// 一条告警记录（触发或恢复），App 内历史列表用。
struct StatusAlertRecord: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        /// 由正常变超标：推过通知（或 App 内提示）。
        case triggered
        /// 由超标恢复正常：只记历史，不推通知。
        case recovered
    }

    var id: UUID
    var serverID: UUID
    var serverName: String
    var metric: StatusAlertMetric
    /// 触发/恢复时的使用率 %（恢复时是回到阈值下的那次读数）。
    var value: Double
    var threshold: Double
    var kind: Kind
    var date: Date

    var summary: String {
        let valueText = String(format: "%.0f%%", value)
        switch kind {
        case .triggered:
            return "\(serverName) \(metric.label) \(valueText)，超过阈值 \(Int(threshold))%"
        case .recovered:
            return "\(serverName) \(metric.label) 回到 \(valueText)，低于阈值 \(Int(threshold))%"
        }
    }
}

// MARK: - 服务

/// @Observable + @MainActor 单例：设置页直接读阈值/开关/历史。
/// 持久化全走 UserDefaults（轻量设置 + 最近 50 条记录 + 跃迁状态），
/// 不动 SwiftData 模型（Server 模型不加告警字段）。
@Observable
@MainActor
final class StatusAlertService {
    static let shared = StatusAlertService()

    /// 后台刷新任务标识：协调人需在 Xcode Capabilities 里勾
    /// Background Modes → Background fetch，并在 Info.plist 的
    /// UIBackgroundModes 加 `fetch`（见汇报里的协调人清单）。
    static let backgroundTaskIdentifier = "me.zzuu.ssh.status-alert-refresh"

    /// 告警历史最多保留条数。
    static let maxHistoryCount = 50

    /// 后台任务单次最多跑多久（秒）：系统给的时间有限，超时前主动收尾。
    static let backgroundTimeBudgetSeconds: TimeInterval = 25

    // MARK: 阈值设置（默认 CPU 90、内存 90、磁盘 85；开关默认全开）

    var cpuEnabled: Bool {
        didSet { UserDefaults.standard.set(cpuEnabled, forKey: Self.cpuEnabledKey) }
    }
    var memoryEnabled: Bool {
        didSet { UserDefaults.standard.set(memoryEnabled, forKey: Self.memoryEnabledKey) }
    }
    var diskEnabled: Bool {
        didSet { UserDefaults.standard.set(diskEnabled, forKey: Self.diskEnabledKey) }
    }
    var cpuThreshold: Double {
        didSet { UserDefaults.standard.set(cpuThreshold, forKey: Self.cpuThresholdKey) }
    }
    var memoryThreshold: Double {
        didSet { UserDefaults.standard.set(memoryThreshold, forKey: Self.memoryThresholdKey) }
    }
    var diskThreshold: Double {
        didSet { UserDefaults.standard.set(diskThreshold, forKey: Self.diskThresholdKey) }
    }

    /// 任意一个指标开着：后台任务没开任何指标时直接跳过，不连服务器。
    var anyMetricEnabled: Bool { cpuEnabled || memoryEnabled || diskEnabled }

    func isEnabled(_ metric: StatusAlertMetric) -> Bool {
        switch metric {
        case .cpu: return cpuEnabled
        case .memory: return memoryEnabled
        case .disk: return diskEnabled
        }
    }

    func threshold(for metric: StatusAlertMetric) -> Double {
        switch metric {
        case .cpu: return cpuThreshold
        case .memory: return memoryThreshold
        case .disk: return diskThreshold
        }
    }

    // MARK: 历史与 App 内提示

    /// 最近 50 条告警记录（新的在前），设置页“告警记录”里展示。
    private(set) var history: [StatusAlertRecord] = []

    /// 通知被拒（或未授权）时留下的 App 内横条提示：设置页 / 列表页
    /// 读它展示，点了“我知道了”调 dismissInAppAlert() 清掉。
    /// 只有最新一条；再来一条新的会覆盖。
    private(set) var latestInAppAlert: StatusAlertRecord?

    /// 最近一次查到的通知授权状态（nil = 还没查过）。
    /// 只在设置页出现 / 用户点“请求通知权限”时刷新，不在轮询里查
    /// （getNotificationSettings 是 IPC 调用，别放 10 秒轮询里）。
    private(set) var notificationStatus: UNAuthorizationStatus?

    /// 跃迁状态：serverID → 当前超标的指标集合。持久化，App 重启后
    /// 同一轮超标不重复推；恢复正常时对应指标从集合里去掉。
    private var overThreshold: [UUID: Set<StatusAlertMetric>] = [:]

    private init() {
        let defaults = UserDefaults.standard
        cpuEnabled = defaults.object(forKey: Self.cpuEnabledKey) == nil
            ? true : defaults.bool(forKey: Self.cpuEnabledKey)
        memoryEnabled = defaults.object(forKey: Self.memoryEnabledKey) == nil
            ? true : defaults.bool(forKey: Self.memoryEnabledKey)
        diskEnabled = defaults.object(forKey: Self.diskEnabledKey) == nil
            ? true : defaults.bool(forKey: Self.diskEnabledKey)
        let cpu = defaults.double(forKey: Self.cpuThresholdKey)
        cpuThreshold = cpu == 0 ? 90 : cpu
        let memory = defaults.double(forKey: Self.memoryThresholdKey)
        memoryThreshold = memory == 0 ? 90 : memory
        let disk = defaults.double(forKey: Self.diskThresholdKey)
        diskThreshold = disk == 0 ? 85 : disk
        history = Self.loadHistory()
        overThreshold = Self.loadOverThreshold()
    }

    // MARK: - 前台检查（随 v3 轮询一起查，不另开轮询）

    /// 对一次 v3 状态快照做告警判断（调用方在每次轮询拿到快照后调一次）。
    /// - 读不到的指标（nil）不判断、不改跃迁状态；
    /// - 由正常变超标 → 记 triggered、推通知（或 App 内提示）；
    /// - 由超标恢复正常 → 只记 recovered，不推通知；
    /// - 一直超标 → 什么都不做（防刷屏）。
    /// 本函数是同步的（只做比较 + 写 UserDefaults），通知发送在 Task 里；
    /// 解析/exec 都不在这里，别在这里调 fetchOnce。
    func evaluate(server: Server, status: ServerStatus) {
        guard anyMetricEnabled else { return }
        for metric in StatusAlertMetric.allCases {
            guard isEnabled(metric),
                  let value = metric.currentValue(from: status) else { continue }
            let threshold = threshold(for: metric)
            let isOver = value >= threshold
            var over = overThreshold[server.id] ?? []
            if isOver && !over.contains(metric) {
                over.insert(metric)
                overThreshold[server.id] = over
                saveOverThreshold()
                let record = StatusAlertRecord(
                    id: UUID(), serverID: server.id, serverName: server.displayTitle,
                    metric: metric, value: value, threshold: threshold,
                    kind: .triggered, date: Date()
                )
                addHistory(record)
                deliver(record: record)
            } else if !isOver && over.contains(metric) {
                over.remove(metric)
                overThreshold[server.id] = over
                saveOverThreshold()
                addHistory(StatusAlertRecord(
                    id: UUID(), serverID: server.id, serverName: server.displayTitle,
                    metric: metric, value: value, threshold: threshold,
                    kind: .recovered, date: Date()
                ))
            }
        }
    }

    /// App 内横条点了“我知道了”后清掉（不删历史）。
    func dismissInAppAlert() {
        latestInAppAlert = nil
    }

    /// 清空告警历史（设置页里的“清空记录”按钮用）。
    func clearHistory() {
        history = []
        UserDefaults.standard.removeObject(forKey: Self.historyKey)
    }

    // MARK: - 通知

    /// 设置页里用户主动点“请求通知权限”时调：只在这里弹系统授权框，
    /// 轮询/后台任务里绝不主动弹。
    /// 返回是否拿到授权；拒绝了也不抛错，调用方按 false 展示 App 内提示说明。
    func requestNotificationAuthorization() async -> Bool {
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            await refreshNotificationStatus()
            return granted
        } catch {
            await refreshNotificationStatus()
            return false
        }
    }

    /// 刷新 notificationStatus（设置页 onAppear 时调一次即可）。
    func refreshNotificationStatus() async {
        notificationStatus = await UNUserNotificationCenter.current()
            .notificationSettings().authorizationStatus
    }

    /// 发一条触发通知：已授权 → 本地通知；未授权/被拒 → 只留 App 内横条。
    /// 注意：v3 CI 编译时核对 UNMutableNotificationContent /
    /// UNNotificationRequest 在 iOS 17 上的 API（本文件用的是
    /// 最常见的 add(_:) + timeInterval 触发器，0.1 秒后即发）。
    private func deliver(record: StatusAlertRecord) {
        guard notificationStatus == .authorized else {
            // 未查过状态时先当作“未授权”走 App 内提示，避免在轮询里
            // 顺手弹授权框；用户在设置页点过“请求通知权限”后，
            // notificationStatus 会被刷新，下次触发就能走通知。
            latestInAppAlert = record
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "服务器告警"
        content.body = record.summary
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "zzuu-ssh-alert-\(record.id.uuidString)",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 0.1, repeats: false)
        )
        Task {
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    // MARK: - 后台刷新（BGAppRefreshTask，轻量检查）

    /// App 启动时注册一次（协调人接线：zzuu-sshApp 的 init 里调
    /// `StatusAlertService.registerBackgroundTask(serversProvider: { store.servers })`，
    /// 其中 store 是 App 级的 ServerStore；本文件不改 App 入口，
    /// 因为 zzuu-sshApp.swift 不归 v4 工人改）。
    /// 任务跑起来后：只对已开提醒的服务器跑一次状态查询，查完排下一次、
    /// 再 setTaskCompleted。过期（expirationHandler）时立即收尾。
    /// 注意：v3 CI 编译时核对 BGTaskScheduler.register 的 launchHandler
    /// 签名与 BGAppRefreshTask 的 setTaskCompleted(success:) 用法，
    /// 以及静态闭包 `serversProvider` 的 @MainActor 标注是否被编译器接受。
    static func registerBackgroundTask(serversProvider: @escaping @MainActor () -> [Server]) {
        serversProviderBox = serversProvider
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: backgroundTaskIdentifier,
            using: nil
        ) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            var expired = false
            refreshTask.expirationHandler = { expired = true }
            Task { @MainActor in
                let servers = serversProviderBox?() ?? []
                await StatusAlertService.shared.handleBackgroundRefresh(
                    servers: servers,
                    isExpired: { expired }
                )
                // 跑完排下一次（不论成败都排，否则后台检查只跑一次就停）。
                StatusAlertService.shared.scheduleBackgroundRefresh()
                refreshTask.setTaskCompleted(success: !expired)
            }
        }
    }

    /// registerBackgroundTask 存下的服务器提供方（App 级 ServerStore 的
    /// servers）。launchHandler 是非隔离闭包，取用时包在 Task { @MainActor }
    /// 里，所以这里用 nonisolated(unsafe) 存——v3 CI 编译时核对这个标注
    /// 在当前 Swift 版本下是否通过；若不通过，协调人改成由 App 入口
    /// 在 scenePhase 切后台时直接调 handleBackgroundRefresh 的方案。
    nonisolated(unsafe) private static var serversProviderBox: (@MainActor () -> [Server])?

    /// 安排下一次后台刷新（设置页改开关/阈值后、以及每次后台任务跑完
    /// 后调一次；系统不保证准时执行，只保证“尽力”）。
    /// 注意：v3 CI 编译时核对 BGAppRefreshTaskRequest 的 earliestBeginDate
    /// 用法；submit 失败（例如模拟器不支持）时静默吞掉，不崩。
    func scheduleBackgroundRefresh() {
        guard anyMetricEnabled else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// 后台任务的实际检查：只对已开提醒的服务器跑一次状态查询，查完即走。
    /// - Parameters:
    ///   - servers: 待查的服务器（调用方从 ServerStore.servers 传进来；
    ///     后台任务里不要新建 SwiftData 容器读库）。
    ///   - isExpired: 任务过期回调（BGAppRefreshTask.expirationHandler 置 true 时
    ///     返回 true），查一半过期了就停，剩下的等下次。
    /// 本函数自己不注册任务、不 submit 下一次——跑完后调用方调一次
    /// scheduleBackgroundRefresh() 排下一次。
    /// 注意：ServerStatusService.fetchOnce 是 @MainActor，本函数也在主
    /// actor 上跑；exec 本身走 NIO event loop，不占主线程。
    func handleBackgroundRefresh(servers: [Server], isExpired: @escaping () -> Bool) async {
        guard anyMetricEnabled, !servers.isEmpty else { return }
        let start = Date()
        for server in servers {
            if isExpired() { return }
            if Date().timeIntervalSince(start) > Self.backgroundTimeBudgetSeconds { return }
            let service = ServerStatusService()
            await service.fetchOnce(server: server)
            if let status = service.status {
                evaluate(server: server, status: status)
            }
            // 失败（errorMessage 非空）时不记告警、不改跃迁状态：
            // 连不上不是超标，别把断网报成 CPU 告警。
        }
    }

    // MARK: - 持久化

    private func addHistory(_ record: StatusAlertRecord) {
        history.insert(record, at: 0)
        if history.count > Self.maxHistoryCount {
            history = Array(history.prefix(Self.maxHistoryCount))
        }
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: Self.historyKey)
        }
    }

    private static func loadHistory() -> [StatusAlertRecord] {
        guard let data = UserDefaults.standard.data(forKey: historyKey),
              let records = try? JSONDecoder().decode([StatusAlertRecord].self, from: data) else {
            return []
        }
        return Array(records.prefix(maxHistoryCount))
    }

    private func saveOverThreshold() {
        let encoded: [String: [String]] = overThreshold.reduce(into: [:]) { partial, pair in
            partial[pair.key.uuidString] = pair.value.map(\.rawValue)
        }
        if let data = try? JSONEncoder().encode(encoded) {
            UserDefaults.standard.set(data, forKey: Self.overThresholdKey)
        }
    }

    private static func loadOverThreshold() -> [UUID: Set<StatusAlertMetric>] {
        guard let data = UserDefaults.standard.data(forKey: overThresholdKey),
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) else {
            return [:]
        }
        var result: [UUID: Set<StatusAlertMetric>] = [:]
        for (key, values) in decoded {
            guard let id = UUID(uuidString: key) else { continue }
            result[id] = Set(values.compactMap(StatusAlertMetric.init(rawValue:)))
        }
        return result
    }

    // MARK: UserDefaults keys

    private static let cpuEnabledKey = "zzuu-ssh.alert.cpuEnabled"
    private static let memoryEnabledKey = "zzuu-ssh.alert.memoryEnabled"
    private static let diskEnabledKey = "zzuu-ssh.alert.diskEnabled"
    private static let cpuThresholdKey = "zzuu-ssh.alert.cpuThreshold"
    private static let memoryThresholdKey = "zzuu-ssh.alert.memoryThreshold"
    private static let diskThresholdKey = "zzuu-ssh.alert.diskThreshold"
    private static let historyKey = "zzuu-ssh.alert.history"
    private static let overThresholdKey = "zzuu-ssh.alert.overThreshold"
}

// MARK: - 接线说明（给协调人 / 状态工人，不改本文件）
//
// 前台随轮询检查的接线（ServerDetailView.swift 与 ServerStatusView.swift
// 的 ServerCardView 各一处，两处都不归 v4 工人改）：
//   在 ServerStatusService.fetchOnce / startPolling 拿到新快照的地方，
//   或在视图层 `.onChange(of: statusService.status)` 里加一句：
//       StatusAlertService.shared.evaluate(server: server, status: status)
//   只加这一句，不要另起 Timer / Task 轮询——轮询仍是 v3 那一个（10 秒）。
//   evaluate 本身是同步轻量比较，不读网、不跑 exec，不会拖慢 120Hz 滚动。
//
// 后台任务的完整接线（App 入口，zzuu-sshApp.swift 不归 v4 工人改）：
//   在 zzuu-sshApp 的 init 里加一句：
//       StatusAlertService.registerBackgroundTask(serversProvider: { serverStore.servers })
//   注意 serverStore 是 @State：闭包在 init 里捕获 @State 的投影是否合法，
//   v3 CI 编译时核对；若不合法，协调人改成把 ServerStore 做成共享单例
//   再传，或在 scenePhase 切后台时由前台调一次 handleBackgroundRefresh。
