//  zzuu-ssh — 服务器环境检测（v3）
//
//  连接成功时跑一次 + 详情页可手动刷新。一次 exec 跑一条组合命令，
//  查 /etc/os-release、uname、/proc/cpuinfo、/proc/meminfo、df、command -v，
//  结果是 EnvironmentSnapshot，调用方（ServerDetailView）把它编码成 JSON
//  写进 Server.environmentSnapshotJSON + environmentUpdatedAt 并落盘
//  （ServerStore.update，见 Server.swift 预留注释）。
//  本文件不碰 Server / SwiftData，只返回快照；exec 与解析在后台线程。

import Foundation

// MARK: - 包管理器

/// 快捷安装 / 系统更新用的包管理器：只认 apk / apt / yum / dnf 四种，
/// 其他发行版（Arch 的 pacman、openSUSE 的 zypper 等）返回 nil，
/// 调用方提示“无法识别发行版”，不瞎猜命令。
enum PackageManager: String, Codable {
    case apk
    case apt
    case yum
    case dnf

    /// 更新系统用的整条命令（更新操作也复用它）。
    var updateCommand: String {
        switch self {
        case .apk: return "apk update && apk upgrade"
        case .apt: return "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y"
        case .yum: return "yum update -y"
        case .dnf: return "dnf upgrade -y"
        }
    }
}

// MARK: - 快照

/// 环境快照：JSON 字段名按 v1 Server.swift 预留约定来——
/// {"os":"Ubuntu","version":"22.04","cpu":"...","memoryMB":...,
///  "diskGB":...,"installed":{"docker":true,"nginx":false}}。
/// id / architecture 是附加字段（不影响约定字段），供包管理器判断与展示用。
struct EnvironmentSnapshot: Codable, Equatable {
    /// 发行版显示名，如 "Ubuntu"（取 os-release 的 NAME，没有则用 ID）。
    var os: String?
    /// 版本号，如 "22.04"（os-release 的 VERSION_ID）。
    var version: String?
    /// 发行版 id（小写），如 "ubuntu" / "alpine" / "centos"——选包管理器的依据，
    /// 也是系统图标按 ID 精确匹配的首选键（alinux/anolis 等）。
    var id: String?
    /// os-release 的 PRETTY_NAME，如 "Alibaba Cloud Linux 3 (OpenAnolis Edition)"。
    /// 后加字段：旧 JSON 没有它也能解（见下方自定义解码），缺失时为 nil。
    var prettyName: String?
    /// CPU 型号（/proc/cpuinfo 的 model name，没有则用 Hardware 行）。
    var cpu: String?
    /// 内存总量 MB（/proc/meminfo 的 MemTotal）。
    var memoryMB: Int?
    /// 磁盘总量 GB（`df -k /` 的总量）。
    var diskGB: Double?
    /// 机器架构（uname -m），如 "x86_64" / "aarch64"。
    var architecture: String?
    /// 已装常用软件：键固定为 docker / nginx / node / python / git。
    /// node 认 node 或 nodejs 任一；python 认 python3 或 python 任一。
    var installed: [String: Bool]

    init(
        os: String? = nil,
        version: String? = nil,
        id: String? = nil,
        prettyName: String? = nil,
        cpu: String? = nil,
        memoryMB: Int? = nil,
        diskGB: Double? = nil,
        architecture: String? = nil,
        installed: [String: Bool] = [:]
    ) {
        self.os = os
        self.version = version
        self.id = id
        self.prettyName = prettyName
        self.cpu = cpu
        self.memoryMB = memoryMB
        self.diskGB = diskGB
        self.architecture = architecture
        self.installed = installed
    }

    // 向后兼容解码：所有字段都按可选读，旧 JSON 缺 prettyName（或缺
    // installed 等非可选字段）也能解，不会整份快照作废。
    private enum CodingKeys: String, CodingKey {
        case os, version, id, prettyName, cpu, memoryMB, diskGB, architecture, installed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        os = try c.decodeIfPresent(String.self, forKey: .os)
        version = try c.decodeIfPresent(String.self, forKey: .version)
        id = try c.decodeIfPresent(String.self, forKey: .id)
        prettyName = try c.decodeIfPresent(String.self, forKey: .prettyName)
        cpu = try c.decodeIfPresent(String.self, forKey: .cpu)
        memoryMB = try c.decodeIfPresent(Int.self, forKey: .memoryMB)
        diskGB = try c.decodeIfPresent(Double.self, forKey: .diskGB)
        architecture = try c.decodeIfPresent(String.self, forKey: .architecture)
        installed = try c.decodeIfPresent([String: Bool].self, forKey: .installed) ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(os, forKey: .os)
        try c.encodeIfPresent(version, forKey: .version)
        try c.encodeIfPresent(id, forKey: .id)
        try c.encodeIfPresent(prettyName, forKey: .prettyName)
        try c.encodeIfPresent(cpu, forKey: .cpu)
        try c.encodeIfPresent(memoryMB, forKey: .memoryMB)
        try c.encodeIfPresent(diskGB, forKey: .diskGB)
        try c.encodeIfPresent(architecture, forKey: .architecture)
        try c.encode(installed, forKey: .installed)
    }

