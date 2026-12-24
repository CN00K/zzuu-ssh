//  zzuu-ssh — 多会话 store：远程/本地终端 tab 的创建、切换、关闭与冷启动恢复
//
//  契约（别的工人都按这个对齐，形状不变）：
//  - TerminalSession / sessions / activeSessionID / open(server:) / openLocal() /
//    close(id:) / activate(id:) —— open 是 async throws（connect 本身是 async，
//    不写 async 没法调；失败时把错误原样抛给调用方，不在这里吞掉、不弹提示）。
//  - open(server:) 用 SSHConnectionManager.shared.connect(server:) 建会话。
//  - restore(servers:) / reconnect(id:) / activateNext() / activatePrevious() 是
//    本文件内加的辅助方法，不改上面那个契约形状。
//  - 连接只在后台做：connect 跑在 NIO event loop（后台线程）上，这里 await 它，
//    不阻塞主线程。
//  - 本地终端不在启动时自动建：restore 只恢复 tab 条目（dataSource 为 nil），
//    iSH 只在用户点 tab 里的“启动本地终端”时才 boot，启动路径保持轻。
//  - dataSource == nil 的含义：远程 = 未连接 / 已断开（恢复出来的 tab、或重连
//    失败的 tab）；本地 = 未启动。容器据此显示“已断开”占位 + 重连按钮。
import Foundation
import Observation

/// 多终端会话：每台服务器一个 tab，同一台重复点就切到已有的 tab，不重复建。
@Observable
@MainActor
final class TerminalSessionStore {

    struct TerminalSession: Identifiable {
        let id: UUID
        var title: String
        var isLocal: Bool
        var server: Server?
        var dataSource: (any TerminalDataSource)?
    }

    /// 打开的会话 tab（顺序 = tab 条顺序）。
    var sessions: [TerminalSession] = []
    /// 当前活动的 tab id。
    var activeSessionID: UUID?
    /// 会话容器是否滑出来（ContentView 的覆盖层据此显示/隐藏；容器常驻挂载，
    /// 绝不卸载——TerminalPageView 的 onDisappear 会关数据源，卸载容器等于
    /// 断掉全部会话）。
    var isContainerPresented = false
    /// 冷启动恢复只跑一次（生物锁解开后由 ContentView 触发一次）。
    private(set) var hasRestored = false

    // MARK: - v4 镜像输入（实时版：同一份输入字节发给多个会话）
    //
    // 注意：这不是“批量命令”（同一条命令发到多台服务器）——批量命令是
    // 候选功能，待老大确认，不在这里实现。镜像输入只在用户实时打字 /
    // 粘贴时把字节同步发给选中的其他会话。
    // 状态只放内存，不进 UserDefaults 持久化：下次启动默认关闭，不留残留。

    /// 镜像输入总开关。
    var mirrorEnabled = false
    /// 参与镜像的目标会话 tab id（只含“除当前活动会话外”的会话；
    /// 目标已断开时发送时跳过，不弹错——见 TerminalPageView 的 coordinator）。
    var mirrorTargetIDs: Set<UUID> = []

    /// 正在重连的会话 id（防同一 tab 被连点两次并发建连；失败的那个建连对象
    /// 没人持有时由 SSHShellSession/LocalTerminalManager 的 deinit 关掉）。
    private var connectingIDs: Set<UUID> = []

    // MARK: - UserDefaults 持久化（只存 id，不存任何凭据）

    /// 远程 tab：[{id: tab UUID, server: 服务器 UUID}]，顺序 = tab 条顺序。
    private static let serverTabsKey = "zzuu-ssh.sessions.serverTabs"
    /// 当前活动 tab 的 UUID。
    private static let activeTabIDKey = "zzuu-ssh.sessions.activeTabID"
    /// 本地 tab 的 UUID（本地终端开没开由它在不在 sessions 里决定）。
    private static let localTabIDKey = "zzuu-ssh.sessions.localTabID"
    /// 本地终端开没开。
    private static let localOpenKey = "zzuu-ssh.sessions.localOpen"

    // MARK: - 打开 / 切换 / 关闭

