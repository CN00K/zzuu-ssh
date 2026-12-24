//  zzuu-ssh — 服务器状态服务（v3）：定期查 CPU / 内存 / 磁盘
//
//  一次 exec 跑一条组合命令（/proc/stat + free + /proc/meminfo + df），
//  三段输出按标记切开、分别解析；解析失败的段只记“未知”，不抛错、不崩。
//  exec 与解析都在后台线程（exec 走 NIO event loop；解析走 Task.detached），
//  主线程只收结果写 UI。轮询基础 10 秒一次（失败退避、低电量放宽，
//  第 9 轮 H-01 + L-01），详情页打开时开始、离开时停掉；切后台也停（H-02）。

import Foundation

// MARK: - 状态

/// 一次状态快照：任一段解析失败对应字段就是 nil，UI 显示“未知”。
struct ServerStatus: Equatable {
    /// CPU 使用率 0–100（第 5 轮 H2）：/proc/stat 累计 jiffies 与上一
    /// 采样差分算出；首采（无上一采样）为 nil，UI 显示“未知/采样中”，
    /// 不拿开机至今的平均值冒充当前使用率（旧 top -bn1 首帧正是开机均值）。
    var cpuPercent: Double?
    /// /proc/stat 累计总 / 空闲 jiffies（差分用，口径同 netRxBytesTotal）。
    var cpuTotalJiffies: Double? = nil
    var cpuIdleJiffies: Double? = nil
    /// 内存已用 MB；free / /proc/meminfo 都读不到时为 nil。
    var memoryUsedMB: Double?
    /// 内存总量 MB。
    var memoryTotalMB: Double?
    /// 磁盘已用 GB（`df -k /` 的 Used 列）。
    var diskUsedGB: Double?
    /// 磁盘总量 GB。
    var diskTotalGB: Double?
    /// 磁盘使用率 0–100（df 的 Use% 列）；读不到时为 nil。
    var diskPercent: Double?
    /// 磁盘可用 GB（df 的 Available 列）；读不到时为 nil。
    var diskAvailableGB: Double? = nil
    /// CPU 核数（nproc）；读不到时为 nil。
    var cpuCoreCount: Int? = nil
    /// 负载 1/5/15 分钟（/proc/loadavg）；读不到时为 nil。
    var load1: Double? = nil
    var load5: Double? = nil
    var load15: Double? = nil
    /// 在线时长秒（/proc/uptime）；读不到时为 nil。
    var uptimeSeconds: Double? = nil
    /// 网卡累计收/发字节（/proc/net/dev，非 lo 合计）；速率差分用。
    var netRxBytesTotal: Double? = nil
    var netTxBytesTotal: Double? = nil
    /// 网络下行/上行速率 B/s：与上一采样差分，首采/计数回退时为 nil
    /// （UI 显示“采样中”，不猜 0）。
    var netRxBytesPerSec: Double? = nil
    var netTxBytesPerSec: Double? = nil
    /// os-release 识别（系统图标用）：ID / NAME / VERSION_ID / PRETTY_NAME。
    var osID: String? = nil
    /// os-release ID_LIKE（空格分隔的近亲发行版，第 5 轮 L4）：ID 认不出时
    /// 图标按它兜底；不覆盖精确 ID（包管理器选择靠 ID，见 mergeDistro）。
    var osIDLike: String? = nil
    var osName: String? = nil
    var osVersion: String? = nil
    var osPrettyName: String? = nil
    /// 本次快照时间。
    var updatedAt: Date

    /// 是否至少采到一项真实数据（第 5 轮 M2）：全 nil 的快照不算成功。
    /// CPU 首采只有累计 jiffies、cpuPercent 为 nil，也算采到了。
    var hasAnyMetric: Bool {
        cpuTotalJiffies != nil || memoryTotalMB != nil || diskTotalGB != nil
            || cpuCoreCount != nil || load1 != nil || uptimeSeconds != nil
            || netRxBytesTotal != nil || osID != nil || osName != nil
    }

    var memoryPercent: Double? {
        guard let used = memoryUsedMB, let total = memoryTotalMB, total > 0 else { return nil }
        // (第 8 轮 L-02) 夹到 0...100：远端输出异常（如 MemAvailable >
        // MemTotal 时已用为负）时不把负数/超 100 的值送进告警判断；
        // 与 CPU 差分同款处理（CPU 早就夹了，内存/磁盘之前没夹）。
        return max(0, min(100, used / total * 100))
    }

