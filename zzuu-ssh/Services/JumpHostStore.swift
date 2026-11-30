//  zzuu-ssh — 跳板机链存储
//
//  按目标服务器 id 存一条跳板链：[跳板服务器 id]，按连接顺序排
//  （先连第一台跳板机，再逐跳跳到目标服务器；每跳单独校验主机密钥，
//  F18 各跳分别生效）。
//
//  存 UserDefaults JSON（key 见下），不改 Server.swift、不动 ServerStore
//  的 SwiftData 容器——服务器管理是另一个工人的文件。

import Foundation
import SwiftUI

/// 跳板链：目标服务器 id → 按连接顺序的跳板服务器 id 列表。
/// `@Observable @MainActor`，视图直接读；`shared` 供引擎层（manager、
/// 端口转发）在后台读链。
@Observable
@MainActor
public final class JumpHostStore {

    public static let shared = JumpHostStore()

    /// UserDefaults key（与 Keychain 的 service 同前缀，别改）。
    private static let storageKey = "me.zzuu.zzuu-ssh.jumpChains"

    /// 目标服务器 id → 跳板服务器 id 列表（按连接顺序）。
    private(set) var chains: [UUID: [UUID]] = [:] {
        didSet { persist() }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([UUID: [UUID]].self, from: data) {
            chains = decoded
        }
    }

    /// 取一台服务器的跳板链（无链返回空数组）。
    func chain(for serverID: UUID) -> [UUID] {
        chains[serverID] ?? []
    }

    /// 存一条链：去目标自己（不能跳到自己）、去重保序；
    /// 空链即删链（不留空数组占位）。
    func setChain(_ chain: [UUID], for serverID: UUID) {
        var seen = Set<UUID>()
        let cleaned = chain.filter { $0 != serverID && seen.insert($0).inserted }
        if cleaned.isEmpty {
            chains.removeValue(forKey: serverID)
        } else {
            chains[serverID] = cleaned
        }
    }

    /// 删一台服务器的链。
    func removeChain(for serverID: UUID) {
        chains.removeValue(forKey: serverID)
    }

    /// 服务器被删时调用：把它从所有链里摘掉，并删掉它自己的链。
    /// （ServerStore.delete 是另一个工人的文件，这里只提供接口，
    /// 接线由协调人决定——不自动 hook，避免跨工人文件互相改。）
    func prune(serverID: UUID) {
        // (第 12 轮 R12-N03) 先快照再遍历：以前在遍历 chains.keys 的同时调
        // removeValue 改字典结构，轻则某条链被跳过漏清，重则触发运行时的
        // 迭代检查。语义与调用位置一字不动。
        for key in Array(chains.keys) {
            chains[key]?.removeAll { $0 == serverID }
            if chains[key]?.isEmpty == true {
                chains.removeValue(forKey: key)
            }
        }
        chains.removeValue(forKey: serverID)
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(chains) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}
