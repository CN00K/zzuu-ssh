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
    var storeRecoveryHappened = false
    /// 极端兜底：重建新库也失败、被迫退到内存库。此时列表仍能打开，
    /// 但重启会丢数据；列表页每次出现都弹警告，直到重装修好。
    var isInMemoryStore = false

    init(isBackgroundLaunch: Bool = false) {
        do {
            self.container = try ModelContainer(for: Server.self)
        } catch {
            // 磁盘库打不开时绝不能悄悄退到内存库：之前就是这么丢数据的——
            // 内存里的服务器看着正常，手机一重启全没了，列表还扮成空态。
            // 先把打不开的旧库文件挪到一边（不删，留着以后抢救），再建一个
            // 新的磁盘库；这次起添加的服务器正常落盘。建新库也失败时才退到
            // 内存库，并立旗让列表页警告用户。
            NSLog("ServerStore: 磁盘数据库打不开：%@，挪走旧库重建。", error.localizedDescription)
            Self.quarantineBrokenStore()
            do {
                self.container = try ModelContainer(for: Server.self)
                storeRecoveryHappened = true
            } catch {
                NSLog("ServerStore: 重建数据库也失败：%@，退到内存库（重启会丢数据）。", error.localizedDescription)
                self.container = try! ModelContainer(for: Server.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
                isInMemoryStore = true
            }
        }
        self.context = ModelContext(container)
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
            KeychainStore.shared.deleteSecrets(for: orphanID)
        }
        UserDefaults.standard.removeObject(forKey: Self.quickConnectCandidateIDKey)
    }

    /// 把打不开的 SwiftData 库文件（default.store + -wal + -shm）挪到一边，
    /// 让重建能拿到一个干净的新库。文件只改名、不删除：旧库里的服务器记录
    /// 还在磁盘上，以后有办法能抢救回来。
    private static func quarantineBrokenStore() {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        for suffix in ["", "-wal", "-shm"] {
            let url = support.appendingPathComponent("default.store\(suffix)")
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let dest = support.appendingPathComponent("default.store.corrupt-\(stamp)\(suffix)")
            try? FileManager.default.moveItem(at: url, to: dest)
        }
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

    /// 全部服务器，按 group、name 排序（列表每次读时现查，不缓存）
    var servers: [Server] {
        let descriptor = FetchDescriptor<Server>(
            sortBy: [SortDescriptor(\.group), SortDescriptor(\.name)]
        )
        // (第 8 轮 L-10) 读失败不再扮成空列表：磁盘库打不开时列表页会显示
        // “还没有服务器”的空态，用户会以为服务器全丢了；记一条日志，
        // 返回空数组的行为本身不变（返回类型不改，不牵连调用方）。
        do {
            return try context.fetch(descriptor)
        } catch {
            NSLog("ServerStore: 读取服务器列表失败：%@", error.localizedDescription)
            return []
        }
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
        } catch {
            NSLog("ServerStore: 保存服务器列表失败：%@", error.localizedDescription)
        }
    }
}