    var diskPercentComputed: Double? {
        if let diskPercent { return max(0, min(100, diskPercent)) }
        guard let used = diskUsedGB, let total = diskTotalGB, total > 0 else { return nil }
        return max(0, min(100, used / total * 100))
    }
}

/// 状态拉取的本地失败（第 5 轮 M2）：exec 有输出但拿不到任何状态。
private enum StatusFetchError: LocalizedError {
    case emptyOutput
    var errorDescription: String? {
        "服务器返回的状态数据为空或不完整"
    }
}

// MARK: - 服务

/// @Observable + @MainActor：UI 直接读 status / isLoading / errorMessage。
/// 网络与解析不在主线程（见 fetchOnce）。
@Observable
@MainActor
final class ServerStatusService {
    /// 最新快照；从未成功过为 nil。
    var status: ServerStatus?
    /// 只有第一次拉取时为 true；轮询刷新不闪 loading。
    var isLoading = false
    /// 最近一次失败的中文原因；成功后清空。
    var errorMessage: String?
    /// 最近采样历史（卡片折线用）：只在内存里，最多 60 点，
    /// 离开页面停轮询后不再增长；不落盘。
    var history: [ServerStatus] = []

    private var pollTask: Task<Void, Never>?
    /// 当前轮询绑定的服务器 id（第 10 轮 M10）：startPolling 换台时先停旧路，
    /// 不能因 pollTask 非 nil 直接 return、让旧台的轮询继续跑。
    private var pollingServerID: UUID?
    /// 最近一次失败是否为凭据/指纹类（第 5 轮 M3）：这类错误重试不会自愈，
    /// 只会反复撞认证（有 fail2ban 封 IP 的风险），间隔拉长到 5 分钟封顶
    /// 并在 errorMessage 标明；网络类错误才走常规退避。成功即清。
    private var lastFailureWasCredentialClass = false
    /// 凭据/指纹类失败的重试间隔（秒，封顶值）。
    static let credentialFailureIntervalSeconds: UInt64 = 300

    /// 轮询间隔（秒）：列表卡片维持 10 秒；详情页传 3 秒（见 startPolling）。
    static let pollIntervalSeconds: UInt64 = 10
    /// 本实例的轮询间隔：startPolling 时定，默认 10 秒。
    private var baseIntervalSeconds: UInt64 = ServerStatusService.pollIntervalSeconds

    /// 前台轮询的单次超时（秒，第 9 轮 H-01）：以前走 exec 默认 600 秒，
    /// 死服务器挂起时单路卡 600 秒、循环串行、整张卡无新快照；30 秒是
    /// 折中值（慢服务器实测后可再调，需真机验证）。后台路径另传 10 秒
    /// （M-04），QuickInstall / Tmux / 进程列表等长命令不走轮询，
    /// 仍用 exec 默认 600 秒，不动。
    static let foregroundTimeoutSeconds: Int64 = 30

    /// 连续失败次数（第 9 轮 H-01）：成功一次清零；只影响本实例的
    /// 睡眠间隔，不进持久化。
    private var consecutiveFailures = 0

    /// 当前轮询间隔（秒，第 9 轮 H-01 + L-01）：连续失败退避
    /// 10 → 30 → 60 秒封顶；低电量模式下不低于 30 秒。
    private var currentPollIntervalSeconds: UInt64 {
        // (第 5 轮 M3) 凭据/指纹类：5 分钟封顶，不按网络退避节奏撞认证；
        // 用户修好凭据/确认指纹后最迟 5 分钟自愈，离开重进页面立即重试。
        if lastFailureWasCredentialClass {
            return Self.credentialFailureIntervalSeconds
        }
        let backoff: UInt64
        switch consecutiveFailures {
        case 0: backoff = baseIntervalSeconds
        case 1: backoff = max(baseIntervalSeconds, 10)
        default: backoff = 60
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            return max(backoff, 30)
        }
        return backoff
    }

    /// 跨实例共享的快照缓存（第 9 轮 M-01 的最小绕法）：详情页与卡片墙
    /// 各有一个 ServerStatusService，同一台服务器会被两路同时查；后到的
    /// 一路直接用 10 秒内的快照，不再发一次 exec。只在 @MainActor 上读写
    /// （本服务是 @MainActor），无锁。真正的共享轮询中心（订阅计数、
    /// 连接复用）是结构性改动，延期——缓存只消灭重复的 exec，不改生命周期。
    private static var sharedSnapshotCache: [UUID: ServerStatus] = [:]

