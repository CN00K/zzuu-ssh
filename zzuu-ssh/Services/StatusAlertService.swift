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

/// (第 18 轮 M01) 后台任务的过期标志盒子：expirationHandler 与两路无结构
/// 子任务都要读到同一份过期状态。`Task.isCancelled` 读的是当前任务自己
/// 的取消状态——`checkOneServerInBackground` 跑在无结构子任务里，读不
/// 到 workTask 的取消，R7 M-04(a) 的过期后守卫在 fetch 进行中时是瞎的。
/// 每轮后台任务新建一个盒子（不要做成服务上的单例状态，否则上一轮的过期
/// 会污染下一轮）；NSLock 守着，expirationHandler 写、workTask 与子任务读
/// （第 4 轮 C-03 修掉的正是跨队列普通 Bool 的数据竞争，不要用无锁 Bool）。
private final class ExpiryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var expired = false

    var isExpired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return expired
    }

    func expire() {
        lock.lock()
        defer { lock.unlock() }
        expired = true
    }
}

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
    /// (第 7 轮 H-01) 还要在 Info.plist 加 BGTaskSchedulerPermittedIdentifiers
    /// 列出这个 identifier，否则 register/submit 不会被系统接纳。
    static let backgroundTaskIdentifier = "me.zzuu.ssh.status-alert-refresh"

    /// 通知分类：点通知 / “查看服务器”动作都按 serverID 路由到详情页（第 7 轮 M-07）。
    static let notificationCategoryIdentifier = "zzuu-ssh.alert"

    /// 告警历史最多保留条数。
    static let maxHistoryCount = 50

    /// 后台任务单次最多跑多久（秒）：系统给的时间有限，超时前主动收尾。
    static let backgroundTimeBudgetSeconds: TimeInterval = 25

    /// 后台单台 exec 超时（秒，第 9 轮 M-04）：20 秒 → 10 秒。状态命令是
    /// 轻量命令，健康服务器握手 + top 通常 2–3 秒内回；10 秒仍留足余量，
    /// 死服务器只吃 10 秒，25 秒预算至少能覆盖 2 台死服务器 + 若干健康
    /// 服务器。只改后台调用方的参数，不动 exec 默认 600 秒。
    static let backgroundFetchTimeoutSeconds: Int64 = 10

    /// 后台并发路数（第 9 轮 M-04）：2 路。2 路并行时 25 秒预算可覆盖
    /// 约 4 台死服务器或更多健康服务器；再多则同时握手峰值与 radio
    /// 唤醒反而涨，且 BGTask 的 CPU 预算也有限。
    static let backgroundConcurrency = 2

    /// 投递等待总上限（秒，第 9 轮 L-04）：循环后等投递跑完不计预算，
    /// 多台同时超标时等待线性涨；总计超过 5 秒就不再等（跃迁已落盘，
    /// 下次不再推的风险与 H-02 同款，见循环后的注释）。
    static let backgroundDeliveryWaitBudgetSeconds: TimeInterval = 5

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
        // (第 7 轮 H-03) 恢复最近一次授权状态：后台启动与杀进程重进后
        // 内存值是 nil，持久化的值让 deliver 不用先等一次 IPC 也能判断。
        if let raw = defaults.object(forKey: Self.notificationStatusKey) as? Int,
           let status = UNAuthorizationStatus(rawValue: raw) {
            notificationStatus = status
        }
    }

    // MARK: - 前台检查（随 v3 轮询一起查，不另开轮询）

    /// 对一次 v3 状态快照做告警判断（调用方在每次轮询拿到快照后调一次）。
    /// - 读不到的指标（nil）不判断、不改跃迁状态；
    /// - 由正常变超标 → 记 triggered、推通知（或 App 内提示）；
    /// - 由超标恢复正常 → 只记 recovered，不推通知；
    /// - 一直超标 → 什么都不做（防刷屏）。
    /// 本函数是同步的（只做比较 + 写 UserDefaults），通知发送在 Task 里；
    /// 解析/exec 都不在这里，别在这里调 fetchOnce。
    /// (第 8 轮 H-02) 返回待投递的 Task：前台调用方直接丢弃（@discardableResult，
    /// 调完就走、不等 IPC）；后台路径 handleBackgroundRefresh 收集起来，
    /// 等投递跑完再 setTaskCompleted，否则通知可能根本没发出去。
    @discardableResult
    func evaluate(server: Server, status: ServerStatus) -> [Task<Void, Never>] {
        guard anyMetricEnabled else { return [] }
        var pendingDeliveries: [Task<Void, Never>] = []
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
                pendingDeliveries.append(deliver(record: record))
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
        return pendingDeliveries
    }

    /// 删服务器时清理它的告警状态（第 8 轮 L-03）：跃迁状态与历史记录
    /// 不随服务器走，否则 overThreshold 里的条目永久残留（无上限、无清理）、
    /// 已删服务器的历史还留在设置页里。clearHistory() 不动 overThreshold
    /// 是对的（清历史不该重置跃迁），这里是删服务器，两码事。
    /// 备份/云端是否带上跃迁状态是产品决策，本次不动：恢复备份后超标的
    /// 服务器会在第一次轮询时再推一次（已在报告里记为延期）。
    func removeServer(_ id: UUID) {
        overThreshold.removeValue(forKey: id)
        saveOverThreshold()
        history.removeAll { $0.serverID == id }
        saveHistory()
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
        let status = await UNUserNotificationCenter.current()
            .notificationSettings().authorizationStatus
        notificationStatus = status
        // (第 7 轮 H-03) 持久化最近一次授权状态（见 init 恢复）。
        UserDefaults.standard.set(status.rawValue, forKey: Self.notificationStatusKey)
    }

    /// 发一条触发通知：已授权 → 本地通知；未授权/被拒 → 只留 App 内横条。
    /// 注意：v3 CI 编译时核对 UNMutableNotificationContent /
    /// UNNotificationRequest 在 iOS 17 上的 API（本文件用的是
    /// 最常见的 add(_:) + timeInterval 触发器，0.1 秒后即发）。
    /// (第 7 轮 H-03) 以前只认内存里的 notificationStatus：后台启动与
    /// 杀进程重进后它是 nil，所有告警都只走 App 内横条、发不出通知。
    /// 现在 nil 时先刷新一次再判；授权状态同时持久化，下次启动直接可用。
    /// evaluate 仍是同步的（只做比较 + 写 UserDefaults），deliver 本身
    /// 不改签名，刷新与发送都在 Task 里，不在轮询 onChange 里同步等 IPC。
    /// (第 7 轮 L-07) .provisional 也放行（临时授权本来就该静默投递）；
    /// add 失败记日志，不再 try? 吞掉。
    /// (第 7 轮 M-07) 通知带 serverID（userInfo）与 threadIdentifier
    ///（按服务器分组），点通知后由 StatusAlertNotificationDelegate
    /// 路由到对应服务器详情页。
    /// (第 8 轮 H-02) deliver 返回它起的 Task：前台调用方丢弃（调完就走，
    /// 不等 IPC）；后台路径 handleBackgroundRefresh 收集起来，等投递跑完
    /// 再 setTaskCompleted——不等的话，setTaskCompleted 之后系统随时挂起
    /// 进程，Task 可能根本没跑过，而跃迁已落盘、下次不再推，这次告警就
    /// 永久丢了。实际工作在 deliverAsync 里，后台直接 await 它。
    private func deliver(record: StatusAlertRecord) -> Task<Void, Never> {
        Task { await deliverAsync(record: record) }
    }

    /// deliver 的实际工作（第 8 轮 H-02 从 Task 里抽出来）：刷新授权状态、
    /// 未授权留横条、已授权发通知。
    /// (第 8 轮 L-11) add 失败（系统限流等）时只记日志，这条告警就只剩
    /// 设置页的历史了；回落到 App 内横条（与未授权同款），下次打开 App
    /// 时用户至少能看到。
    private func deliverAsync(record: StatusAlertRecord) async {
        if notificationStatus == nil {
            await refreshNotificationStatus()
        }
        guard notificationStatus == .authorized || notificationStatus == .provisional else {
            // 未授权/被拒：只留 App 内横条，不弹授权框。
            latestInAppAlert = record
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "服务器告警"
        content.body = record.summary
        content.sound = .default
        content.userInfo = ["serverID": record.serverID.uuidString]
        content.threadIdentifier = record.serverID.uuidString
        content.categoryIdentifier = Self.notificationCategoryIdentifier
        let request = UNNotificationRequest(
            identifier: "zzuu-ssh-alert-\(record.id.uuidString)",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 0.1, repeats: false)
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            latestInAppAlert = record
            NSLog("StatusAlertService: 通知发送失败：%@", error.localizedDescription)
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
            // 第 4 轮审计 C-03：过期时直接收尾 + 取消检查任务。
            // 以前 expirationHandler 只置一个普通 Bool，600 秒 exec 卡住时
            // setTaskCompleted 永远调不到，系统会杀 App；且 expired 是跨队列
            // 读写的普通 Bool（数据竞争）。现在用 Task 取消代替 Bool：
            // 过期处理器直接 setTaskCompleted(false)（别等检查任务回来，
            // 它可能卡在 exec 里）；检查任务正常跑完时再 setTaskCompleted(true)。
            // 两处都调是系统可接受的（第二次是空操作），且过期后检查任务
            // 的 isCancelled 为真，不会再报成功。
            // (第 18 轮 M01) 但 `Task.isCancelled` 读的是当前任务自己的取消
            // 状态，checkOneServerInBackground 跑在无结构子任务里，读不到
            // workTask 的取消——过期标志改成每轮新建的锁守卫盒子，过期处理
            // 器置盒子，workTask 与子任务都读盒子（盒子不是单例，上一轮的
            // 过期不会污染下一轮）。
            var workTask: Task<Void, Never>?
            let expiryBox = ExpiryBox()
            refreshTask.expirationHandler = {
                expiryBox.expire()
                workTask?.cancel()
                refreshTask.setTaskCompleted(success: false)
            }
            workTask = Task { @MainActor in
                let servers = serversProviderBox?() ?? []
                await StatusAlertService.shared.handleBackgroundRefresh(
                    servers: servers,
                    isExpired: { expiryBox.isExpired }
                )
                // 跑完排下一次（不论成败都排，否则后台检查只跑一次就停）。
                StatusAlertService.shared.scheduleBackgroundRefresh()
                if !Task.isCancelled {
                    refreshTask.setTaskCompleted(success: true)
                }
            }
        }
    }

    /// registerBackgroundTask 存下的服务器提供方（App 级 ServerStore 的
    /// servers）。launchHandler 是非隔离闭包，取用时包在 Task { @MainActor }
    /// 里，所以这里用 nonisolated(unsafe) 存——v3 CI 编译时核对这个标注
    /// 在当前 Swift 版本下是否通过；若不通过，协调人改成由 App 入口
    /// 在 scenePhase 切后台时直接调 handleBackgroundRefresh 的方案。
    nonisolated(unsafe) private static var serversProviderBox: (@MainActor () -> [Server])?

    /// (第 7 轮 M-07) 通知点按路由的接线：delegate 是弱引用，用 static
    /// 持有防释放；分类里带一个“查看服务器”动作，点动作与点通知本体
    /// 都走 didReceive 同一路。App 启动早期调一次（zzuu-sshApp.init）。
    private static let notificationDelegate = StatusAlertNotificationDelegate()

    static func setupNotificationDelegate() {
        let center = UNUserNotificationCenter.current()
        center.delegate = notificationDelegate
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: notificationCategoryIdentifier,
                actions: [UNNotificationAction(identifier: "view-server", title: "查看服务器", options: [.foreground])],
                intentIdentifiers: [],
                options: []
            )
        ])
    }

    /// 安排下一次后台刷新（设置页改开关/阈值后、以及每次后台任务跑完
    /// 后调一次；系统不保证准时执行，只保证“尽力”）。
    /// 注意：v3 CI 编译时核对 BGAppRefreshTaskRequest 的 earliestBeginDate
    /// 用法；submit 失败时记日志，不崩。
    func scheduleBackgroundRefresh() {
        guard anyMetricEnabled else {
            // (第 7 轮 L-05) 开关全关时取消已排的请求，否则已提交的请求
            // 到点还会空跑一次拉起 App（跑完才因全关不再续排）。
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskIdentifier)
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        // (第 7 轮 L-09) submit 失败记日志（模拟器不支持、identifier 未许可、
        // 系统配额满都会走这里），不再 try? 吞掉；行为不变，仍不崩。
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            NSLog("StatusAlertService: 后台刷新排程失败（%@）：%@", Self.backgroundTaskIdentifier, error.localizedDescription)
        }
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
    /// 后台检查顺序（第 9 轮 M-04）：曾超标未恢复的最先，其次最近一次
    /// 轮询在线的，再次从未连通/不可达的；组内保持 ServerStore 的顺序
    /// （group、name，`sorted` 是稳定的）。不可达的放最后而不是跳过——
    /// 跳过会漏掉“恢复上线后超标”的首次发现。
    private func backgroundCheckOrder(of server: Server) -> Int {
        if overThreshold[server.id]?.isEmpty == false { return 0 }
        if server.lastKnownReachable { return 1 }
        return 2
    }

    /// 后台查一台服务器（第 9 轮 M-04：原 handleBackgroundRefresh 循环体
    /// 纯移出来，供两路并发复用；行为一字未改——成功写缓存 + evaluate，
    /// 失败记离线；返回该台 evaluate 触发的待投递 Task）。
    /// fetchOnce 必须传 forceRefresh: true——快照缓存是跨实例共享的
    /// 静态字典（M-01），新服务也会读到；后台查的是“现在是否超标”，
    /// 不能拿前台 10 秒内的缓存快照当本次结果。
    /// 调用方在 fetch 后补一次过期检查（原循环体里的那一次，照搬）。
    private func checkOneServerInBackground(server: Server, isExpired: @escaping () -> Bool) async -> [Task<Void, Never>] {
        let service = ServerStatusService()
        // (第 7 轮 M-04) 后台路径 exec 超时：第 9 轮 M-04 从 20 秒改到
        // 10 秒（见 backgroundFetchTimeoutSeconds 的注释）。
        await service.fetchOnce(server: server, timeoutSeconds: Self.backgroundFetchTimeoutSeconds, forceRefresh: true)
        // (第 7 轮 M-04) fetchOnce 回来后补一次过期检查：过期回调
        // 已经 setTaskCompleted(false) 之后，evaluate 不应再执行并推通知。
        if isExpired() { return [] }
        if let status = service.status {
            // (第 7 轮 M-01) 后台查完写一份小组件缓存：后台是唯一“用户
            // 不打开 App 也能刷新状态”的路径，不写缓存小组件就一直是旧数。
            // reachable 直接写 true：刚跑通一次 exec，必定在线
            //（第 8 轮 M-01 起 fetchOnce 成功时也会写 lastKnownReachable，
            // 这里仍直接写 true，与原来一致，不依赖模型字段）。
            WidgetServerCache.record(WidgetServerSnapshot(
                id: server.id, name: server.displayTitle,
                host: server.host, port: server.port,
                reachable: true,
                cpuPercent: status.cpuPercent,
                memoryPercent: status.memoryPercent,
                memoryUsedMB: status.memoryUsedMB,
                memoryTotalMB: status.memoryTotalMB,
                diskPercent: status.diskPercentComputed,
                diskUsedGB: status.diskUsedGB,
                diskTotalGB: status.diskTotalGB,
                updatedAt: status.updatedAt))
            return evaluate(server: server, status: status)
        } else {
            // 失败时不记告警、不改跃迁状态：连不上不是超标，别把断网
            // 报成 CPU 告警；但要记一笔离线（第 7 轮 M-01），否则小组件
            // 一直显示“在线 + 旧数值”。service 是每台现建的，status 为
            // nil 即本次失败（fetchOnce 失败时保留旧快照，但现建的没有旧快照）。
            WidgetServerCache.recordOffline(serverID: server.id, name: server.displayTitle, host: server.host, port: server.port)
            return []
        }
    }

    func handleBackgroundRefresh(servers: [Server], isExpired: @escaping () -> Bool) async {
        guard anyMetricEnabled, !servers.isEmpty else { return }
        let start = Date()
        // (第 8 轮 H-02) 各台 evaluate 触发的待投递 Task：循环结束后再等
        // 它们跑完（见循环后），不等就 setTaskCompleted 的话通知可能丢。
        var pendingDeliveries: [Task<Void, Never>] = []
        // (第 9 轮 M-04) 排序 + 两路并发 + 预算门：以前是串行、无优先级，
        // 第一台死服务器吃满 20 秒后剩下的全跳过。单台 fetch 的本体在
        // checkOneServerInBackground 里。
        // 预算门：剩余时间 < 单台超时（10 秒）就不开新 fetch，留时间给
        // 投递等待与 setTaskCompleted；以前的“超过 25 秒才 break”是
        // 事后检查，新 fetch 可能在 24 秒才开、拖到 34 秒才回。
        func budgetAllowsNewFetch() -> Bool {
            Date().timeIntervalSince(start) + TimeInterval(Self.backgroundFetchTimeoutSeconds) <= Self.backgroundTimeBudgetSeconds
        }
        // 两路并发：每路一个无结构 Task（在 @MainActor 上下文创建，继承
        // MainActor 隔离；结构化 TaskGroup 的子任务是 @Sendable、不继承
        // actor 隔离，调 evaluate / fetchOnce 要额外跳 actor，不如直接
        // 用 Task）。exec 本身走 NIO event loop，await 时主线程空出来，
        // 两路的网络工作是真并行的。
        let ordered = servers.sorted { backgroundCheckOrder(of: $0) < backgroundCheckOrder(of: $1) }
        var nextIndex = 0
        var running: [Task<[Task<Void, Never>], Never>] = []
        func startOne() {
            guard nextIndex < ordered.count else { return }
            let server = ordered[nextIndex]
            nextIndex += 1
            running.append(Task { [weak self] in
                guard let self else { return [] }
                return await self.checkOneServerInBackground(server: server, isExpired: isExpired)
            })
        }
        // 先起两路（预算门与过期检查都过才起）。
        while running.count < Self.backgroundConcurrency, !isExpired(), budgetAllowsNewFetch() {
            startOne()
            if nextIndex >= ordered.count { break }
        }
        // 等任意一路跑完就补一路，直到排完或预算门关上；跑完的那路
        // 已不在 running 里（removeFirst 拿走的就是等的那一路）。
        while !running.isEmpty {
            if isExpired() {
                for task in running { task.cancel() }
                break
            }
            let deliveries = await running.removeFirst().value
            pendingDeliveries += deliveries
            if isExpired() {
                for task in running { task.cancel() }
                break
            }
            while running.count < Self.backgroundConcurrency, !isExpired(), budgetAllowsNewFetch() {
                startOne()
                if nextIndex >= ordered.count { break }
            }
        }
        // (第 8 轮 H-02) 等投递跑完再收尾：deliver 的 Task 是无结构任务，
        // 不等它，调用方（registerBackgroundTask 的 workTask）随后就调
        // scheduleBackgroundRefresh + setTaskCompleted(true)，系统随时挂起
        // 进程，通知可能根本没发出去，而跃迁已落盘、下次不再推。
        // 只等“未过期”的情况：过期回调已调 setTaskCompleted(false)，再等
        // 也没意义，直接返回让系统收尾；等待中途过期了也停，不拖收尾。
        // 需真机验证：`await task.value` 在 workTask 被取消时是否会提前
        // 结束——投递本身只是两次快速调用（读授权状态 + add），正常几毫秒
        // 内跑完，即使取消穿不进来，拖住的时间也有限。
        // (第 9 轮 L-04) 等待总计不超过 5 秒：多台同时超标时等待线性涨，
        // 拖过系统期限反而丢；5 秒内没跑完的投递直接放弃（跃迁已落盘，
        // 下次不再推——与 H-02“不等就丢”是同一风险，只是把无上限的等
        // 收了个口；正常投递几毫秒内跑完，5 秒只在异常时才咬到）。
        if !isExpired() {
            let waitDeadline = Date(timeIntervalSinceNow: Self.backgroundDeliveryWaitBudgetSeconds)
            for task in pendingDeliveries {
                if isExpired() || Date() > waitDeadline { break }
                await task.value
            }
        }
    }

    // MARK: - 持久化

    private func addHistory(_ record: StatusAlertRecord) {
        history.insert(record, at: 0)
        if history.count > Self.maxHistoryCount {
            history = Array(history.prefix(Self.maxHistoryCount))
        }
        saveHistory()
    }

    /// 历史落盘（addHistory 与 removeServer 共用）。
    private func saveHistory() {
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
    /// 最近一次通知授权状态的持久化键（第 7 轮 H-03）。
    private static let notificationStatusKey = "zzuu-ssh.alert.notificationStatus"
}

// MARK: - 通知点按路由（第 7 轮 M-07）

/// 点通知进 App 时打开对应服务器详情页。
/// delegate 必须在启动早期设置（zzuu-sshApp.init 调
/// StatusAlertService.setupNotificationDelegate()），后台启动的 App
/// 也要能接住。路由走 DeepLinkStore.pendingServerID 同款路径，
/// 消费时过同一把锁校验（第 3 轮 S-03），不另起炉灶。
/// 注意：这里只实现 didReceive（点按路由）；不实现 willPresent，
/// 前台触发的告警仍保持今天的行为（只记历史、不弹横幅）。
final class StatusAlertNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // 系统回调线程无保证，赋值包进 MainActor；消费在列表页 onAppear /
        // onChange 里，晚一拍不影响。
        Task { @MainActor in
            if let idString = response.notification.request.content.userInfo["serverID"] as? String,
               let id = UUID(uuidString: idString) {
                DeepLinkStore.shared.pendingServerID = id
            }
        }
        completionHandler()
    }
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