    /// 列表/详情副标题用的系统版本串，如 "CentOS 7"、"Alibaba Cloud Linux 3"。
    /// 优先 os + version（短）；缺了才退回 PRETTY_NAME；都没有为 nil。
    var distroDisplayText: String? {
        let parts = [os, version].compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if !parts.isEmpty { return parts.joined(separator: " ") }
        let pretty = prettyName?.trimmingCharacters(in: .whitespaces)
        return (pretty?.isEmpty == false) ? pretty : nil
    }

    /// 按发行版 id 选包管理器；认不出的返回 nil。
    /// dnf 优先于 yum 的判断（dnf 存在时用 dnf）：command -v 的结果在
    /// installed 里没有 dnf/yum 键，这里按 id 兜底——Fedora 系默认 dnf，
    /// CentOS 7 及更老默认 yum；详情页手动刷新时如需更精确，可再按
    /// `command -v dnf` 的结果覆盖（见 EnvironmentDetector.detect 的注释）。
    var packageManager: PackageManager? {
        switch id?.lowercased() {
        case "alpine": return .apk
        case "ubuntu", "debian", "raspbian", "linuxmint", "pop": return .apt
        case "fedora": return .dnf
        case "centos", "rhel", "rocky", "almalinux", "ol",
             "alinux", "anolis", "tencentos", "tlinux", "amzn": return .yum
        default: return nil
        }
    }

    /// 从 Server.environmentSnapshotJSON 解码；坏 JSON / 空串返回 nil。
    static func decode(json: String?) -> EnvironmentSnapshot? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(EnvironmentSnapshot.self, from: data)
    }

    /// 编码成 JSON 字符串（写 Server.environmentSnapshotJSON 用）。
    func encode() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - 检测器

/// 无状态：每次 detect 都是一次全新 exec，不缓存、不复用连接。
enum EnvironmentDetector {

    /// 跑一次检测并返回快照。连不上时抛错（调用方把 localizedDescription
    /// 当中文原因展示）；命令本身在远端失败（如文件缺失）不抛错，
    /// 对应字段留 nil，调用方展示“未知”。
    static func detect(server: Server) async throws -> EnvironmentSnapshot {
        // (第 12 轮 R12-N10) 传 30 秒短超时（与前台轮询同款）：以前走 exec
        // 默认 600 秒，死服务器上最长干等 600 秒，检测页又没有取消路径。
        // 检测命令只是几条 cat / command -v，30 秒绰绰有余。
        let (output, _) = try await SSHConnectionManager.shared.exec(
            server: server,
            command: Self.detectCommand,
            timeoutSeconds: 30
        )
        // 解析放后台线程（.utility）。
        return await Task.detached(priority: .utility) {
            Self.parse(output: output)
        }.value
    }

    // MARK: - 命令与解析（纯函数）

    /// 一条组合命令：各段有标记，缺失的文件 / 命令用 2>/dev/null 吞掉，
    /// 不影响其他段。tools 段逐个 command -v，输出 "名字:yes/no"。
    /// 注意：dnf/yum 的精确区分——CentOS 8+ / Rocky / Alma 实际有 dnf，
    /// 但按 id 兜底给 yum 也能装（yum 是 dnf 的兼容入口）；要精确时
    /// 可把 tools 段的 dnf/yum 结果也读进 installed，再在 packageManager
    /// 里优先 dnf——v3 先按 id 兜底，CI / 真机核对时再定要不要收紧。
    static let detectCommand = [
        "echo __ZZUU_OS__",
        "cat /etc/os-release 2>/dev/null",
        "echo __ZZUU_UNAME__",
        "uname -sm 2>/dev/null",
        "echo __ZZUU_CPU__",
        "grep -m1 'model name' /proc/cpuinfo 2>/dev/null",
        "grep -m1 'Hardware' /proc/cpuinfo 2>/dev/null",
        "echo __ZZUU_MEM__",
        "grep -m1 MemTotal /proc/meminfo 2>/dev/null",
        "echo __ZZUU_DISK__",
        "df -kP / 2>/dev/null | tail -n 1",
        "echo __ZZUU_TOOLS__",
        "for t in docker nginx node nodejs python3 python git dnf yum apt-get apk; do command -v $t >/dev/null 2>&1 && echo \"$t:yes\" || echo \"$t:no\"; done",
        "echo __ZZUU_END__",
    ].joined(separator: "; ")