    /// 点服务器开会话：同一台已有 tab 就切过去（已断开的先重连），不重复建连；
    /// 没有才新建连接。失败时抛给调用方（列表页弹中文提示、走 host key 流程）。
    func open(server: Server) async throws {
        if let existing = sessions.first(where: { !$0.isLocal && $0.server?.id == server.id }) {
            if existing.dataSource == nil {
                try await reconnect(id: existing.id)
            } else {
                activate(id: existing.id)
            }
            return
        }
        let dataSource = try await SSHConnectionManager.shared.connect(server: server)
        // 第 4 轮审计 C-10：connect 回来后先查取消。用户已离开页面
        //（SwiftUI .task 已取消），就别再建 tab，关掉刚建好的连接直接返回。
        if Task.isCancelled {
            dataSource.close()
            return
        }
        // await 期间可能有另一路 open() 已建好同服 tab（双击）：复用它，
        // 关掉自己这路新建的连接，不建重复 tab（第 2 轮审计 #15）。
        if let existing = sessions.first(where: { !$0.isLocal && $0.server?.id == server.id }) {
            dataSource.close()
            activate(id: existing.id)
            if existing.dataSource == nil {
                try await reconnect(id: existing.id)
            }
            return
        }
        let session = TerminalSession(
            id: UUID(),
            title: server.displayTitle,
            isLocal: false,
            server: server,
            dataSource: dataSource
        )
        sessions.append(session)
        activeSessionID = session.id
        persist()
    }

    /// 开本地终端 tab：已有就切过去（未启动的先启动），没有才新建。
    /// 注意：这里会 boot iSH，只在用户主动操作时调，启动恢复绝不调它。
    func openLocal() async throws {
        if let existing = sessions.first(where: { $0.isLocal }) {
            if existing.dataSource == nil {
                try await reconnect(id: existing.id)
            } else {
                activate(id: existing.id)
            }
            return
        }
        let manager = LocalTerminalManager()
        try await manager.startSession()
        // 第 4 轮审计 C-10：同 open()，取消了就别建 tab，关掉刚建好的会话。
        if Task.isCancelled {
            manager.close()
            return
        }
        // await 期间可能有另一路 openLocal() 已建好本地 tab（双击）：复用它，
        // 关掉自己这路新建的会话，不建重复 tab（第 2 轮审计 #15）。
        if let existing = sessions.first(where: { $0.isLocal }) {
            manager.close()
            activate(id: existing.id)
            if existing.dataSource == nil {
                try await reconnect(id: existing.id)
            }
            return
        }
        let session = TerminalSession(
            id: UUID(),
            title: "本地 · iSH",
            isLocal: true,
            server: nil,
            dataSource: manager
        )
        sessions.append(session)
        activeSessionID = session.id
        persist()
    }