    /// 删服务器时清掉该台的缓存条目（ServerStore.delete 调），否则
    /// 同 id 的条目永久留在静态字典里。
    static func dropCachedSnapshot(for serverID: UUID) {
        sharedSnapshotCache.removeValue(forKey: serverID)
    }

    init() {}

    /// 轮询代次：每次 startPolling/stopPolling 加 1；在途的旧 fetch
    /// 返回后先核对代次，过期了就丢弃结果，不写 status（第 4 轮审计 C-04：
    /// stopPolling 只 cancel 句柄，正在跑的 exec 停不掉，重进会跑起两路
    /// 轮询，旧快照盖新快照；旧路 defer 清 isLoading 也会在新路仍在拉取
    /// 时把 loading 熄掉）。
    private var pollGeneration = 0

    /// 本实例上次查的服务器：视图复用换了服务器时清旧状态/历史，
    /// 网络速率不跨机差分、折线不串台。
    private var boundServerID: UUID?

    /// 拉一次（不轮询）。抛错时 errorMessage 置中文原因，status 保持上一次的值。
    /// forceRefresh（第 9 轮 M-01）：后台路径传 true——后台查的是“现在是否超标”，
    /// 不能拿前台 10 秒内的缓存快照当本次结果；前台轮询默认 false，走缓存去重。
    func fetchOnce(server: Server, timeoutSeconds: Int64? = nil, forceRefresh: Bool = false) async {
        await fetchOnce(server: server, generation: pollGeneration, timeoutSeconds: timeoutSeconds, forceRefresh: forceRefresh)
    }

