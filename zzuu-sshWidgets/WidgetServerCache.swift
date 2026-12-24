//  zzuu-ssh — 小组件读的服务器状态缓存（F13，v4）
//
//  主 App 写、Widget Extension 读，走 App Groups 共享区
//  （UserDefaults suite，group id 见 appGroupID）。
//
//  Target 归属（协调人建 target 时照此办）：
//  - 本文件要同时加进主 App target 与 zzuu-sshWidgets extension target，
//    两边各编一份；只依赖 Foundation + WidgetKit，不依赖 Server /
//    ServerStatus 类型，保证 extension 侧能编译。
//  - App Group capability 与 entitlements 由协调人建（两边都要勾上
//    group.me.zzuu.zzuu-ssh）；App Group 没配好时 sharedDefaults 为 nil，
//    读写都静默失败、不崩，小组件只显示“还没有服务器状态”。
//
//  写缓存的调用点（ServerStatusService.swift 本身不动；下面两处由协调人 /
//  状态工人在详情页与卡片墙里各加一个 .onChange，v4 的活，不在本文件里）：
//  1) ServerDetailView.swift 的 .task 里，startPolling 之后加：
//       .onChange(of: statusService.status) { _, status in
//           WidgetServerCache.record(WidgetServerSnapshot(
//               id: server.id, name: server.displayTitle,
//               host: server.host, port: server.port,
//               reachable: server.lastKnownReachable,
//               cpuPercent: status?.cpuPercent,
//               memoryPercent: status?.memoryPercent,
//               memoryUsedMB: status?.memoryUsedMB,
//               memoryTotalMB: status?.memoryTotalMB,
//               diskPercent: status?.diskPercentComputed,
//               diskUsedGB: status?.diskUsedGB,
//               diskTotalGB: status?.diskTotalGB,
//               updatedAt: status?.updatedAt ?? Date()))
//       }
//  2) ServerStatusView.swift 的 ServerCardView 同款 .onChange
//    （卡片墙轮询时也写；每张卡 10 秒轮询一次，record 里自带节流，
//     小组件时间线最多 60 秒刷新一次，不会刷爆 WidgetKit 预算）。
//  轮询失败 / 服务器不可达时调 recordOffline(serverID:name:host:port:) 记一笔
//  “离线”，小组件状态点变灰（上次的数值保留，只改 reachable 与时间）。
//
//  点按进 App（widgetURL，深链，App 侧接 URL 的入口见本文件末尾的注释块，
//  由协调人接进 zzuu-sshApp.swift 的 onOpenURL）：
//  - zzuu-ssh://server/<服务器 UUID>   → 打开对应服务器（详情页）
//  - zzuu-ssh://connect/<服务器 UUID>  → 直接连上并打开对应会话
//
//  注意：本机无 Swift 工具链，未编译过；AppIntents / WidgetKit 的 API 签名
//  以 Xcode 16 + iOS 17 SDK 为准，v3 CI 编译时核对。

import Foundation
import WidgetKit

// MARK: - 一台服务器的快照（Codable，进 App Groups 的 UserDefaults）

/// 小组件显示所需的最小字段：名字、地址、最后已知状态
///（在线/未知/上次 CPU/内存/磁盘 + 更新时间）。不含任何凭据。
struct WidgetServerSnapshot: Codable, Identifiable, Equatable {
    /// 服务器 id（Server.id 的 UUID 字符串形式存取，见下）。
    var id: UUID
    var name: String
    var host: String
    var port: Int
    /// 最后已知是否可达（轮询失败时为 false，状态点变灰）。
    var reachable: Bool
    /// CPU 使用率 0–100；读不到时为 nil，小组件显示“未知”。
    var cpuPercent: Double?
    /// 内存使用率 0–100；读不到时为 nil。
    var memoryPercent: Double?
    var memoryUsedMB: Double?
    var memoryTotalMB: Double?
    /// 磁盘使用率 0–100；读不到时为 nil。
    var diskPercent: Double?
    var diskUsedGB: Double?
    var diskTotalGB: Double?
    /// 本次快照时间。
    var updatedAt: Date

    /// 地址：照实显示 "host:port"，22 也不省略端口（与 Server.displayAddress 一致）。
    var displayAddress: String { "\(host):\(port)" }

