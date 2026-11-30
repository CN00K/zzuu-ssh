//  zzuu-ssh — 服务器状态服务（v3）：定期查 CPU / 内存 / 磁盘
//
//  一次 exec 跑一条组合命令（top + free + /proc/meminfo + df），
//  三段输出按标记切开、分别解析；解析失败的段只记“未知”，不抛错、不崩。
//  exec 与解析都在后台线程（exec 走 NIO event loop；解析走 Task.detached），
//  主线程只收结果写 UI。轮询 10 秒一次，详情页打开时开始、离开时停掉。

import Foundation

// MARK: - 状态

/// 一次状态快照：任一段解析失败对应字段就是 nil，UI 显示“未知”。
struct ServerStatus: Equatable {
    /// CPU 使用率 0–100；top 读不到时为 nil。
    var cpuPercent: Double?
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
    /// 本次快照时间。
    var updatedAt: Date

    var memoryPercent: Double? {
        guard let used = memoryUsedMB, let total = memoryTotalMB, total > 0 else { return nil }
        return used / total * 100
    }

    var diskPercentComputed: Double? {
        if let diskPercent { return diskPercent }
        guard let used = diskUsedGB, let total = diskTotalGB, total > 0 else { return nil }
        return used / total * 100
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

    private var pollTask: Task<Void, Never>?

    /// 轮询间隔（秒）：v3 定 10 秒，别改密。
    static let pollIntervalSeconds: UInt64 = 10

    init() {}

    /// 拉一次（不轮询）。抛错时 errorMessage 置中文原因，status 保持上一次的值。
    func fetchOnce(server: Server) async {
        if status == nil { isLoading = true }
        defer { isLoading = false }
        do {
            let (output, _) = try await SSHConnectionManager.shared.exec(
                server: server,
                command: Self.statusCommand
            )
            // 解析放后台线程（.utility），输出只有几 KB，但规矩照做。
            let parsed = await Task.detached(priority: .utility) {
                Self.parse(output: output)
            }.value
            status = parsed
            errorMessage = nil
        } catch {
            // 连不上 / 超时：保留上一次快照，只报错，不崩。
            errorMessage = error.localizedDescription
        }
    }

    /// 开始轮询：先拉一次，之后每 10 秒拉一次。重复调用不重复起任务。
    /// 轮询 Task 只弱持有 self：调用方（详情页 / 卡片）离开时调 stopPolling；
    /// 万一没调，self 释放后下一轮循环条件即失败、任务自己退出，不会
    /// 一直拿着已释放的服务轮询下去。
    func startPolling(server: Server) {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] @MainActor in
            while let self, !Task.isCancelled {
                await self.fetchOnce(server: server)
                try? await Task.sleep(nanoseconds: Self.pollIntervalSeconds * 1_000_000_000)
            }
        }
    }

    /// 停掉轮询（详情页离开时调）。正在跑的一次 exec 不强制中断，
    /// 等它自己回来（exec 最长 600 秒超时兜底，见 SSHConnectionManager）。
    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - 命令与解析（纯函数，可单测）

    /// 一条组合命令：三段各有标记，任何一段命令不存在（如 free 缺失）
    /// 都不影响其他段（2>/dev/null 吃掉报错）。
    /// 注意：Alpine 的 top 是 BusyBox 版，`top -bn1` 能用；`free` 在
    /// 极简镜像里可能没有，靠 /proc/meminfo 兜底。
    static let statusCommand = [
        "echo __ZZUU_CPU__",
        "top -bn1 2>/dev/null | head -n 20",
        "echo __ZZUU_MEM__",
        "free -m 2>/dev/null",
        "echo __ZZUU_MEMINFO__",
        "cat /proc/meminfo 2>/dev/null | head -n 5",
        "echo __ZZUU_DISK__",
        "df -k / 2>/dev/null",
        "echo __ZZUU_END__",
    ].joined(separator: "; ")

    /// 按标记切段解析；任一段失败只让对应字段为 nil。
    static func parse(output: String) -> ServerStatus {
        var cpu: Double?
        var memUsed: Double?
        var memTotal: Double?
        var diskUsed: Double?
        var diskTotal: Double?
        var diskPercent: Double?

        let sections = splitSections(output)
        if let cpuText = sections["__ZZUU_CPU__"] {
            cpu = parseCPU(cpuText)
        }
        if let memText = sections["__ZZUU_MEM__"] {
            (memUsed, memTotal) = parseFree(memText)
        }
        if (memUsed == nil || memTotal == nil),
           let meminfo = sections["__ZZUU_MEMINFO__"] {
            (memUsed, memTotal) = parseMeminfo(meminfo)
        }
        if let diskText = sections["__ZZUU_DISK__"] {
            (diskUsed, diskTotal, diskPercent) = parseDF(diskText)
        }
        return ServerStatus(
            cpuPercent: cpu,
            memoryUsedMB: memUsed,
            memoryTotalMB: memTotal,
            diskUsedGB: diskUsed,
            diskTotalGB: diskTotal,
            diskPercent: diskPercent,
            updatedAt: Date()
        )
    }

    /// 按 `__ZZUU_XXX__` 标记切段：标记行本身不进内容。
    private static func splitSections(_ output: String) -> [String: String] {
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

    /// CPU：procps top 的 `Cpu(s): ... 93.2 id,` 行，或 BusyBox top 的
    /// `CPU:  12% usr ...  80% idle` 行；两种都取 idle 算 100 - idle。
    /// 只看含 "cpu"（不区分大小写）的行：top 下面的进程列表里也可能
    /// 出现含 "id" 的进程名（如 sshd），不加这个限定会把 PID 当 idle 算错。
    /// 读不到 idle 一律返回 nil（显示“未知”），不猜 0。
    private static func parseCPU(_ text: String) -> Double? {
        for line in text.components(separatedBy: "\n") {
            guard line.lowercased().contains("cpu") else { continue }
            // 逗号切段，找含 "id"（即 idle）的那段，取其中的数字。
            for part in line.components(separatedBy: ",") {
                guard part.contains("id") else { continue }
                if let idle = firstNumber(in: part) {
                    return max(0, min(100, 100 - idle))
                }
            }
            // BusyBox 格式没有逗号：整行找 "idle" 前面的数字。
            if let range = line.range(of: "idle") {
                if let idle = firstNumber(in: String(line[..<range.lowerBound])) {
                    return max(0, min(100, 100 - idle))
                }
            }
        }
        return nil
    }

    /// `free -m` 的 `Mem:` 行：total used（单位 MB）。
    private static func parseFree(_ text: String) -> (Double?, Double?) {
        for line in text.components(separatedBy: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.first == "Mem:", fields.count >= 3,
                  let total = Double(fields[1]), let used = Double(fields[2]) else { continue }
            return (used, total)
        }
        return (nil, nil)
    }

    /// /proc/meminfo：MemTotal / MemAvailable（kB）→ MB，已用 = 总量 - 可用。
    private static func parseMeminfo(_ text: String) -> (Double?, Double?) {
        var totalKB: Double?
        var availableKB: Double?
        for line in text.components(separatedBy: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 2 else { continue }
            if fields[0] == "MemTotal:", totalKB = Double(fields[1])
            if fields[0] == "MemAvailable:", availableKB = Double(fields[1])
        }
        guard let total = totalKB, let available = availableKB else { return (nil, nil) }
        return ((total - available) / 1024, total / 1024)
    }

    /// `df -k /` 的数据行：1K-blocks Used Use%（Use% 带 % 号）。
    /// 返回（已用 GB，总量 GB，使用率）。
    private static func parseDF(_ text: String) -> (Double?, Double?, Double?) {
        for line in text.components(separatedBy: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            // Filesystem 1K-blocks Used Available Use% Mounted on
            guard fields.count >= 6, fields[0] != "Filesystem",
                  let totalKB = Double(fields[1]), let usedKB = Double(fields[2]) else { continue }
            let percent = Double(fields[4].replacingOccurrences(of: "%", with: ""))
            return (usedKB / 1024 / 1024, totalKB / 1024 / 1024, percent)
        }
        return (nil, nil, nil)
    }

    /// 一段文字里的第一个数字（整数或小数），如 " 93.2" → 93.2。
    private static func firstNumber(in text: String) -> Double? {
        var current = ""
        var foundDigit = false
        for ch in text {
            if ch.isNumber || ch == "." {
                current.append(ch)
                if ch.isNumber { foundDigit = true }
            } else if foundDigit {
                break
            }
        }
        guard foundDigit else { return nil }
        return Double(current)
    }
}