    private func fetchOnce(server: Server, generation: Int, timeoutSeconds: Int64? = nil, forceRefresh: Bool = false) async {
        if boundServerID != server.id {
            boundServerID = server.id
            status = nil
            history = []
            consecutiveFailures = 0
            lastFailureWasCredentialClass = false
        }
        if status == nil { isLoading = true }
        defer { if generation == pollGeneration { isLoading = false } }
        // (第 9 轮 M-01) 缓存命中：10 秒内的快照直接用，不发 exec；缓存命中
        // 本身就是“10 秒内刚连通过”的证据，退避计数清零（H-01），reachable
        // 也按成功写（只在值变了时写，L-03）。
        if !forceRefresh, let cached = Self.sharedSnapshotCache[server.id],
           Date().timeIntervalSince(cached.updatedAt) < Double(baseIntervalSeconds) {
            guard generation == pollGeneration else { return }
            status = cached
            appendHistory(cached)
            mergeDistro(into: server, from: cached)
            errorMessage = nil
            consecutiveFailures = 0
            lastFailureWasCredentialClass = false
            if server.lastKnownReachable != true { server.lastKnownReachable = true }
            return
        }
        do {
            let (output, _) = try await SSHConnectionManager.shared.exec(
                server: server,
                command: Self.statusCommand,
                timeoutSeconds: timeoutSeconds
            )
            // 解析放后台线程（.utility），输出只有几 KB，但规矩照做。
            var parsed = await Task.detached(priority: .utility) {
                Self.parse(output: output)
            }.value
            // 旧代的 fetch 回来了：丢弃，不写 status（C-04）。
            guard generation == pollGeneration else { return }
            // (第 5 轮 M2) exec 跑通不等于拿到状态：输出缺 __ZZUU_END__
            // 标记（截断/远端 shell 异常）或全部字段为 nil 时按失败处理，
            // 不报在线、不写缓存/历史——旧写法会把空快照当成功，
            // lastKnownReachable 误报 true、告警也拿空值判断。
            let hasEndMarker = output.components(separatedBy: "\n").contains {
                $0.trimmingCharacters(in: .whitespacesAndNewlines) == "__ZZUU_END__"
            }
            guard hasEndMarker, parsed.hasAnyMetric else {
                throw StatusFetchError.emptyOutput
            }
            // 上一采样取本实例与共享缓存里较新的一份（另一路可能刚采过）。
            let previous = [status, Self.sharedSnapshotCache[server.id]]
                .compactMap { $0 }
                .max { $0.updatedAt < $1.updatedAt }
            if let previous {
                let dt = parsed.updatedAt.timeIntervalSince(previous.updatedAt)
                // (第 5 轮 H2) CPU：/proc/stat 累计 jiffies 差分。首采、
                // 计数回退（重启）、间隔过长（停轮询后重进，差分是长时段
                // 均值、冒充当前值）时留 nil 显示“未知/采样中”，不假报。
                if dt > 0, dt <= 300,
                   let total = parsed.cpuTotalJiffies, let prevTotal = previous.cpuTotalJiffies,
                   let idle = parsed.cpuIdleJiffies, let prevIdle = previous.cpuIdleJiffies {
                    let totalDiff = total - prevTotal
                    let idleDiff = idle - prevIdle
                    if totalDiff > 0, idleDiff >= 0, idleDiff <= totalDiff {
                        parsed.cpuPercent = max(0, min(100, (1 - idleDiff / totalDiff) * 100))
                    }
                }
                // 网络速率：与上一采样的累计计数差分；首采、计数回退
                // （重启/网卡重置）或间隔太短时留 nil。
                if dt > 0.5 {
                    if let rx = parsed.netRxBytesTotal, let prevRx = previous.netRxBytesTotal, rx >= prevRx {
                        parsed.netRxBytesPerSec = (rx - prevRx) / dt
                    }
                    if let tx = parsed.netTxBytesTotal, let prevTx = previous.netTxBytesTotal, tx >= prevTx {
                        parsed.netTxBytesPerSec = (tx - prevTx) / dt
                    }
                }
            }
            // (第 9 轮 M-01) 成功即写缓存，供另一路（详情页/卡片墙）去重。
            Self.sharedSnapshotCache[server.id] = parsed
            status = parsed
            appendHistory(parsed)
            mergeDistro(into: server, from: parsed)
            errorMessage = nil
            // (第 9 轮 H-01) 成功一次退避清零。
            consecutiveFailures = 0
            lastFailureWasCredentialClass = false
            // (第 8 轮 M-01) 轮询成功即在线：以前 fetchOnce 从不更新
            // lastKnownReachable，它只由终端连接写——一台服务器只要曾经
            // 终端连通过一次，reachable 就永远是 true，哪怕之后轮询失败
            // 几小时；反之从没开过终端的服务器，轮询成功再多次，列表状态点
            // 与小组件也一直显示不可达。只写内存字段、不 save：10 秒一次
            // 的轮询不值得每次落盘，下次轮询会重新写；终端连接的
            // touchConnected 仍负责持久化。
            // (第 9 轮 L-03) 只在值变了时写：以前每 10 秒写一次，@Model
            // 属性的写会脏标记 ModelContext，顺带触发列表行观察刷新；
            // 同值重写没有意义。
            if server.lastKnownReachable != true { server.lastKnownReachable = true }
        } catch {
            // 连不上 / 超时：保留上一次快照，只报错，不崩。
            guard generation == pollGeneration else { return }
            // (第 5 轮 M3) 分清失败类别：凭据/指纹类重试不会自愈，
            // 标明并拉长间隔（见 currentPollIntervalSeconds）；网络类
            // （连接失败/超时/通道异常/空输出）才走常规退避。
            lastFailureWasCredentialClass = Self.isCredentialClassError(error)
            errorMessage = lastFailureWasCredentialClass
                ? error.localizedDescription + "（凭据或指纹问题，已改为每 5 分钟重试一次，请检查服务器设置）"
                : error.localizedDescription
            // (第 9 轮 H-01) 本代失败才计退避：旧代的失败到不了这里（C-04）。
            consecutiveFailures += 1
            // (第 8 轮 M-01) 同上：轮询失败即本次不可达，状态点与小组件
            // 跟着变灰；只写内存，不 save。
            // (第 9 轮 L-03) 只在值变了时写，见上面。
            if server.lastKnownReachable != false { server.lastKnownReachable = false }
        }
    }

    /// 凭据/指纹类错误判定（第 5 轮 M3）：无凭据、钥匙串未解锁、私钥
    /// 不支持、指纹未知/不匹配、认证失败——重试同一凭据不会自愈。
    /// 其余（连接失败/超时/通道/请求/空输出）按网络类退避。
    private static func isCredentialClassError(_ error: Error) -> Bool {
        guard let sshError = error as? SSHConnectionError else { return false }
        switch sshError {
        case .noCredentials, .keychainLocked, .unsupportedKey,
             .hostKeyMismatch, .unknownHostKey, .authenticationFailed:
            return true
        case .connectionFailed, .channelFailed, .requestFailed, .timeout:
            return false
        }
    }