    /// 占位快照：小组件画布预览 / 无真数据时用。
    static var placeholder: WidgetServerSnapshot {
        WidgetServerSnapshot(
            id: UUID(), name: "示例服务器", host: "example.zzuu.me", port: 22,
            reachable: true, cpuPercent: 23, memoryPercent: 41,
            memoryUsedMB: 1640, memoryTotalMB: 4000,
            diskPercent: 55, diskUsedGB: 22, diskTotalGB: 40,
            updatedAt: Date()
        )
    }
}

// MARK: - 缓存读写（主 App 写、Widget Extension 读）

enum WidgetServerCache {
    /// 主 App bundle id（运行时实际值）：主 App 侧就是 Bundle.main；
    /// 小组件扩展侧 Bundle.main 是扩展自己的 bundle（<主ID>.widgets），
    /// 剥掉 .widgets 后缀推导回主 ID，两边结果一致。ESign 证书重签换了
    /// 主 bundle id 后，扩展 ID 与 App Group 都跟着推导，不写死。
    static var mainAppBundleID: String {
        let own = Bundle.main.bundleIdentifier ?? "me.zzuu.zzuu-ssh"
        if own.hasSuffix(".widgets") {
            return String(own.dropLast(".widgets".count))
        }
        return own
    }

    /// 小组件扩展 bundle id（推导）：主 ID + ".widgets"。
    /// pbxproj 构建期原值 me.zzuu.zzuu-ssh.widgets；签名工具改主 ID 时
    /// 通常连带改扩展 ID 为 <新主ID>.widgets，与此推导一致。
    /// 签名时须保留扩展（不要删 PlugIns），否则小组件没了（主 App 不受影响）。
    static var widgetExtensionBundleID: String { mainAppBundleID + ".widgets" }

    /// App Group 候选（依次探测，第一个真能用的为准）：
    /// 1. group.<运行时主 bundle id>（正规签名 / 签名工具按新 ID 生成组时）
    /// 2. group.me.zzuu.zzuu-ssh（工程 entitlements 原值）
    /// 3. 证书组 group.8c790ee2567cb4c6.1 ~ .5（ESign 证书 profile 实况，
    ///    证书里没有 group.me.zzuu.zzuu-ssh，重签时靠这组共享）
    static var appGroupCandidates: [String] {
        var seen = Set<String>()
        return (["group.\(mainAppBundleID)", "group.me.zzuu.zzuu-ssh"]
            + (1...5).map { "group.8c790ee2567cb4c6.\($0)" })
            .filter { seen.insert($0).inserted }
    }

