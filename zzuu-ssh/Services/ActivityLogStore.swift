//  zzuu-ssh — 服务器活动日志（v3 U9）
//
//  UserDefaults 里存一份 JSON：serverID → [时间、动作描述]，
//  每台上限 200 条（超了丢最旧的）。只记本详情页里发生的操作——
//  快捷操作（重启/更新）、快捷安装、容器启停、环境检测刷新；
//  连接记录由会话工人那边调（不归这里，连接事件以后再接）。
//  读/写都在主线程调（详情页里用），不碰 SwiftData。

import Foundation

// MARK: - 一条记录

struct ActivityLogEntry: Codable, Identifiable, Equatable {
    var id: UUID
    var date: Date
    /// 动作描述，如“安装 Docker（完成，退出码 0）”“重启服务器”。
    var action: String

    init(id: UUID = UUID(), date: Date = Date(), action: String) {
        self.id = id
        self.date = date
        self.action = action
    }
}

// MARK: - 存储

final class ActivityLogStore {
    static let shared = ActivityLogStore()

    /// 每台服务器最多留 200 条。
    static let maxEntriesPerServer = 200

    private static let defaultsKey = "me.zzuu.zzuu-ssh.activityLog.v1"

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// 记一条（新记录放最前面，超 200 条丢最旧的）。
    func append(serverID: UUID, action: String) {
        let entry = ActivityLogEntry(action: action)
        lock.lock()
        defer { lock.unlock() }
        var all = loadLocked()
        var entries = all[serverID.uuidString] ?? []
        entries.insert(entry, at: 0)
        if entries.count > Self.maxEntriesPerServer {
            entries = Array(entries.prefix(Self.maxEntriesPerServer))
        }
        all[serverID.uuidString] = entries
        saveLocked(all)
    }

    /// 一台服务器的记录（新的在前）；没有记过返回 []。
    func entries(for serverID: UUID) -> [ActivityLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()[serverID.uuidString] ?? []
    }

    /// 清空一台服务器的记录（删服务器时由 ServerStore 调用，第 6 轮 L5）。
    /// 本来就没有记录时不重写整份 JSON（也避免坏数据时把空字典写回去）。
    func clear(serverID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        var all = loadLocked()
        guard all.removeValue(forKey: serverID.uuidString) != nil else { return }
        saveLocked(all)
    }

    // MARK: - 私有：JSON 编解码（坏数据返回空字典，不崩）

    private func loadLocked() -> [String: [ActivityLogEntry]] {
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: [ActivityLogEntry]].self, from: data)) ?? [:]
    }

    private func saveLocked(_ all: [String: [ActivityLogEntry]]) {
        guard let data = try? JSONEncoder().encode(all) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