    /// 历史点：同时间戳不重复入列，最多留 60 点（折线数据量小，滚动不卡）。
    private func appendHistory(_ snapshot: ServerStatus) {
        if history.last?.updatedAt == snapshot.updatedAt { return }
        history.append(snapshot)
        if history.count > 60 { history.removeFirst(history.count - 60) }
    }

    /// 拉状态时顺带识别到系统，就回写进现有 environmentSnapshotJSON 缓存
    /// （保留已装软件等旧字段）；只在识别结果变了时写，避免每轮脏标记。
    /// 只写内存字段不强制落盘（同 lastKnownReachable 的口径），详情页
    /// 环境检测刷新时会一并落盘。
    private func mergeDistro(into server: Server, from status: ServerStatus) {
        guard status.osID != nil || status.osName != nil || status.osIDLike != nil else { return }
        var snapshot = EnvironmentSnapshot.decode(json: server.environmentSnapshotJSON)
            ?? EnvironmentSnapshot()
        // 先算合并结果再比：本轮解析缺字段时保留旧值，合并后与旧快照
        // 相同就直接返回，避免每轮重写模型、顶掉「检测于」时间。
        // (第 5 轮 L4) ID 缺失时才用 ID_LIKE 首词兜底；有精确 ID 绝不覆盖
        //（snapshot.id 是包管理器选择的依据，覆盖会丢信息且与环境检测
        // 刷新来回翻写）。
        let mergedID = status.osID
            ?? status.osIDLike?.split(separator: " ").first.map { String($0).lowercased() }
            ?? snapshot.id
        let mergedOS = status.osName ?? snapshot.os
        let mergedVersion = status.osVersion ?? snapshot.version
        let mergedPrettyName = status.osPrettyName ?? snapshot.prettyName
        guard snapshot.id != mergedID || snapshot.os != mergedOS
                || snapshot.version != mergedVersion
                || snapshot.prettyName != mergedPrettyName else { return }
        snapshot.id = mergedID
        snapshot.os = mergedOS
        snapshot.version = mergedVersion
        snapshot.prettyName = mergedPrettyName
        if let json = snapshot.encode() {
            server.environmentSnapshotJSON = json
            server.environmentUpdatedAt = Date()
        }
    }

