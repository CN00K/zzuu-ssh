//  zzuu-ssh — 服务器仓库：SwiftData 增删改查与连接状态
import Foundation
import SwiftData

/// v2 列表用的分组（一组服务器 + 组名；id 即组名，"未分组" 的 key 是 ""）。
struct ServerGroup: Identifiable {
    var id: String { key }
    var key: String
    var servers: [Server]
}

/// v2 列表排序方式（ServerListView 顶部的排序选择）。
enum ServerSortOption: String, CaseIterable {
    /// 收藏优先：收藏在前，同组内再按名字排（默认）。
    case favoriteFirst
    /// 按名字排。
    case name
    /// 按最近连接排（从未连过的沉底，再按名字排）。
    case recent

    var label: String {
        switch self {
        case .favoriteFirst: return "收藏优先"
        case .name: return "按名称"
        case .recent: return "最近连接"
        }
    }
}

/// @MainActor：只在主线程碰 ModelContext。
/// 初始化只建 ModelContainer（SwiftData 默认放在 ~/Library/Application Support/ 下），
/// 不做任何查询、不读 Keychain、不碰 iSH——启动 1 秒内到列表就靠这点。
@Observable
@MainActor
final class ServerStore {
    let container: ModelContainer
    private let context: ModelContext

    /// v3 iCloud 同步：拉取远端改动正在落盘时为 true，钩子全部跳过，
    /// 否则拉下来的改动会被当成本地改动又推回去（循环）。
    /// 由 CloudSyncService.applyRemote 置 true / defer 置 false。
    var isApplyingRemoteSync = false

    /// 后台启动时跳过的启动工作（Spotlight 全量索引 + CloudKit 首次拉取）
    /// 是否已补跑（第 8 轮 M-08）：前台正常启动时 init 里已做过，为 true；
    /// 后台启动时为 false，回到前台第一次 .active 时由
    /// resumeDeferredStartupWork() 补跑一次（幂等，多次调只跑一次）。
    private var deferredStartupDone = false

    /// 快连（QuickConnectBar）成功后待保存的临时服务器：连接成功时由
    /// touchConnected 填，ServerListView 回到列表时消费（弹“是否保存”）并清空。
    /// 只在快连走这条路；正常列表连接不碰它。
    var pendingQuickConnectSave: Server?

    /// 本次快连的候选服务器 id（点“连接”时登记）：连接成功它会进
    /// pendingQuickConnectSave；连接失败 / 用户点了“忽略”时，临时写进
    /// Keychain 的密码在下次快连点“连接”时清掉（见 ServerListView.quickConnect），
    /// 避免留孤儿凭据。
    /// 注意：这里只记 id，不持有 Server 对象。
    /// 第 3 轮审计 S-09：持久化到 UserDefaults——用户在连接成功、
    /// 点“保存/忽略”之前杀掉 App，临时密码会成孤儿（下次快连只清内存里
    /// 记的那个 id）。启动时凡是还留着的候选 id 都是孤儿，清掉它的 Keychain。
    private static let quickConnectCandidateIDKey = "zzuu-ssh.quickConnectCandidateID"

    var quickConnectCandidateID: UUID? {
        didSet {
            if let id = quickConnectCandidateID {
                UserDefaults.standard.set(id.uuidString, forKey: Self.quickConnectCandidateIDKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.quickConnectCandidateIDKey)
            }
        }
    }

    /// 磁盘库打不开、已挪走旧库重建过一次（本次启动）：列表页弹一次提示，
    /// 之前加的服务器已不在新库里；只置一次，提示关掉后清掉，不再弹。
    /// （第 10 轮 M15）最近一次落盘失败的原因，成功落盘后清 nil。
    /// @Observable 可观察：列表页可据此提示“改动没存住”，不再只有日志。
    /// 只记最近一次；内存里的值还在，失败多为磁盘满/库暂时不可写。
    var lastSaveError: String?