    /// 实际选用的 App Group id：用 containerURL 探测——没有该组 entitlement
    /// 时返回 nil（UserDefaults(suiteName:) 没权限也会返回对象、写读自洽但
    /// 不共享，不能拿它当探测标准）。全都不可用时退回第一个候选，
    /// sharedDefaults 读写静默失败、小组件显示空状态，不崩。
    static var appGroupID: String {
        for candidate in appGroupCandidates
        where FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: candidate) != nil {
            return candidate
        }
        return appGroupCandidates.first ?? "group.me.zzuu.zzuu-ssh"
    }

    /// (第 7/10 轮 M02) 只读诊断：实际选用 App Group 的容器 URL。
    /// appGroupID 全候选不可用时退回第一个候选（只是占位，不是真能用），
    /// 光看 id 分不清共享区到底生效没有——容器 URL 非 nil 才算真可用。
    /// 设置页「关于」显示用，不参与读写逻辑。
    static var appGroupContainerURL: URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// (第 7/10 轮 M02) 只读诊断：App Group 共享区是否真可用
    ///（主 App 与小组件能不能共用这份缓存）。
    static var isAppGroupContainerAvailable: Bool {
        appGroupContainerURL != nil
    }

    /// (第 7/10 轮 M02) 只读诊断一行文案：实际 appGroupID + 容器可用性。
    /// 不可用时明说无可用组（此时 appGroupID 只是候选首项占位），
    /// 免得拿占位 id 当已生效的组去排查小组件空状态。
    static var appGroupDiagnosticSummary: String {
        if isAppGroupContainerAvailable {
            return "\(appGroupID)（容器可用）"
        }
        return "无可用 App Group（候选 \(appGroupID) 容器不可用，小组件共享区未生效）"
    }

    /// 缓存键：全部服务器快照的 JSON 数组。
    static let cacheKey = "zzuu-ssh.widget.serverSnapshots"
    /// 小组件时间线刷新间隔（WidgetKit 预算有限，15 分钟一档；
    /// 主 App 写缓存后还会主动推一次，见 notifyWidgetRefreshIfNeeded）。
    static let timelineRefreshInterval: TimeInterval = 15 * 60
    /// 主动推时间线的最小间隔：卡片墙多卡轮询时写得很密，60 秒内只推一次。
    private static let reloadThrottleInterval: TimeInterval = 60

    /// 上次主动推时间线的时间（只放内存，进程内节流用）。
    private static var lastReloadDate: Date?

    /// 每台服务器上次真正写盘的时间（第 9 轮 M-06，进程内节流用）。
    private static var lastWriteDate: [UUID: Date] = [:]
    /// 数值没变时多久写一次盘（秒）：与 reload 节流同频 60 秒——
    /// 小组件“更新于”时间最多 60 秒往前走一次，不冻结。
    private static let unchangedWriteInterval: TimeInterval = 60

    /// 共享 UserDefaults；App Group 没配好时为 nil，读写都静默失败（不崩）。
    static var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: appGroupID)
    }

    /// 读全部快照（按名字排序，显示稳定）。
    static func readAll() -> [WidgetServerSnapshot] {
        guard let defaults = sharedDefaults,
              let data = defaults.data(forKey: cacheKey),
              let snapshots = try? JSONDecoder().decode([WidgetServerSnapshot].self, from: data)
        else { return [] }
        return snapshots.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    /// 读一台服务器的快照（没有为 nil）。
    static func read(serverID: UUID) -> WidgetServerSnapshot? {
        readAll().first { $0.id == serverID }
    }

    /// 写 / 更新一台服务器的快照（按 id 去重替换），写完推一次小组件刷新（节流）。
    /// (第 9 轮 M-06) 数值与 reachable 都没变时跳过写盘：以前每 10 秒
    /// 无条件全量 JSON 编解码 + UserDefaults 写，频率与 60 秒才推一次的
    /// 时间线刷新不匹配。updatedAt 的变化不算“变”（只比除时间外的字段）；
    /// 但超过 60 秒没写时写一次，让小组件“更新于”时间往前走。
    /// 注意：跳过的只是写盘 + 推刷新，本函数开头的 readAll 解码还在
    /// （几 KB，毫秒级以下）；recordOffline 的离线标记不受影响——
    /// reachable 翻成 false 就是“变了”，照常写。
    static func record(_ snapshot: WidgetServerSnapshot) {
        var snapshots = readAll()
        if let index = snapshots.firstIndex(where: { $0.id == snapshot.id }) {
            var old = snapshots[index]
            old.updatedAt = snapshot.updatedAt
            if old == snapshot {
                if let last = lastWriteDate[snapshot.id],
                   Date().timeIntervalSince(last) < Self.unchangedWriteInterval {
                    return
                }
            }
            snapshots[index] = snapshot
        } else {
            snapshots.append(snapshot)
        }
        write(snapshots)
        lastWriteDate[snapshot.id] = Date()
        notifyWidgetRefreshIfNeeded()
    }

    /// 记一台服务器“离线”：保留上次数值，只把 reachable 置 false 并刷新时间。
    /// 从来没写过快照时建一条只有名字地址的最小记录。
    static func recordOffline(serverID: UUID, name: String, host: String, port: Int) {
        if var existing = read(serverID: serverID) {
            existing.reachable = false
            existing.updatedAt = Date()
            record(existing)
        } else {
            record(WidgetServerSnapshot(
                id: serverID, name: name, host: host, port: port,
                reachable: false, cpuPercent: nil, memoryPercent: nil,
                memoryUsedMB: nil, memoryTotalMB: nil,
                diskPercent: nil, diskUsedGB: nil, diskTotalGB: nil,
                updatedAt: Date()
            ))
        }
    }

    /// 删一台服务器的快照（服务器被删时调，保持缓存与列表一致）。
    static func remove(serverID: UUID) {
        write(readAll().filter { $0.id != serverID })
        // (第 10 轮 N-04) 同步清 lastWriteDate：否则删掉的服务器的 Date
        // 永久留在静态字典里，每删一台漏一个条目。
        lastWriteDate.removeValue(forKey: serverID)
        notifyWidgetRefreshIfNeeded()
    }

    /// 清空全部快照（极少用：缓存损坏 / 用户要求时）。
    static func clearAll() {
        write([])
        // (第 10 轮 N-04) 同 remove：清空缓存时节流表也一并清掉。
        lastWriteDate.removeAll()
        notifyWidgetRefreshIfNeeded()
    }

    /// 写回共享区（内部用：不推刷新，调 record/remove/clearAll 才推）。
    private static func write(_ snapshots: [WidgetServerSnapshot]) {
        guard let defaults = sharedDefaults,
              let data = try? JSONEncoder().encode(snapshots) else { return }
        defaults.set(data, forKey: cacheKey)
    }

    /// 推小组件刷新时间线（60 秒内只推一次；WidgetKit 自己也有预算节流）。
    private static func notifyWidgetRefreshIfNeeded() {
        let now = Date()
        if let last = lastReloadDate,
           now.timeIntervalSince(last) < reloadThrottleInterval { return }
        lastReloadDate = now
        WidgetCenter.shared.reloadAllTimelines()
    }
}

