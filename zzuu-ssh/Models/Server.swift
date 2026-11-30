//  zzuu-ssh — 服务器模型（SwiftData）：一条远程服务器记录
import Foundation
import SwiftData

/// 认证方式
enum AuthMethod: String, Codable, CaseIterable {
    /// 密码登录
    case password
    /// 私钥登录
    case privateKey

    var label: String {
        switch self {
        case .password: return "密码"
        case .privateKey: return "私钥"
        }
    }
}

@Model
final class Server {
    var id: UUID
    var name: String
    var host: String
    var port: Int
    var username: String
    var group: String
    var authMethod: AuthMethod
    var lastConnectedAt: Date?
    var lastKnownReachable: Bool
    // v2：收藏/置顶（U7）。默认 false；列表默认按“收藏优先”排序，收藏的行排在组内最上面并标星。
    var isFavorite: Bool
    // v2：颜色标签（String，存预设名，见 ServerColorTag；默认 "none" 表示无标签）。
    // 行上显示对应颜色的圆点；AddServerView 里可改。
    var colorTag: String
    // v2 预留：IP 来源地（国家/地区/城市）展示串，如“日本 东京”；v1 恒为 nil。
    // 来源地策略（v2 接手时按此做）：优先免费离线库（GeoLite2 / IP2Location LITE），
    // 不依赖网络、不把 IP 发给第三方；在线接口（ip-api.com 免费档）只作备选。
    var location: String?
    // location 的缓存时间，供 v2 判断归属地缓存是否过期；v1 恒为 nil。
    var locationUpdatedAt: Date?
    // v2 预留：国家码（ISO alpha-2，如 "CN"/"US"），跟归属地一起缓存；v1 恒为 nil。
    // v2 用它转 emoji 国旗显示在服务器行上（iOS 原生渲染，零成本、不用图包）；无归属地时不显示。
    var countryCode: String?
    // v3 预留：服务器环境快照（JSON 字符串），缓存环境检测结果；v1 恒为 nil。
    // v3 检测：连上后跑一次、可手动刷新，查 /etc/os-release、uname、/proc/cpuinfo、
    // /proc/meminfo、df、command -v，识别操作系统、版本、CPU、内存、磁盘、已装常用软件
    // （Docker、Nginx、Node 等），在服务器详情里展示；这份结果也是 v3 快捷安装选包管理器
    // （apk/apt/yum/dnf）的依据。JSON 形如 {"os":"Ubuntu","version":"22.04",
    // "cpu":"...","memoryMB":...,"diskGB":...,"installed":{"docker":true,"nginx":false}}；
    // v3 再加一个 Codable 结构体来解它。存 JSON 串而不是结构体，是为了现在不把结构写死。
    var environmentSnapshotJSON: String?
    // 环境快照的缓存时间，供 v3 判断是否过期；v1 恒为 nil。
    var environmentUpdatedAt: Date?
    // v3 U10：服务器样式（String，默认 ""；值：""=默认、"production"=生产、"testing"=测试）。
    // 只存字段 + 详情页里给选择入口；终端顶栏的呈现（production 红色警示顶栏、
    // testing 蓝色）由终端工人按 server.styleName 做，不在本文件做。
    // ServerStyle 枚举（label / from）见 Views/ServerDetailView.swift。
    var styleName: String

    init(
        id: UUID = UUID(),
        name: String = "",
        host: String = "",
        port: Int = 22,
        username: String = "",
        group: String = "",
        authMethod: AuthMethod = .password,
        lastConnectedAt: Date? = nil,
        lastKnownReachable: Bool = false,
        isFavorite: Bool = false,
        colorTag: String = ServerColorTag.none.rawValue,
        location: String? = nil,
        locationUpdatedAt: Date? = nil,
        countryCode: String? = nil,
        environmentSnapshotJSON: String? = nil,
        environmentUpdatedAt: Date? = nil,
        styleName: String = ""
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.group = group
        self.authMethod = authMethod
        self.lastConnectedAt = lastConnectedAt
        self.lastKnownReachable = lastKnownReachable
        self.isFavorite = isFavorite
        self.colorTag = colorTag
        self.location = location
        self.locationUpdatedAt = locationUpdatedAt
        self.countryCode = countryCode
        self.environmentSnapshotJSON = environmentSnapshotJSON
        self.environmentUpdatedAt = environmentUpdatedAt
        self.styleName = styleName
    }

    /// 列表标题：name 为空时用 host
    var displayTitle: String {
        name.isEmpty ? host : name
    }

    /// 地址：照实显示 "host:port"，22 也不省略端口
    var displayAddress: String {
        "\(host):\(port)"
    }

    /// 国家码转 emoji 国旗（ISO alpha-2 → regional indicator，iOS 原生渲染，零成本）。
    /// countryCode 为空或非法时返回 nil，行上不显示、不占位。
    var flagEmoji: String? {
        guard let code = countryCode?.uppercased(), code.count == 2,
              code.unicodeScalars.allSatisfy({ ("A"..."Z").contains(Character($0)) }) else {
            return nil
        }
        let scalars = code.unicodeScalars.map { Unicode.Scalar(0x1F1E6 + Int($0.value) - Int(Unicode.Scalar("A").value))! }
        return String(String.UnicodeScalarView(scalars))
    }
}

/// v2 颜色标签：预设 5 色 + 无。存在 Server.colorTag（String）里，方便以后加颜色不用改模型。
enum ServerColorTag: String, CaseIterable {
    case none
    case red
    case orange
    case green
    case blue
    case purple

    var label: String {
        switch self {
        case .none: return "无"
        case .red: return "红"
        case .orange: return "橙"
        case .green: return "绿"
        case .blue: return "蓝"
        case .purple: return "紫"
        }
    }

    /// 存进 colorTag 的就是 rawValue；读出来非法值时按 .none 处理。
    static func from(_ raw: String) -> ServerColorTag {
        ServerColorTag(rawValue: raw) ?? .none
    }
}