    /// 开始轮询：先拉一次，之后按当前间隔拉一次（基础 10 秒，失败退避、
    /// 低电量放宽，第 9 轮 H-01 + L-01）。重复调用不重复起任务。
    /// 轮询 Task 只弱持有 self：调用方（详情页 / 卡片）离开时调 stopPolling；
    /// 万一没调，self 释放后下一轮循环条件即失败、任务自己退出，不会
    /// 一直拿着已释放的服务轮询下去。
    /// intervalSeconds：列表卡片默认 10 秒；详情页传 3 秒看折线动起来。
    func startPolling(server: Server, intervalSeconds: UInt64 = ServerStatusService.pollIntervalSeconds) {
        // (第 10 轮 M10) 已在轮询另一台：先停旧路再起新路。旧写法
        // pollTask 非 nil 直接 return，视图复用换台后仍在查旧服务器。
        if pollTask != nil, pollingServerID != server.id {
            stopPolling()
        }
        guard pollTask == nil else { return }
        baseIntervalSeconds = max(1, intervalSeconds)
        pollingServerID = server.id
        lastFailureWasCredentialClass = false
        pollGeneration += 1
        let generation = pollGeneration
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let interval: UInt64
                do {
                    // (第 5 轮 M1) 强引用只活在这一轮 fetch 的作用域内：
                    // sleep 在作用域外，等待期间不强持 self，视图释放后
                    // 服务能正常析构，任务睡醒发现 self 没了就退出。
                    // 旧写法 while let self 把强引用带过整个 sleep。
                    guard let self else { return }
                    // (第 9 轮 H-01) 前台轮询显式传短超时：建连+执行总计
                    // 30 秒，不再是 exec 默认 600 秒（总计语义不变）。
                    await self.fetchOnce(server: server, generation: generation, timeoutSeconds: Self.foregroundTimeoutSeconds)
                    // 间隔每轮重算：低电量模式中途打开/关闭、失败计数
                    // 与凭据类标记变化都会在下一轮生效。
                    interval = self.currentPollIntervalSeconds
                }
                try? await Task.sleep(nanoseconds: interval * 1_000_000_000)
            }
        }
    }

    /// 停掉轮询（详情页离开时调）。正在跑的一次 exec 不强制中断，
    /// 等它自己回来（前台轮询 30 秒超时兜底，后台 10 秒；exec 默认
    /// 600 秒只留给长命令）。代次加 1：在途的旧 fetch 回来后代次对不上，
    /// 丢弃结果（C-04）。
    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        pollingServerID = nil
        pollGeneration += 1
    }

    // MARK: - 命令与解析（纯函数，可单测）

    /// 一条组合命令：三段各有标记，任何一段命令不存在（如 free 缺失）
    /// 都不影响其他段（2>/dev/null 吃掉报错）。
    /// 注意：`free` 在极简镜像里可能没有，靠 /proc/meminfo 兜底。
    /// (第 5 轮 L4) 先 export LC_ALL=C：远端 locale 非英文时 free/df 的
    /// 表头与数字格式（小数逗号）会变，解析按英文口径写，必须钉死。
    /// (第 5 轮 H2) CPU 读 /proc/stat 首行累计 jiffies 差分，不再用
    /// top -bn1（首帧是开机至今均值，不是当前使用率）。
    static let statusCommand = [
        "export LC_ALL=C",
        "echo __ZZUU_CPU__",
        "head -n 1 /proc/stat 2>/dev/null",
        "echo __ZZUU_MEM__",
        "free -m 2>/dev/null",
        "echo __ZZUU_MEMINFO__",
        "cat /proc/meminfo 2>/dev/null | head -n 5",
        "echo __ZZUU_DISK__",
        "df -kP / 2>/dev/null",
        "echo __ZZUU_CORES__",
        "nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null",
        "echo __ZZUU_LOAD__",
        "cat /proc/loadavg 2>/dev/null",
        "echo __ZZUU_UPTIME__",
        "cat /proc/uptime 2>/dev/null",
        "echo __ZZUU_NET__",
        "cat /proc/net/dev 2>/dev/null",
        "echo __ZZUU_OS__",
        "cat /etc/os-release 2>/dev/null",
        "echo __ZZUU_END__",
    ].joined(separator: "; ")

    /// 按标记切段解析；任一段失败只让对应字段为 nil。
    nonisolated static func parse(output: String) -> ServerStatus {
        var cpuTotal: Double?
        var cpuIdle: Double?
        var memUsed: Double?
        var memTotal: Double?
        var diskUsed: Double?
        var diskTotal: Double?
        var diskPercent: Double?
        var diskAvailable: Double?

        let sections = splitSections(output)
        if let cpuText = sections["__ZZUU_CPU__"] {
            (cpuTotal, cpuIdle) = parseProcStat(cpuText)
        }
        if let memText = sections["__ZZUU_MEM__"] {
            (memUsed, memTotal) = parseFree(memText)
        }
        if (memUsed == nil || memTotal == nil),
           let meminfo = sections["__ZZUU_MEMINFO__"] {
            (memUsed, memTotal) = parseMeminfo(meminfo)
        }
        if let diskText = sections["__ZZUU_DISK__"] {
            (diskUsed, diskTotal, diskPercent, diskAvailable) = parseDF(diskText)
        }
        let cores = sections["__ZZUU_CORES__"].flatMap { parseCores($0) }
        let loads = sections["__ZZUU_LOAD__"].map { parseLoad($0) } ?? (nil, nil, nil)
        let uptime = sections["__ZZUU_UPTIME__"].flatMap { parseUptime($0) }
        let net = sections["__ZZUU_NET__"].map { parseNetDev($0) } ?? (nil, nil)
        let os = sections["__ZZUU_OS__"].map { parseOSRelease($0) }
        return ServerStatus(
            // cpuPercent 由 fetchOnce 与上一采样差分后填（H2），parse 只给原料。
            cpuPercent: nil,
            cpuTotalJiffies: cpuTotal,
            cpuIdleJiffies: cpuIdle,
            memoryUsedMB: memUsed,
            memoryTotalMB: memTotal,
            diskUsedGB: diskUsed,
            diskTotalGB: diskTotal,
            diskPercent: diskPercent,
            diskAvailableGB: diskAvailable,
            cpuCoreCount: cores,
            load1: loads.0,
            load5: loads.1,
            load15: loads.2,
            uptimeSeconds: uptime,
            netRxBytesTotal: net.0,
            netTxBytesTotal: net.1,
            osID: os?.id,
            osIDLike: os?.idLike,
            osName: os?.name,
            osVersion: os?.version,
            osPrettyName: os?.prettyName,
            updatedAt: Date()
        )
    }

    /// 按 `__ZZUU_XXX__` 标记切段：标记行本身不进内容。
    private nonisolated static func splitSections(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        var current: String?
        var buffer: [String] = []
        func flush() {
            if let key = current {
                result[key] = buffer.joined(separator: "\n")
            }
        }
        for line in output.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("__ZZUU_") && trimmed.hasSuffix("__") {
                flush()
                current = trimmed
                buffer = []
            } else if current != nil {
                buffer.append(line)
            }
        }
        flush()
        return result
    }

    /// /proc/stat 首行累计 jiffies（第 5 轮 H2）：
    /// "cpu user nice system idle iowait irq softirq steal guest guest_nice"。
    /// 返回（总, 空闲）：总 = 前 8 列和（guest/guest_nice 已含在 user/nice
    /// 里，不重复计）；空闲 = idle + iowait。使用率由 fetchOnce 两次采样
    /// 差分算，parse 本身不算百分比。列数不足/负数/非有限一律 (nil, nil)。
    private nonisolated static func parseProcStat(_ text: String) -> (Double?, Double?) {
        for line in text.components(separatedBy: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.first == "cpu", fields.count >= 5 else { continue }
            var values: [Double] = []
            for field in fields.dropFirst().prefix(8) {
                guard let v = Double(field), v.isFinite, v >= 0 else { return (nil, nil) }
                values.append(v)
            }
            guard values.count >= 4 else { return (nil, nil) }
            let total = values.reduce(0, +)
            let idle = values[3] + (values.count > 4 ? values[4] : 0)
            guard total > 0, idle <= total else { return (nil, nil) }
            return (total, idle)
        }
        return (nil, nil)
    }

    /// `free -m` 的 `Mem:` 行：total used（单位 MB）。
    /// (第 8 轮 L-02) 非有限数（nan / inf）按“读不到”处理：Double("nan")
    /// 在 Swift 里是合法结果，不拦就会一路算出负数/NaN 的使用率。
    private nonisolated static func parseFree(_ text: String) -> (Double?, Double?) {
        for line in text.components(separatedBy: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            // (第 5 轮 L4) 数值非负、总量为正：负数是远端输出异常，
            // 按读不到处理，不让负使用率进 UI/告警。
            guard fields.first == "Mem:", fields.count >= 3,
                  let total = Double(fields[1]), total.isFinite, total > 0,
                  let used = Double(fields[2]), used.isFinite, used >= 0 else { continue }
            return (used, total)
        }
        return (nil, nil)
    }

    /// /proc/meminfo：MemTotal / MemAvailable（kB）→ MB，已用 = 总量 - 可用。
    private nonisolated static func parseMeminfo(_ text: String) -> (Double?, Double?) {
        var totalKB: Double?
        var availableKB: Double?
        for line in text.components(separatedBy: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 2 else { continue }
            if fields[0] == "MemTotal:" { totalKB = Double(fields[1]) }
            if fields[0] == "MemAvailable:" { availableKB = Double(fields[1]) }
        }
        // (第 8 轮 L-02) 非有限数按“读不到”处理（同 parseFree）。
        guard let total = totalKB, total.isFinite, total > 0,
              let available = availableKB, available.isFinite, available >= 0
        else { return (nil, nil) }
        // (第 5 轮 L4) MemAvailable 偶尔大于 MemTotal（内核口径差异），
        // 已用夹到非负，不报负内存。
        return (max(0, total - available) / 1024, total / 1024)
    }

    /// `df -k /` 的数据行：1K-blocks Used Use%（Use% 带 % 号）。
    /// 返回（已用 GB，总量 GB，使用率）。
    private nonisolated static func parseDF(_ text: String) -> (Double?, Double?, Double?, Double?) {
        for line in text.components(separatedBy: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            // Filesystem 1K-blocks Used Available Use% Mounted on
            // (第 5 轮 L4) 同 parseFree：总量为正、已用非负。
            guard fields.count >= 6, fields[0] != "Filesystem",
                  let totalKB = Double(fields[1]), totalKB.isFinite, totalKB > 0,
                  let usedKB = Double(fields[2]), usedKB.isFinite, usedKB >= 0 else { continue }
            // (第 8 轮 L-02) Use% 非有限（nan/inf）时按“读不到”处理，
            // 别让 NaN 流进 diskPercentComputed——NaN 比较全为假，告警会
            // 静默不触发也不恢复。
            let percent = Double(fields[4].replacingOccurrences(of: "%", with: ""))
                .flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            let availableKB = Double(fields[3]).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            return (usedKB / 1024 / 1024, totalKB / 1024 / 1024, percent,
                    availableKB.map { $0 / 1024 / 1024 })
        }
        return (nil, nil, nil, nil)
    }

    /// nproc 输出的核数；非正数/读不到为 nil。
    private nonisolated static func parseCores(_ text: String) -> Int? {
        for line in text.components(separatedBy: "\n") {
            if let n = Int(line.trimmingCharacters(in: .whitespaces)), n > 0 { return n }
        }
        return nil
    }

    /// /proc/loadavg 前三列：1/5/15 分钟负载。
    private nonisolated static func parseLoad(_ text: String) -> (Double?, Double?, Double?) {
        let fields = text.split(whereSeparator: { $0 == " " || $0 == "\n" })
        func value(_ i: Int) -> Double? {
            guard fields.count > i, let v = Double(fields[i]), v.isFinite, v >= 0 else { return nil }
            return v
        }
        return (value(0), value(1), value(2))
    }

    /// /proc/uptime 第一列：开机秒数。
    /// (第 5 轮 L5) 夹上限 100 年：远端异常输出（如 1e30）若原样进
    /// formatUptime 的 Int(seconds) 会 trap 崩溃；源头夹住，
    /// 所有展示处（详情页不在本轮改动范围）都安全。
    private nonisolated static func parseUptime(_ text: String) -> Double? {
        let fields = text.split(whereSeparator: { $0 == " " || $0 == "\n" })
        guard let first = fields.first, let v = Double(first), v.isFinite, v >= 0 else { return nil }
        return min(v, 100 * 365.25 * 24 * 3600)
    }

    /// /proc/net/dev：物理接口的收（第 1 列）/发（第 9 列）累计字节合计。
    /// (第 5 轮 M6) 排除虚拟接口前缀 docker/veth/br-/virbr/tun/tap：
    /// 容器与网桥流量在物理网卡上已计一次，再计虚拟口等于翻倍，
    /// 速率虚高。代价：只靠 tun/tap 出网的机器（VPN 网关）网络速率
    /// 显示未知——宁可未知不报翻倍的假数。
    /// 一行形如 " eth0: 12345 67 0 0 0 0 0 0 6789 ..."。
    private nonisolated static func parseNetDev(_ text: String) -> (Double?, Double?) {
        var rx: Double = 0
        var tx: Double = 0
        var found = false
        for line in text.components(separatedBy: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let iface = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let virtualPrefixes = ["docker", "veth", "br-", "virbr", "tun", "tap"]
            guard iface != "lo", !iface.isEmpty,
                  !virtualPrefixes.contains(where: { iface.hasPrefix($0) }) else { continue }
            let fields = line[line.index(after: colon)...]
                .split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 9,
                  let r = Double(fields[0]), r.isFinite, r >= 0,
                  let t = Double(fields[8]), t.isFinite, t >= 0 else { continue }
            rx += r
            tx += t
            found = true
        }
        return found ? (rx, tx) : (nil, nil)
    }

    /// os-release 的 ID / ID_LIKE / NAME / VERSION_ID / PRETTY_NAME（去引号）。
    /// (第 5 轮 L4) 单引号与双引号都剥：os-release 规范允许两种，
    /// 旧写法只剥双引号，单引号发行版的 ID 带引号、图标匹配不上。
    private nonisolated static func parseOSRelease(
        _ text: String
    ) -> (id: String?, idLike: String?, name: String?, version: String?, prettyName: String?) {
        var values: [String: String] = [:]
        for line in text.components(separatedBy: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: eq)...])
                .trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               (value.hasPrefix("\"") && value.hasSuffix("\""))
                || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
            values[key] = value
        }
        return (values["ID"]?.lowercased(),
                values["ID_LIKE"]?.lowercased(),
                values["NAME"] ?? values["ID"].map { $0.capitalized },
                values["VERSION_ID"],
                values["PRETTY_NAME"])
    }

}