    /// 切到指定 tab（不存在的 id 直接忽略）。
    /// v4 镜像：新活动会话不再是镜像目标（它自己就是输入源），从目标里去掉。
    func activate(id: UUID) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        activeSessionID = id
        mirrorTargetIDs.remove(id)
        persist()
    }

    /// 切到下一个 tab（到头回绕到第一个）。
    func activateNext() {
        step(1)
    }

    /// 切到上一个 tab（到头回绕到最后一个）。
    func activatePrevious() {
        step(-1)
    }

    /// 关一个 tab：关数据源、从列表里去掉、同步持久化。
    /// 关的是当前活动 tab 时切到相邻 tab；关完一个不剩时把容器滑下去。
    /// v4 镜像：关掉的会话同时从镜像目标里去掉，不留野 id。
    func close(id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let session = sessions[index]
        session.dataSource?.close()
        sessions.remove(at: index)
        mirrorTargetIDs.remove(id)
        if activeSessionID == id {
            if sessions.isEmpty {
                activeSessionID = nil
            } else {
                activeSessionID = sessions[min(index, sessions.count - 1)].id
            }
        }
        if sessions.isEmpty {
            isContainerPresented = false
        }
        persist()
    }

    // MARK: - v4 镜像输入

    /// 可参与镜像的候选会话：除当前活动会话外的全部已开会话（含已断开的，
    /// 断开的只是发送时跳过，仍可留在选择里）。
    var mirrorCandidates: [TerminalSession] {
        sessions.filter { $0.id != activeSessionID }
    }

    /// 当前真正会收到镜像字节的会话：选中的、且不是当前活动的。
    /// dataSource == nil（已断开）的会话仍在里面，发送时由调用方跳过。
    var mirrorTargets: [TerminalSession] {
        sessions.filter { mirrorTargetIDs.contains($0.id) && $0.id != activeSessionID }
    }

    /// (第 8 轮审计 R8-09) 默认镜像目标：除当前活动外的远程会话，
    /// 不含本地 iSH 会话。镜像的典型用途是同一份输入发给多台远程
    /// 服务器；默认把本地 shell 也选上，用户在远程敲的命令（含
    /// 粘贴的、带 sudo/rm 的）会原样在本地 Alpine 里再执行一遍，
    /// 多半不是本意且可能误删本地文件。本地会话仍在
    /// mirrorCandidates 里、仍可手动勾选（toggleMirrorTarget 不拦），
    /// 只是任何“默认/全选”路径都不自动带上它。
    private var defaultMirrorTargetIDs: Set<UUID> {
        Set(mirrorCandidates.filter { !$0.isLocal }.map(\.id))
    }

    /// 开 / 关镜像。打开时默认选除当前活动外的全部远程会话
    ///（R8-09：不含本地会话；已有手动选择时保留它，手动勾过的
    /// 本地会话不会被这里清掉）；关掉即停，不留残留（选择本身留在
    /// 内存，下次打开恢复；不写 UserDefaults，下次启动默认关闭）。
    func setMirrorEnabled(_ enabled: Bool) {
        mirrorEnabled = enabled
        if enabled, mirrorTargetIDs.isEmpty {
            mirrorTargetIDs = defaultMirrorTargetIDs
        }
    }

    /// 勾选 / 取消一个目标会话（当前活动会话拒绝加入：它自己就是输入源）。
    func toggleMirrorTarget(id: UUID) {
        guard id != activeSessionID else { return }
        if mirrorTargetIDs.contains(id) {
            mirrorTargetIDs.remove(id)
        } else {
            mirrorTargetIDs.insert(id)
        }
    }

    /// 全选除当前活动外的全部远程会话（R8-09：与默认选择同口径，
    /// 不自动带本地会话；要镜像到本地请手动勾选那一行。注意容器页
    /// 按钮文案仍是“全选”，本地 tab 在场时字面不完全准确——改文案
    /// 在 TerminalContainerView，不在本轮范围）。
    func selectAllMirrorTargets() {
        mirrorTargetIDs = defaultMirrorTargetIDs
    }

    // MARK: - 重连（容器里“已断开”占位页的按钮、本地 tab 的“重启”都走这里）

    /// 页内重连成功后把新数据源写回 store（第 13 轮 M02）：
    /// 页内 reconnect() 是旧入口，不走下面的 store.reconnect；不写回时
    /// store 里留着已关的旧数据源，镜像输入按 store 的目标转发会静默丢进
    /// 已关会话。只按 id 定位写回（await 期间 tab 可能被关，找不到返回
    /// false，调用方关掉新建的连接，不沿用旧下标——与 reconnect 同款）。
    /// - Returns: 是否写回成功（tab 还在）。
    func replaceDataSource(id: UUID, dataSource: (any TerminalDataSource)?) -> Bool {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return false }
        sessions[index].dataSource = dataSource
        return true
    }

    /// 重连一个已断开 / 未启动的 tab：先关掉旧数据源（幂等），再建新的。
    /// 成功后切到这个 tab；失败时抛给调用方，不在这里吞掉。
    /// (第 6 轮审计 I-14) 失败分支必须把 dataSource 置 nil：以前 startSession
    /// 抛错后直接走，dataSource 没动，留下一个已关、但非 nil 的 dataSource，
    /// 占位页只认 dataSource == nil，store 以为已连接、实际已关。
    func reconnect(id: UUID) async throws {
        guard sessions.contains(where: { $0.id == id }) else { return }
        guard !connectingIDs.contains(id) else { return }
        connectingIDs.insert(id)
        defer { connectingIDs.remove(id) }

        // 先按值取一份（isLocal / server 在重连期间不会变），建连放局部变量里；
        // await 期间用户可能关了别的 tab，sessions 下标会移位，写回时必须按 id
        // 重新定位，不能沿用 await 之前那个 index（第 2 轮审计 #2）。
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        session.dataSource?.close()
        let newDataSource: (any TerminalDataSource)?
        do {
            if session.isLocal {
                let manager = LocalTerminalManager()
                try await manager.startSession()
                newDataSource = manager
            } else if let server = session.server {
                newDataSource = try await SSHConnectionManager.shared.connect(server: server)
            } else {
                // 既非本地又无 server：没有数据源，写回 nil 即占位态。
                newDataSource = nil
            }
        } catch {
            // 建连失败：把 dataSource 置 nil（占位页认 nil 显示“已断开”），
            // 再把错误抛给调用方。
            if let index = sessions.firstIndex(where: { $0.id == id }) {
                sessions[index].dataSource = nil
            }
            throw error
        }
        // (第 6 轮审计 I-14) 与第 4 轮 C-10 同类：open() 有取消检查，
        // reconnect 没有。已取消就关掉新建的连接、写回 nil，不切 tab。
        if Task.isCancelled {
            newDataSource?.close()
            if let index = sessions.firstIndex(where: { $0.id == id }) {
                sessions[index].dataSource = nil
            }
            return
        }
        guard let index = sessions.firstIndex(where: { $0.id == id }) else {
            // 本 tab 在建连期间已被关掉：新建的连接没人要，关掉它，
            // 绝不能写到别的 tab 上。
            newDataSource?.close()
            return
        }
        sessions[index].dataSource = newDataSource
        activate(id: id)
    }

    // MARK: - 冷启动恢复（生物锁解开后跑一次，只恢复 tab 条目）

    /// App 启动（且生物锁解开）后恢复 tab 列表：
    /// - 远程 tab 按存的顺序恢复出来，但不自动连（dataSource 为 nil，显示“已断开”，
    ///   点进去再连）；只有之前活动的那个远程会话自动重连一次。
    /// - 本地 tab 只恢复条目，不 boot iSH（点进去再启动）。
    /// - 服务器已被删的 tab、以及恢复失败的 tab：前者直接丢掉，后者留着标“已断开”，
    ///   两种情况都不崩。
    func restore(servers: [Server]) async {
        guard !hasRestored else { return }
        hasRestored = true

        let defaults = UserDefaults.standard
        var restored: [TerminalSession] = []

        let savedTabs = defaults.array(forKey: Self.serverTabsKey) as? [[String: String]] ?? []
        for entry in savedTabs {
            guard let tabID = UUID(uuidString: entry["id"] ?? ""),
                  let serverID = UUID(uuidString: entry["server"] ?? ""),
                  let server = servers.first(where: { $0.id == serverID })
            else { continue }  // 服务器已删：这个 tab 直接丢掉
            restored.append(TerminalSession(
                id: tabID,
                title: server.displayTitle,
                isLocal: false,
                server: server,
                dataSource: nil
            ))
        }

        if defaults.bool(forKey: Self.localOpenKey),
           let localIDString = defaults.string(forKey: Self.localTabIDKey),
           let localID = UUID(uuidString: localIDString) {
            restored.append(TerminalSession(
                id: localID,
                title: "本地 · iSH",
                isLocal: true,
                server: nil,
                dataSource: nil
            ))
        }

        sessions = restored
        if let activeString = defaults.string(forKey: Self.activeTabIDKey),
           let activeID = UUID(uuidString: activeString),
           restored.contains(where: { $0.id == activeID }) {
            activeSessionID = activeID
        } else {
            activeSessionID = restored.first?.id
        }

        // 只自动重连之前活动的那个远程会话；其余 tab 不自动连。
        // 失败也不抛：tab 留着，显示“已断开”，用户点进去再连。
        if let activeID = activeSessionID,
           let active = sessions.first(where: { $0.id == activeID }),
           !active.isLocal, active.server != nil {
            try? await reconnect(id: activeID)
        }
        persist()
    }

    // MARK: - 内部

    private func step(_ delta: Int) {
        guard !sessions.isEmpty else { return }
        let current = sessions.firstIndex(where: { $0.id == activeSessionID }) ?? 0
        let next = (current + delta + sessions.count) % sessions.count
        activate(id: sessions[next].id)
    }

    /// 每次改动都同步写回 UserDefaults（开/关/切 tab 都调）。
    private func persist() {
        let tabs: [[String: String]] = sessions
            .filter { !$0.isLocal }
            .compactMap { session in
                guard let serverID = session.server?.id else { return nil }
                return ["id": session.id.uuidString, "server": serverID.uuidString]
            }
        UserDefaults.standard.set(tabs, forKey: Self.serverTabsKey)
        UserDefaults.standard.set(activeSessionID?.uuidString, forKey: Self.activeTabIDKey)
        let local = sessions.first(where: { $0.isLocal })
        UserDefaults.standard.set(local != nil, forKey: Self.localOpenKey)
        UserDefaults.standard.set(local?.id.uuidString, forKey: Self.localTabIDKey)
    }
}