    var storeRecoveryHappened = false
    /// 极端兜底：重建新库也失败、被迫退到内存库。此时列表仍能打开，
    /// 但重启会丢数据；列表页每次出现都弹警告，直到重装修好。
    var isInMemoryStore = false

    init(isBackgroundLaunch: Bool = false) {
        // 抢救被旧修法挪走的好库（根因，2026-12-04 真机复现）：
        // 状态告警三项默认全开，BGTask 每次启动都提交；手机重启后系统
        // 可能在首次解锁前就把 App 拉起来跑后台任务，那时库文件还受
        // 保护、打不开。旧修法把“打不开”一律当成“库坏了”，挪走旧库
        // 重建，结果把好好的库毁了，前台再打开就是个空库，还不报错。
        // 活库不存在、或活库是空的，而被挪走的旧库还在时，把最新一套挪回来。
        Self.rescueQuarantinedStoreIfNeeded()
        var container: ModelContainer
        var inMemory = false
        do {
            container = try ModelContainer(for: Server.self)
            // 活库是空的、但有被挪走的旧库：上次前台启动已建了个空库挡住了。
            // 把空库挪到一边，旧库挪回来重开一次。
            if (try? ModelContext(container).fetchCount(FetchDescriptor<Server>())) == 0,
               Self.newestCorruptStamp() != nil {
                Self.moveAsideLiveStore()
                Self.moveBackNewestCorrupt()
                container = try ModelContainer(for: Server.self)
            }
        } catch {
            // 打不开可能只是暂时的（锁屏、后台拉起），绝不能动旧库文件：
            // 这次启动只用内存库，旧库原地不动，下次解锁后正常打开就全回来了。
            NSLog("ServerStore: 磁盘数据库打不开（可能只是暂时的）：%@，这次启动用内存库，旧库不动。", error.localizedDescription)
            container = try! ModelContainer(for: Server.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            inMemory = true
        }
        self.container = container
        self.isInMemoryStore = inMemory
        self.context = ModelContext(container)
        // 备份恢复：磁盘库是空的、但备份文件里有服务器时，从备份恢复。
        // 密码/私钥在 Keychain 里按 id 存，备份里带 id，恢复后凭据还能用。
        restoreFromBackupIfNeeded()
        if isBackgroundLaunch {
            // (第 8 轮 M-08) 后台启动（BGTask 拉起）：Spotlight 全量索引与
            // CloudKit 拉取都挤占 25 秒后台预算，且与告警检查无关；跳过，
            // 回到前台第一次 .active 时由 resumeDeferredStartupWork 补跑。
            // attach 仍要调（CloudSyncService.store 得接上），只把首次拉取
            // 延后（deferInitialPull）。
            CloudSyncService.shared.attach(store: self, deferInitialPull: true)
            deferredStartupDone = false
        } else {
            // 已有服务器一次性进 Spotlight 索引（后台线程做，不挡启动列表）。
            SpotlightIndexer.shared.indexAll(servers: servers)
            // v3 iCloud 同步接线：开关开着时 App 启动拉一次（attach 内部判断）。
            CloudSyncService.shared.attach(store: self)
            deferredStartupDone = true
        }
        // 第 3 轮审计 S-09：启动时清掉上次快连留下的孤儿密码。
        // 候选 id 持久化在 UserDefaults 里；进程重启后
        // pendingQuickConnectSave 是空的（内存里），保存卡片不可能再出现，
        // 所以凡是启动时还留着的候选 id，对应的临时密码都是孤儿，清掉。
        if let orphanIDString = UserDefaults.standard.string(forKey: Self.quickConnectCandidateIDKey),
           let orphanID = UUID(uuidString: orphanIDString) {
            // （第 6 轮 M3）删净了才清孤儿标记；删除失败（多为首次解锁前
            // Keychain 锁着）就留着标记，下次启动再清，否则临时密码成
            // 无主孤儿永久留在 Keychain。标记格式坏了（解不出 UUID）无从
            // 清理，直接清标记免得每次启动空转。
            if KeychainStore.shared.deleteSecrets(for: orphanID) {
                UserDefaults.standard.removeObject(forKey: Self.quickConnectCandidateIDKey)
            } else {
                NSLog("ServerStore: 快连孤儿凭据删除失败，保留标记下次启动重试。")
            }
        } else {
            UserDefaults.standard.removeObject(forKey: Self.quickConnectCandidateIDKey)
        }
    }

    /// 被挪走的旧库文件 default.store.corrupt-<时间戳>[ -wal/-shm] 里最新一套的时间戳；
    /// 没有返回 nil。旧修法（2026-12-03）把打不开的库挪到这里，2026-12-04
    /// 证实那是误伤：手机重启后后台拉起时库文件受保护、暂时打不开。
    private static func newestCorruptStamp() -> Int? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let prefix = "default.store.corrupt-"
        let files = (try? FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)) ?? []
        var stamps = Set<Int>()
        for url in files {
            let name = url.lastPathComponent
            guard name.hasPrefix(prefix) else { continue }
            let rest = String(name.dropFirst(prefix.count))
            let stampStr = rest.split(separator: "-").first.map(String.init) ?? rest
            if let stamp = Int(stampStr) { stamps.insert(stamp) }
        }
        return stamps.max()
    }

    /// 把最新一套被挪走的旧库挪回原位（default.store[ -wal/-shm]）。
    /// 挪不回来（比如还锁着）就原样不动，下次启动再试；只改名、不删除。
    private static func moveBackNewestCorrupt() {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let stamp = newestCorruptStamp() else { return }
        for suffix in ["", "-wal", "-shm"] {
            let src = support.appendingPathComponent("default.store.corrupt-\(stamp)\(suffix)")
            let dst = support.appendingPathComponent("default.store\(suffix)")
            guard FileManager.default.fileExists(atPath: src.path) else { continue }
            do {
                try FileManager.default.moveItem(at: src, to: dst)
            } catch {
                NSLog("ServerStore: 挪回旧库失败：%@", src.lastPathComponent)
            }
        }
    }

    /// 活库不存在时，把被挪走的旧库挪回来（触发器 A）。
    private static func rescueQuarantinedStoreIfNeeded() {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let live = support.appendingPathComponent("default.store")
        guard !FileManager.default.fileExists(atPath: live.path) else { return }
        guard newestCorruptStamp() != nil else { return }
        moveBackNewestCorrupt()
        NSLog("ServerStore: 活库不存在，已把被挪走的旧库挪回原位。")
    }

    /// 把现在的活库挪到一边（default.store.empty-<时间戳>），只改名、不删除。
    /// 触发器 B 用：活库是空的、旧库还在时，先挪走空库再挪回旧库。
    private static func moveAsideLiveStore() {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        for suffix in ["", "-wal", "-shm"] {
            let src = support.appendingPathComponent("default.store\(suffix)")
            guard FileManager.default.fileExists(atPath: src.path) else { continue }
            let dst = support.appendingPathComponent("default.store.empty-\(stamp)\(suffix)")
            try? FileManager.default.moveItem(at: src, to: dst)
        }
    }

    /// 服务器列表的 JSON 备份（不含密码/私钥）：每次落盘后重写一份；
    /// 磁盘库出问题导致列表为空时，启动时从这里恢复。id 跟 Keychain
    /// 里的凭据对得上，恢复后密码不用重填。
    private struct ServerBackupDTO: Codable {
        var id: UUID
        var name: String
        var host: String
        var port: Int
        var username: String
        var group: String
        var authMethod: String
        var isFavorite: Bool
        var colorTag: String
    }

    private static func backupFileURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("zzuu-ssh-servers-backup.json")
    }

    /// 写备份：读失败（fetch 返回 nil）时不动备份，别用读失败扮成的
    /// 空列表覆盖它；真空（删光了）才写空备份。
    private func writeBackup() {
        guard let url = Self.backupFileURL(), let dtos = fetchServers()?.map({
            ServerBackupDTO(id: $0.id, name: $0.name, host: $0.host, port: $0.port, username: $0.username, group: $0.group, authMethod: $0.authMethod.rawValue, isFavorite: $0.isFavorite, colorTag: $0.colorTag)
        }) else { return }
        guard let data = try? JSONEncoder().encode(dtos) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func restoreFromBackupIfNeeded() {
        guard fetchServers()?.isEmpty == true, let url = Self.backupFileURL(),
              let data = try? Data(contentsOf: url),
              let dtos = try? JSONDecoder().decode([ServerBackupDTO].self, from: data),
              !dtos.isEmpty else { return }
        for dto in dtos {
            context.insert(Server(id: dto.id, name: dto.name, host: dto.host, port: dto.port, username: dto.username, group: dto.group, authMethod: AuthMethod(rawValue: dto.authMethod) ?? .password, isFavorite: dto.isFavorite, colorTag: dto.colorTag))
        }
        save()
        NSLog("ServerStore: 磁盘库是空的，已从备份恢复 %ld 台服务器。", dtos.count)
    }

    /// 后台启动时跳过的启动工作，回到前台补跑（第 8 轮 M-08）。
    /// 幂等：前台正常启动时 init 里已做过，直接返回；后台启动后第一次
    /// .active 时跑一次，Spotlight 索引与 CloudKit 拉取与 init 里的
    /// 前台路径完全相同（只是时间点挪后了）。
    func resumeDeferredStartupWork() {
        guard !deferredStartupDone else { return }
        deferredStartupDone = true
        SpotlightIndexer.shared.indexAll(servers: servers)
        Task { await CloudSyncService.shared.pullNow() }
    }

    /// 读失败返回 nil（调用方区分“真空”和“读失败”）；成功返回列表（可能为空）。
    private func fetchServers() -> [Server]? {
        let descriptor = FetchDescriptor<Server>(
            sortBy: [SortDescriptor(\.group), SortDescriptor(\.name)]
        )
        do {
            return try context.fetch(descriptor)
        } catch {
            NSLog("ServerStore: 读取服务器列表失败：%@", error.localizedDescription)
            return nil
        }
    }

    /// 全部服务器，按 group、name 排序（列表每次读时现查，不缓存）
    var servers: [Server] {
        // (第 8 轮 L-10) 读失败不再扮成空列表：磁盘库打不开时列表页会显示
        // “还没有服务器”的空态，用户会以为服务器全丢了；记一条日志，
        // 返回空数组的行为本身不变（返回类型不改，不牵连调用方）。
        fetchServers() ?? []
    }

    /// 按分组归类的服务器；group 为 "" 的归到“未分组”键下
    var groupedServers: [String: [Server]] {
        Dictionary(grouping: servers) { $0.group.isEmpty ? "未分组" : $0.group }
    }

    // MARK: - v2：搜索 + 排序（列表每次读时现算，不缓存）

    /// 搜索 + 排序后的分组列表（按“未分组”在前、其余按名字排的组序返回）。
    /// 搜索框按名字 / host / 分组匹配（不区分大小写，任意一项命中即留）；
    /// 排序只影响组内顺序：收藏优先（默认）让收藏的行排在组内最上面。
    func visibleGroups(searchText: String, sort: ServerSortOption) -> [ServerGroup] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var filtered = servers
        if !query.isEmpty {
            filtered = filtered.filter { server in
                server.name.lowercased().contains(query)
                    || server.host.lowercased().contains(query)
                    || server.group.lowercased().contains(query)
            }
        }
        let rawGrouped = Dictionary(grouping: filtered) { $0.group }
        // 组序：未分组（key ""）在最前，其余按名字排。
        let keys = rawGrouped.keys.sorted { a, b in
            if a.isEmpty { return true }
            if b.isEmpty { return false }
            return a.localizedCompare(b) == .orderedAscending
        }
        return keys.map { key in
            ServerGroup(key: key, servers: sortServers(rawGrouped[key] ?? [], by: sort))
        }
    }

    private func sortServers(_ servers: [Server], by sort: ServerSortOption) -> [Server] {
        switch sort {
        case .favoriteFirst:
            return servers.sorted {
                if $0.isFavorite != $1.isFavorite { return $0.isFavorite }
                return $0.displayTitle.localizedCompare($1.displayTitle) == .orderedAscending
            }
        case .name:
            return servers.sorted {
                $0.displayTitle.localizedCompare($1.displayTitle) == .orderedAscending
            }
        case .recent:
            return servers.sorted {
                switch ($0.lastConnectedAt, $1.lastConnectedAt) {
                case (nil, nil):
                    return $0.displayTitle.localizedCompare($1.displayTitle) == .orderedAscending
                case (nil, _):
                    return false
                case (_, nil):
                    return true
                case (let a?, let b?):
                    if a != b { return a > b }
                    return $0.displayTitle.localizedCompare($1.displayTitle) == .orderedAscending
                }
            }
        }
    }

    /// 全部分组名：去重、排序，不含 ""（未分组不算一个组）
    func groups() -> [String] {
        Array(Set(servers.map(\.group))).filter { !$0.isEmpty }.sorted()
    }

    /// 分组改名：组内服务器的 group 全改成新名
    func renameGroup(_ old: String, to new: String) {
        guard !old.isEmpty, old != new else { return }
        let affected = servers.filter { $0.group == old }
        for server in affected {
            server.group = new
        }
        save()
        // v3 同步钩子：组内服务器都改了，逐台记改动。
        for server in affected {
            noteSyncChange(server)
        }
    }

    /// 删除分组：组内服务器的 group 置 ""，回“未分组”，服务器本身不删
    func deleteGroup(_ group: String) {
        guard !group.isEmpty else { return }
        let affected = servers.filter { $0.group == group }
        for server in affected {
            server.group = ""
        }
        save()
        // v3 同步钩子：组内服务器都改了，逐台记改动。
        for server in affected {
            noteSyncChange(server)
        }
    }

    func add(_ server: Server) {
        context.insert(server)
        save()
        SpotlightIndexer.shared.index(server: server)
        // v3 同步钩子：新增后记改动，1.5s 防抖推上云。
        noteSyncChange(server)
    }

    /// 字段已在 @Model 对象上改好，这里只负责落盘
    func update(server: Server) {
        // (第 7 轮 M-02) 改名/改地址后缓存里的旧名字/旧地址要等下次轮询
        // 成功才被覆盖，在此之前小组件显示的是错的名字。名字/地址变了
        // 就删掉旧缓存条目，下次轮询重建（只删变了的，不动其他字段）。
        if let cached = WidgetServerCache.read(serverID: server.id),
           cached.name != server.displayTitle || cached.host != server.host || cached.port != server.port {
            WidgetServerCache.remove(serverID: server.id)
        }
        // (第 20 轮 N01) 同步清轮询快照缓存：缓存键是 server.id，不含 host/port，
        // 改地址后不清理，10 秒内详情页/卡片拿到的还是旧主机的状态。无条件调——
        // 删不存在的条目是 no-op；小组件缓存那个“有条目才比”的条件不能复用
        //（没有小组件条目时比不出变化，但快照缓存里可能已有旧状态）。
        ServerStatusService.dropCachedSnapshot(for: server.id)
        save()
        SpotlightIndexer.shared.index(server: server)
        // v3 同步钩子。
        noteSyncChange(server)
    }

    /// 删除服务器，同时清掉 Keychain 里的密码/私钥与 HostKeyStore 里的 host key
    func delete(_ server: Server) {
        KeychainStore.shared.deleteSecrets(for: server.id)
        HostKeyStore.shared.remove(forHost: server.host, port: server.port)
        context.delete(server)
        save()
        SpotlightIndexer.shared.remove(server: server)
        // (第 7 轮 M-02) 同步清小组件缓存：否则已删的服务器继续出现在
        // 小组件配置的可选列表里，小组件也可能继续显示它的旧状态。
        WidgetServerCache.remove(serverID: server.id)
        // (第 9 轮 M-01) 同步清轮询快照缓存：否则删掉的服务器的快照
        // 永久留在 ServerStatusService 的静态缓存里。
        ServerStatusService.dropCachedSnapshot(for: server.id)
        // (第 8 轮 L-03) 同步清告警状态：否则 overThreshold 里的条目与
        // 历史记录永久残留。
        StatusAlertService.shared.removeServer(server.id)
        // (第 6 轮 L5) 同步清活动日志：否则已删服务器的日志永久留在
        // UserDefaults，且同 id 不会复用、永远没人再读，纯残留。
        ActivityLogStore.shared.clear(serverID: server.id)
        // (第 11 轮 N01) 同步清跳板链：否则其他服务器链里以这台为跳板的那一跳
        // 继续存在，下次连那台服务器时 resolveChain 才抛错（兜底文案是好的，
        // 但用户得手动去设置里清链）。prune 只动 UserDefaults 里的跳板链，
        // 不碰 SwiftData/Keychain/缓存；远端删除路径（applyRemote 调 delete）
        // 下同样该清。
        JumpHostStore.shared.prune(serverID: server.id)
        // v3 同步钩子：记进待删集合，等推时删云端记录。
        noteSyncDelete(server)
    }

    // MARK: - v2：收藏 / 颜色标签 / 复制

    /// 收藏开关：行上点星调用；收藏的默认排在组内最上面。
    func toggleFavorite(_ server: Server) {
        server.isFavorite.toggle()
        save()
        SpotlightIndexer.shared.index(server: server)
        // v3 同步钩子。
        noteSyncChange(server)
    }

    /// 复制一台服务器：新 id、名字后加“ 副本”，分组 / 颜色标签 / 收藏跟着走。
    /// 密码与私钥不复制（Keychain 按 id 存，复制品没有凭据）：复制后用户需重新填密码，
    /// 这一点在左滑“复制”后由列表的提示说明。返回新建的服务器。
    func duplicate(_ server: Server) -> Server {
        let copy = Server(
            name: "\(server.displayTitle) 副本",
            host: server.host,
            port: server.port,
            username: server.username,
            group: server.group,
            authMethod: server.authMethod,
            isFavorite: server.isFavorite,
            colorTag: server.colorTag
        )
        add(copy)
        return copy
    }

    /// 归属地查到后调用：写 location / countryCode 并记缓存时间。
    func updateLocation(_ server: Server, location: String?, countryCode: String?) {
        server.location = location
        server.countryCode = countryCode
        server.locationUpdatedAt = Date()
        save()
        // v3 同步钩子：归属地是服务器字段，跟着同步走。
        noteSyncChange(server)
    }

    /// 归属地查不到时调用：只把 locationUpdatedAt 记成现在（30 天内不再重试），
    /// 已有的 location / countryCode 不动（可能只是这次断网，旧的不一定错）。
    /// v3 同步：这里只写了一个重试时间戳，不记同步钩子（不同步无意义的重试时间）。
    func markLocationAttempt(_ server: Server) {
        server.locationUpdatedAt = Date()
        save()
    }

    // MARK: - v2：快连登记

    /// 快连点“连接”时登记：临时服务器还没进库，先记 id，等连接成功
    /// touchConnected 时再把服务器记到 pendingQuickConnectSave，列表顶部
    /// 出现“是否保存”卡片。
    func registerQuickConnect(_ server: Server) {
        quickConnectCandidateID = server.id
    }

    // MARK: - v2：导入（去重）

    /// 导入解析出的服务器条目：同 host + port + username（host 不区分大小写）
    /// 的算重复，跳过；其余新建入库（密码/私钥本来就不在导出文件里，导入后需重填）。
    /// 返回（新增，跳过）条数，供列表弹结果提示。
    func importDTOs(_ dtos: [ServerExportDTO]) -> (imported: Int, skipped: Int) {
        var imported = 0
        var skipped = 0
        // v3 同步钩子：新入库的逐台记改动（去重跳过的不记）。
        var inserted: [Server] = []
        for dto in dtos {
            // (第 19 轮 N04) 入口 trim 一次：备份 JSON 里 host/username 带空格会原样
            // 入库（连不上 + 去重认不出）；校验（filterValid）不管归一化，只在这里做。
            // 两路调用方（备份导入、SSH 配置导入）一次全盖住，配置导入那路本来就 trim，
            // 再 trim 一次是 no-op。
            let host = dto.host.trimmingCharacters(in: .whitespacesAndNewlines)
            let username = dto.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = dto.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let group = dto.group.trimmingCharacters(in: .whitespacesAndNewlines)
            let exists = servers.contains {
                $0.host.lowercased() == host.lowercased()
                    && $0.port == dto.port
                    && $0.username == username
            }
            if exists {
                skipped += 1
                continue
            }
            let server = Server(
                name: name,
                host: host,
                port: dto.port,
                username: username,
                group: group,
                authMethod: AuthMethod(rawValue: dto.authMethod) ?? .password,
                isFavorite: dto.isFavorite,
                colorTag: dto.colorTag
            )
            context.insert(server)
            inserted.append(server)
            imported += 1
        }
        save()
        if imported > 0 {
            SpotlightIndexer.shared.indexAll(servers: servers)
        }
        for server in inserted {
            noteSyncChange(server)
        }
        return (imported, skipped)
    }

    /// 连接成功后调用：记最后连接时间，标记为可达
    /// v3 同步：不记钩子——连接状态不是配置改动，lastConnectedAt 只在下次
    /// 配置推送时顺带上云 / 拉取时按 LWW 整条覆盖，不为每次连接单独推一次。
    func touchConnected(server: Server) {
        server.lastConnectedAt = Date()
        server.lastKnownReachable = true
        save()
        // 快连的临时服务器：连接成功才有资格弹“是否保存”，记下来等列表消费。
        if quickConnectCandidateID == server.id {
            pendingQuickConnectSave = server
        }
    }

    /// 连接失败后调用：标记为不可达（不改最后连接时间）
    /// v3 同步：不记钩子，理由同 touchConnected。
    func markUnreachable(server: Server) {
        server.lastKnownReachable = false
        save()
    }

    // MARK: - v3：iCloud 同步钩子（只记账，不改本地逻辑）

    /// 增 / 改后调：拉取落盘时（isApplyingRemoteSync）跳过，防推拉循环；
    /// 开关关着时 CloudSyncService 内部只记账不推。
    private func noteSyncChange(_ server: Server) {
        guard !isApplyingRemoteSync else { return }
        CloudSyncService.shared.noteLocalChange(serverID: server.id)
    }

    /// 删除后调：同上，记进待删集合等推时删云端记录。
    private func noteSyncDelete(_ server: Server) {
        guard !isApplyingRemoteSync else { return }
        CloudSyncService.shared.noteLocalDelete(serverID: server.id)
    }

    private func save() {
        // (第 8 轮 L-10) 落盘失败不再 try? 吞掉：磁盘满时 touchConnected /
        // markUnreachable / update 的落盘失败无声丢失（内存里的值还在，
        // 下次启动丢）；记一条日志，不崩，行为不变。
        do {
            try context.save()
            // （第 10 轮 M15）落盘成功清掉上次的失败记录。
            lastSaveError = nil
        } catch {
            NSLog("ServerStore: 保存服务器列表失败：%@", error.localizedDescription)
            // （第 10 轮 M15）记到可观察属性，UI 能提示，不再只有日志。
            lastSaveError = error.localizedDescription
        }
        // 每次落盘后重写一份 JSON 备份：磁盘库再出问题，启动时能从这里恢复。
        writeBackup()
    }
}
