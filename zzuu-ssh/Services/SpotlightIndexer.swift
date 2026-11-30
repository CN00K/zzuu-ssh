//  zzuu-ssh — Spotlight 索引服务器（v2）：CoreSpotlight
//
//  服务器增删改时 ServerStore 同步调 index / remove；App 启动时
//  ServerStore.init 里调一次 indexAll，把已有服务器全量索引进去。
//  索引本身在后台线程做，不挡列表。
//
//  点搜索结果回 App：系统以 NSUserActivity（CSSearchableItemActionType）
//  形式交给 App。App 层（zzuu-sshApp / ContentView，会话工人约定的入口）
//  收到后调 `SpotlightIndexer.handleUserActivity(_:)` 拿服务器 id，
//  再按该 id 找到服务器、打开连接或详情。
//  handleUserActivity 同时发一条 NotificationCenter 通知
//  （SpotlightIndexer.didSelectServer，userInfo 里 "serverID" 为 UUID），
//  App 层两种接法任选其一。
//  注意：本文件只管索引与解析 id，不直接跳终端——跳转是会话工人的事。

import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

final class SpotlightIndexer {
    static let shared = SpotlightIndexer()

    /// App 收到 Spotlight 搜索结果点按时发的通知；userInfo["serverID"] 为 UUID。
    static let didSelectServerNotification = Notification.Name("SpotlightIndexer.didSelectServer")

    private static let domainIdentifier = "zzuu-ssh-servers"

    private init() {}

    // MARK: - 索引维护（ServerStore 调用）

    /// 索引一台服务器（新增 / 修改后都调这个，同一 id 会覆盖旧条目）。
    func index(server: Server) {
        let item = searchableItem(for: server)
        CSSearchableIndex.default().indexSearchableItems([item]) { _ in
            // 索引失败不打扰用户：Spotlight 只是快捷入口，服务器本身不受影响。
        }
    }

    /// 全量重建索引（App 启动、批量导入后调）。
    func indexAll(servers: [Server]) {
        let items = servers.map(searchableItem(for:))
        CSSearchableIndex.default().indexSearchableItems(items) { _ in }
    }

    /// 删除一台服务器时清掉它的索引条目。
    func remove(server: Server) {
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [uniqueIdentifier(for: server.id)]) { _ in }
    }

    /// 清空全部服务器索引（一般不用，留给以后“重建索引”一类入口）。
    func removeAll() {
        CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [Self.domainIdentifier]) { _ in }
    }

    // MARK: - 条目内容

    private func searchableItem(for server: Server) -> CSSearchableItem {
        let attributeSet = CSSearchableItemAttributeSet(contentType: .item)
        attributeSet.title = server.displayTitle
        // 内容：地址 + 分组，搜 host 或分组名也能命中。
        let groupPart = server.group.isEmpty ? "未分组" : server.group
        attributeSet.contentDescription = "\(server.displayAddress) · \(groupPart)"
        attributeSet.keywords = [server.name, server.host, server.username, server.group]
        let item = CSSearchableItem(
            uniqueIdentifier: uniqueIdentifier(for: server.id),
            domainIdentifier: Self.domainIdentifier,
            attributeSet: attributeSet
        )
        return item
    }

    private func uniqueIdentifier(for serverID: UUID) -> String {
        "zzuu-ssh-server-\(serverID.uuidString)"
    }

    // MARK: - 点搜索结果回 App 的入口（供 App 层调用）

    /// 解析 Spotlight 点按带来的 NSUserActivity，返回被点的服务器 id；
    /// 不是 Spotlight 来的 activity 返回 nil。
    /// App 层用法（在 zzuu-sshApp 或 ContentView 的 onContinueUserActivity 里）：
    ///     if let id = SpotlightIndexer.handleUserActivity(activity) { …按 id 打开服务器… }
    /// 同时会发 didSelectServerNotification 通知，监听通知的写法也行。
    /// 注意：CSSearchableItemAttributeSet(contentType:) 与
    /// CSSearchableItemActionType 的确切 API 形态未经本机编译核对，
    /// v3 CI 编译时核对。
    @discardableResult
    static func handleUserActivity(_ activity: NSUserActivity) -> UUID? {
        guard activity.activityType == CSSearchableItemActionType,
              let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              identifier.hasPrefix("zzuu-ssh-server-") else {
            return nil
        }
        let uuidString = String(identifier.dropFirst("zzuu-ssh-server-".count))
        guard let id = UUID(uuidString: uuidString) else { return nil }
        NotificationCenter.default.post(
            name: didSelectServerNotification,
            object: nil,
            userInfo: ["serverID": id]
        )
        return id
    }
}