// MARK: - 深链（widgetURL 用，App 侧接 URL 的入口见文件末尾注释块）

/// 小组件点按进 App 的深链：scheme zzuu-ssh。
/// - zzuu-ssh://server/<服务器 UUID>  → 打开对应服务器（详情页）
/// - zzuu-ssh://connect/<服务器 UUID> → 直接连上并打开对应会话
enum WidgetDeepLink {
    case openServer(id: UUID)
    case connectServer(id: UUID)

    /// 深链对应的服务器 id（两种都带）。
    var serverID: UUID {
        switch self {
        case .openServer(let id): return id
        case .connectServer(let id): return id
        }
    }

    /// 拼 widgetURL 用的 URL。
    var url: URL? {
        switch self {
        case .openServer(let id):
            return URL(string: "zzuu-ssh://server/\(id.uuidString)")
        case .connectServer(let id):
            return URL(string: "zzuu-ssh://connect/\(id.uuidString)")
        }
    }

    /// 解析进来的 URL；scheme 不对或 id 非法时返回 nil（App 侧直接忽略）。
    static func parse(_ url: URL) -> WidgetDeepLink? {
        guard url.scheme == "zzuu-ssh", let host = url.host else { return nil }
        // zzuu-ssh://server/<id>：host 是 "server"，path 是 "/<id>"。
        let idString = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let id = UUID(uuidString: idString) else { return nil }
        switch host {
        case "server": return .openServer(id: id)
        case "connect": return .connectServer(id: id)
        default: return nil
        }
    }
}

// MARK: - App 侧接 URL（协调人粘进 zzuu-sshApp.swift，见下）
//
//  在 zzuu-sshApp.swift 的 WindowGroup 内容后加：
//      .onOpenURL { url in
//          guard let link = WidgetDeepLink.parse(url),
//                let server = serverStore.servers.first(where: { $0.id == link.serverID })
//          else { return }
//          switch link {
//          case .openServer:
//              // 打开对应服务器的详情页：需一个 @State 的 deepLink 选区，
//              // 由 ContentView / ServerListView 侧接（具体落点由协调人定，
//              // 本文件不改 App 入口、不碰 ContentView）。
//              break
//          case .connectServer:
//              // 直接连上并打开对应会话：只在成功时弹容器；失败时把错误 /
//              // 指纹请求经 DeepLinkStore 中转到列表页处理（第 7 轮 M-03，
//              // 见 zzuu-sshApp.swift 的 onOpenURL，不要再用 try? 吞错）。
//              Task {
//                  do {
//                      try await sessionStore.open(server: server)
//                      sessionStore.isContainerPresented = true
//                  } catch let error as SSHConnectionError {
//                      switch error {
//                      case .unknownHostKey(let fingerprint, let keyString):
//                          DeepLinkStore.shared.pendingHostKeyRequest = (server.id, fingerprint, keyString)
//                      case .hostKeyMismatch(let fingerprint, let keyString):
//                          DeepLinkStore.shared.pendingMismatchRequest = (server.id, fingerprint, keyString)
//                      default:
//                          DeepLinkStore.shared.pendingConnectError = error.localizedDescription
//                      }
//                  } catch {
//                      DeepLinkStore.shared.pendingConnectError = error.localizedDescription
//                  }
//              }
//          }
//      }
//
//  还要在主 App target 的 Info.plist（或 Xcode 的 URL Types 面板）里注册
//  URL scheme：
//  - URL Schemes：zzuu-ssh
//  - Identifier：me.zzuu.ssh.url（建议值，见汇报清单）
//  注意：open(server:) 是 async throws；失败时 open 自己抛给调用方，
//  调用方按上面接住，不要 try? 吃掉。