    /// 需要查的工具名（installed 的键）：node 合并 node/nodejs，
    /// python 合并 python3/python。
    static let toolKeys = ["docker", "nginx", "node", "python", "git"]

    static func parse(output: String) -> EnvironmentSnapshot {
        let sections = splitSections(output)
        var snapshot = EnvironmentSnapshot()

        if let osText = sections["__ZZUU_OS__"] {
            let values = parseKeyValues(osText)
            snapshot.os = values["NAME"] ?? values["ID"].map { $0.capitalized }
            snapshot.version = values["VERSION_ID"]
            snapshot.id = values["ID"]?.lowercased()
            snapshot.prettyName = values["PRETTY_NAME"]
        }
        if let uname = sections["__ZZUU_UNAME__"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !uname.isEmpty {
            // "Linux x86_64" / "Linux aarch64"：取最后一词当架构。
            snapshot.architecture = uname.split(separator: " ").last.map(String.init)
        }
        if let cpuText = sections["__ZZUU_CPU__"] {
            snapshot.cpu = parseCPU(cpuText)
        }
        if let memText = sections["__ZZUU_MEM__"] {
            snapshot.memoryMB = parseMemTotal(memText)
        }
        if let diskText = sections["__ZZUU_DISK__"] {
            snapshot.diskGB = parseDiskTotal(diskText)
        }
        // tools 段：先按原始名记，再合并成 installed 的 5 个键。
        var raw: [String: Bool] = [:]
        if let toolsText = sections["__ZZUU_TOOLS__"] {
            for line in toolsText.components(separatedBy: "\n") {
                let parts = line.split(separator: ":", omittingEmptySubsequences: true)
                guard parts.count == 2 else { continue }
                raw[String(parts[0]).trimmingCharacters(in: .whitespaces)] =
                    String(parts[1]).trimmingCharacters(in: .whitespaces) == "yes"
            }
        }
        snapshot.installed = [
            "docker": raw["docker"] ?? false,
            "nginx": raw["nginx"] ?? false,
            "node": (raw["node"] ?? false) || (raw["nodejs"] ?? false),
            "python": (raw["python3"] ?? false) || (raw["python"] ?? false),
            "git": raw["git"] ?? false,
        ]
        return snapshot
    }

    private static func splitSections(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        var current: String?
        var buffer: [String] = []
        func flush() {
            if let key = current { result[key] = buffer.joined(separator: "\n") }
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

    /// os-release 的 KEY="value" / KEY=value 行：去引号。
    private static func parseKeyValues(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.components(separatedBy: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            result[key] = value
        }
        return result
    }

    /// "model name\t: Intel(R) ..." 或 "Hardware\t: ..."：取冒号后的部分。
    private static func parseCPU(_ text: String) -> String? {
        for line in text.components(separatedBy: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let value = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { return value }
        }
        return nil
    }

    /// "MemTotal:       4024548 kB" → MB（取整）。
    private static func parseMemTotal(_ text: String) -> Int? {
        for line in text.components(separatedBy: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.first == "MemTotal:", fields.count >= 2,
                  let kb = Double(fields[1]) else { continue }
            return Int(kb / 1024)
        }
        return nil
    }

    /// df 数据行：第二列是总量（KB）→ GB，保留 1 位小数。
    /// 命令用 `df -kP`（POSIX 格式）：设备名再长也不换行，数据行一定是
    /// “设备 总量 已用 可用 …”；旧写法 `df -k` 在长设备名时把设备名换到
    /// 单独一行，tail 取到的末行以数字开头，fields[1] 就变成“已用”而不是
    /// 总量，静默报小一个数的磁盘（第 2 轮审计 #16）。
    private static func parseDiskTotal(_ text: String) -> Double? {
        for line in text.components(separatedBy: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 2, let totalKB = Double(fields[1]) else { continue }
            return (totalKB / 1024 / 1024 * 10).rounded() / 10
        }
        return nil
    }
}
