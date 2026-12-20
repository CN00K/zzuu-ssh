//  zzuu-ssh — iCloud 同步（v3）：服务器列表 + 密钥同步到 CloudKit 私有库
//
//  设计（只读 Server.swift，不改模型；不碰 pbxproj / entitlements）：
//  - 两类 CKRecord，都放在私有库 privateDB 的默认 zone（不建自定义 zone，
//    不用 CKFetchRecordZoneChangesOperation / serverChangeToken）：
//      "ZZUU_Server"       recordName = Server.id.uuidString，全部 Server 字段
//                          （不含密码/私钥）；删除时用 modifyRecords 删云端记录。
//      "ZZUU_ServerSecret" recordName = "secret-" + Server.id.uuidString
//                          （必须加前缀：同一 zone 内 recordID 不分类型唯一，
//                          与服务器记录共用名会撞 ID），字段只有两段 AES-GCM 密文
//                          （encryptedPassword / encryptedPrivateKey，Data）。
//  - 密钥材料先加密再上传：同步密钥是本机 Keychain 里随机生成的 32 字节
//    （account "sync-key"，见 loadOrCreateSyncKey），AES-GCM 加密，
//    同步密钥本身永不上传。同步密钥优先以 kSecAttrSynchronizable 存进
//    iCloud 钥匙串，这样同一 Apple ID 的其他设备才能解密；若 iCloud 钥匙串
//    未开 / 写入失败，退到本机 Keychain（isSyncKeyShared = false），
//    此时密码在新设备上解不开——服务器列表照常同步，密码需重填，不崩。
//  - 冲突：最后修改时间优先（LWW），不用 Server.updatedAt（模型不让改）。
//    以 CloudKit 的 record.modificationDate 为准；本地改动时间用
//    UserDefaults 里的 dirtyAt（ServerStore 钩子记）比对；
//    上次同步成功的远端 modificationDate 记在 lastSynced 里。
//    远端删除的发现办法：全量拉取后做集合比对——已同步过（在 lastSynced 里）
//    但远端没了、本地又没改过，就是别处删的，本地跟着删。
//  - 同步时机：ServerStore 增删改后记 dirty 并 1.5s 防抖推；
//    App 启动时拉一次（ServerStore.init 里 attach 后自动拉）；
//    设置页“立即同步”手动拉 + 推。全部 CloudKit 请求与加解密走
//    Task.detached（后台线程），主线程只做 UI 状态与 SwiftData 落盘。
//  - 本地优先：任何一步失败只写中文提示（lastMessage），不抛到界面、不崩、
//    不阻塞本地使用。开关关了只停同步，不删云端记录。
//
//  ⚠️ v3 CI 必须核对（本机无 Swift 工具链，未编译）：
//  1. CloudKit async API 签名：accountStatus()、records(matching:)、
//     modifyRecords(saving:deleting:savePolicy:) 三处的 async 返回值
//     以 Xcode 报错为准；若签名不同，改用 CKQueryOperation /
//     CKModifyRecordsOperation（回调版），本文件的调用点已集中在
//     fetchAllRemote / uploadChanges 两个静态函数里，只改这两处。
//  2. kSecAttrSynchronizable 的读写法：同步密钥用
//     kSecAttrSynchronizableAny 查、kSecAttrSynchronizable = true 存；
//     若 Xcode / 真机报同步钥匙串不可用，走本机 Keychain 退路（已实现）。
//  3. 容器标识 iCloud.me.zzuu.zzuu-ssh 必须与 entitlements 里的一致
//     （见文件末尾“协调人待办”）；容器未开通时首次操作会报
//     permissionFailure / serverRejected，已映射成中文提示，不崩。
//  4. CKRecord 的 Int64 / Bool 字段读写：本文件用 Int64 存布尔（0/1），
//     解码时 as? Int64；若 CloudKit 控制台把字段建成其他类型会读不到，
//     以首次保存后控制台的实际类型为准。

import CloudKit
import CryptoKit
import Foundation
import Security

// MARK: - 错误（中文，直接显示给用户）

enum CloudSyncError: Error, LocalizedError {
    /// iCloud 不可用（原因已写成中文）。
    case iCloudUnavailable(String)
    /// 同步密钥生成 / 读取失败。
    case syncKeyUnavailable(String)
    /// 远端密文解不开（通常是同步密钥没同步到本设备）。
    case secretDecryptFailed
    /// CloudKit 底层错误（已转中文见 friendlyMessage）。
    case cloudKit(Error)

    var errorDescription: String? {
        switch self {
        case .iCloudUnavailable(let reason):
            return reason
        case .syncKeyUnavailable(let detail):
            return "同步密钥不可用：\(detail)"
        case .secretDecryptFailed:
            return "云端密码解不开（同步密钥未同步到本设备），请在本设备重新输入密码。"
        case .cloudKit(let error):
            return CloudSyncService.friendlyMessage(for: error)
        }
    }
}

// MARK: - 同步服务

/// @MainActor：UI 状态（开关 / 可用性 / 提示）只在主线程碰；
/// CloudKit 请求与加解密在 Task.detached 里跑（见 pullNow / pushNow）。
/// 单例，供 ServerStore（钩子）与 SettingsView（开关 / 手动同步）共用。
@Observable
@MainActor
final class CloudSyncService {

    static let shared = CloudSyncService()

    // MARK: - 常量

    /// CloudKit 容器：用默认容器 CKContainer.default()（= iCloud.<运行时 bundle id>）。
    /// 正规签名时即 iCloud.me.zzuu.zzuu-ssh；ESign 证书重签换 bundle id 后
    /// 自动跟证书走（证书有 iCloud 容器但不是 iCloud.me.zzuu.zzuu-ssh，
    /// 写死旧容器在重签包里没有权限、同步必失败）。降级逻辑不变：
    /// 容器不可用只本地用，不崩、不弹误导错误。

    private static let serverRecordType = "ZZUU_Server"
    private static let secretRecordType = "ZZUU_ServerSecret"

    /// 防抖：本地改动后 1.5s 再推，连续改动合并成一次上传。
    private static let pushDebounceNanoseconds: UInt64 = 1_500_000_000

    private static let enabledKey = "zzuu-ssh.cloudSyncEnabled"
    private static let lastSyncedKey = "zzuu-ssh.cloudSync.lastSynced"
    private static let dirtyAtKey = "zzuu-ssh.cloudSync.dirtyAt"
    private static let pendingDeletesKey = "zzuu-ssh.cloudSync.pendingDeletes"
    /// (第 14 轮 M02) 上次拉取时“云端密文用本地密钥解不开”的服务器 id 集合。
    /// 另一台设备用别的密钥加密后，本机读不到旧密钥就地生成新密钥、再以
    /// .allKeys 覆盖云端密文，会让那台设备永久解不开——pushNow 上传密文前
    /// 查这个集合，解不开就跳过这条密文记录的上传（只推服务器记录），
    /// 也不删云端那份密文。拉取时重新核对（解开了或云端已无密文就摘掉）。
    private static let undecryptableSecretsKey = "zzuu-ssh.cloudSync.undecryptableSecrets"

    /// 同步密钥在 Keychain 里的位置（与 KeychainStore 同一个 service，
    /// account "sync-key"；KeychainStore.swift 不在本工人的可改范围，
    /// 所以 SecItem 读写在本文件里自带一份，见 loadOrCreateSyncKey）。
    private static let syncKeyService = "me.zzuu.zzuu-ssh"
    private static let syncKeyAccount = "sync-key"

    // MARK: - UI 状态（设置页直接读）

    /// 同步开关，默认关（用户手动开；免费侧载下容器可能开不通，默认关最稳）。
    var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey) }
    }

    /// iCloud 可用性（unknown = 还没查过）。
    var availability: CloudSyncAvailability = .unknown

    /// 是否正在同步（推或拉），设置页用来转圈 / 禁用按钮。
    var isSyncing = false

    /// 上次同步成功的时间（推或拉任一成功即更新），nil = 从未成功同步过。
    var lastSyncAt: Date?

    /// 给用户的中文状态 / 错误提示（成功也写一句，如“已同步”）。
    /// 失败时只写这一句，不弹 alert、不崩。
    var lastMessage: String?

    /// 同步密钥是否已进 iCloud 钥匙串（true = 其他设备能解密密码；
    /// false = 密码只在本设备能解，新设备需重填）。
    var isSyncKeyShared = false

    /// 设置页的状态行文案（可用性 + 上次同步 + 提示拼成一行）。
    var statusSummary: String {
        switch availability {
        case .unknown:
            return "正在检查 iCloud 状态…"
        case .available:
            if let at = lastSyncAt {
                return "iCloud 可用 · 上次同步 \(at.formatted(date: .numeric, time: .shortened))"
            }
            return "iCloud 可用 · 尚未同步"
        case .unavailable(let reason):
            return "iCloud 不可用，仅本地使用（\(reason)）"
        }
    }

    // MARK: - 内部状态

    /// 已接线的 ServerStore（ServerStore.init 里 attach；拉取结果经它落盘）。
    private weak var store: ServerStore?

    /// 本地改动时间：serverID 字符串 → 改动时间（ServerStore 钩子记）。
    /// 冲突比对用：dirtyAt > 远端 modificationDate 时本地赢。
    private var dirtyAt: [String: Date] = [:]

    /// 上次同步成功的远端 modificationDate：serverID 字符串 → 日期。
    /// 远端删除判定用：在这里面但远端全量拉取里没了 = 别处删的。
    private var lastSynced: [String: Date] = [:]

    /// 本地已删、还没推上云的 serverID（字符串）。
    /// 拉取时跳过这些 id 的“复活”（远端还留着旧记录时不把它拉回来）。
    private var pendingDeletes: Set<String> = []

    /// (第 14 轮 M02) 上次拉取时云端密文解不开的服务器 id（字符串，见上）。
    private var undecryptableSecretIDs: Set<String> = []

    private var pushTask: Task<Void, Never>?

    private init() {
        self.isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        self.dirtyAt = Self.loadDateMap(key: Self.dirtyAtKey)
        self.lastSynced = Self.loadDateMap(key: Self.lastSyncedKey)
        self.pendingDeletes = Set(UserDefaults.standard.stringArray(forKey: Self.pendingDeletesKey) ?? [])
        self.undecryptableSecretIDs = Set(UserDefaults.standard.stringArray(forKey: Self.undecryptableSecretsKey) ?? [])
    }

    // MARK: - 接线与开关

    /// ServerStore.init 里调一次：记下 store；若开关开着，App 启动时拉一次。
    /// 注意：只在开关开着时拉；开关默认关，首装用户不受影响。
    /// (第 8 轮 M-08) deferInitialPull：后台启动时传 true，只记 store、
    /// 不拉——首次拉取挪到回到前台时由 ServerStore.resumeDeferredStartupWork
    /// 补跑，别挤占 25 秒后台预算。
    func attach(store: ServerStore, deferInitialPull: Bool = false) {
        self.store = store
        if isEnabled && !deferInitialPull {
            Task { await pullNow() }
        }
    }

    /// 开关切换（设置页 Toggle 的 set 闭包调这里，不要直接改 isEnabled）。
    /// 开：记开关 → 查 iCloud 可用性 → 可用就拉 + 推一次全量；
    /// 关：只停同步，不删云端记录、不删本地数据。
    func setEnabled(_ on: Bool) async {
        guard on != isEnabled else { return }
        isEnabled = on
        if !on {
            pushTask?.cancel()
            pushTask = nil
            lastMessage = "已关闭 iCloud 同步，仅使用本地数据；云端记录已保留，未删除。"
            return
        }
        await refreshAvailability()
        guard availability == .available else {
            lastMessage = "iCloud 不可用，仅本地使用。"
            return
        }
        await syncNow()
    }

    /// 查 iCloud 账号状态（不建容器、不读写记录，只问账号）。
    /// 免费 Apple ID 未登录 / 受限时这里就返回 unavailable，后面不发请求。
    func refreshAvailability() async {
        do {
            // v3 CI 核对：accountStatus() 的 async 版签名（iOS 15+）。
            let status = try await CKContainer.default().accountStatus()
            switch status {
            case .available:
                availability = .available
            case .noAccount:
                availability = .unavailable("未登录 iCloud，请在系统设置里登录 Apple ID。")
            case .restricted:
                availability = .unavailable("iCloud 受家长控制或描述文件限制。")
            case .couldNotDetermine:
                availability = .unavailable("无法确定 iCloud 状态，请稍后再试。")
            case .temporarilyUnavailable:
                availability = .unavailable("iCloud 暂时不可用，请稍后再试。")
            @unknown default:
                availability = .unavailable("iCloud 状态未知。")
            }
        } catch {
            availability = .unavailable(Self.friendlyMessage(for: error))
        }
    }

    // MARK: - ServerStore 钩子（只记账 + 防抖推，不改本地逻辑）

    /// 本地增 / 改服务器后调：记改动时间，1.5s 后推一次。
    /// 关着开关时只记账不推（重开时 pushNow 会把没进 lastSynced 的全推上）。
    func noteLocalChange(serverID: UUID) {
        dirtyAt[serverID.uuidString] = Date()
        persistDateMap(dirtyAt, key: Self.dirtyAtKey)
        schedulePush()
    }

    /// 本地删服务器后调：记进待删集合（云端记录等推时再删），1.5s 后推一次。
    func noteLocalDelete(serverID: UUID) {
        let key = serverID.uuidString
        dirtyAt.removeValue(forKey: key)
        lastSynced.removeValue(forKey: key)
        pendingDeletes.insert(key)
        // (第 15 轮 N04) 服务器删了，集合里关于它的标记也摘掉：拉取时它已
        // 不在、推送时也不再上传密文，标记再也清不掉，只剩 UserDefaults 里
        // 一条死条目。pendingDeletes 的记账不动（云端记录等推时再删）。
        noteSecretDecryptable(true, serverID: serverID)
        persistDateMap(dirtyAt, key: Self.dirtyAtKey)
        persistDateMap(lastSynced, key: Self.lastSyncedKey)
        UserDefaults.standard.set(Array(pendingDeletes), forKey: Self.pendingDeletesKey)
        schedulePush()
    }

    private func schedulePush() {
        guard isEnabled else { return }
        pushTask?.cancel()
        pushTask = Task {
            try? await Task.sleep(nanoseconds: Self.pushDebounceNanoseconds)
            guard !Task.isCancelled else { return }
            await pushNow()
        }
    }

    // MARK: - 手动同步（设置页“立即同步”）

    /// 先拉后推：拉时按 LWW 解冲突（本地改动更新的留本地，等推覆盖）；
    /// 推时把本地脏数据与待删集合上传。失败只写 lastMessage。
    func syncNow() async {
        guard isEnabled else { return }
        await pullNow()
        await pushNow()
    }

    // MARK: - 拉（全量比对，LWW）

    /// 拉一次全量并按规则合入本地（见文件头“冲突”一段）。
    /// 远端删除靠集合比对发现；本地脏数据（dirtyAt 更新）不覆盖，等推。
    func pullNow() async {
        guard isEnabled, !isSyncing else { return }
        guard let store else {
            lastMessage = "同步未接线（ServerStore 未 attach），请联系协调人。"
            return
        }
        isSyncing = true
        defer {
            isSyncing = false
            // (第 15 轮 N02) 防抖推在拉取进行中被 isSyncing 守卫静默丢掉：
            // 拉完若还有脏数据，补一次防抖推（1.5 秒后），否则要等下一次本地
            // 改动或手动同步才上云。syncNow 里也会走这一行，随后它自己的
            // pushNow 会把脏数据推上云，补推到时无事可推、直接早退，只多一次
            // accountStatus 轻调用。
            if !dirtyAt.isEmpty { schedulePush() }
        }
        do {
            await refreshAvailability()
            guard availability == .available else {
                lastMessage = "iCloud 不可用，仅本地使用。"
                return
            }
            // 网络 + 解密准备放后台线程做，不占主线程。
            let snapshot = try await Task.detached(priority: .background) {
                try await Self.fetchAllRemote()
            }.value
            let (syncKey, shared) = try Self.loadOrCreateSyncKey()
            isSyncKeyShared = shared
            let summary = applyRemote(snapshot, syncKey: syncKey, store: store)
            lastSyncAt = Date()
            lastMessage = summary
        } catch {
            lastMessage = Self.friendlyMessage(for: error)
        }
    }

    /// 把远端快照合入本地（主线程：只碰 SwiftData 与 Keychain，不发网络）。
    /// 返回给用户的中文小结。调用前 store.isApplyingRemoteSync 必须置 true，
    /// 否则 ServerStore 的钩子会把拉下来的改动又当成本地改动推回去。
    private func applyRemote(
        _ snapshot: RemoteSnapshot,
        syncKey: SymmetricKey,
        store: ServerStore
    ) -> String {
        store.isApplyingRemoteSync = true
        defer { store.isApplyingRemoteSync = false }

        var applied = 0
        var keptLocal = 0
        var removed = 0
        var added = 0
        var undecryptableSecrets = 0

        let localByID = Dictionary(uniqueKeysWithValues: store.servers.map { ($0.id, $0) })

        // (第 15 轮 M01) 集合自愈重测：R14 的清除路径只有“远端记录更新时
        // note(true)”与“推密文成功”，本地改密码后两条都走不到（脏分支
        // continue、推成功后 lastSynced 已更新），标记一旦进集合就永久残留，
        // 本地新密码永远不同步到其他设备。每次拉取在这里对集合里的 id 逐条
        // 用当前密钥试解云端密文——只试解、不写 Keychain（写回本地会破 LWW
        // 的“本地脏留本地”口径），解得开就摘标记；解不开的留在集合里，行为
        // 与今天一致。失败不写 lastMessage、不计 undecryptableSecrets。
        // 遍历用快照数组（note 会改集合，边遍历边改会 trap）。
        for key in Array(undecryptableSecretIDs) {
            guard let uuid = UUID(uuidString: key) else { continue }
            guard let secretRecord = snapshot.secrets[uuid] else {
                // 云端已无该服务器的密文：没东西可覆盖，摘掉旧标记。
                noteSecretDecryptable(true, serverID: uuid)
                continue
            }
            var ok = true
            if let encrypted = secretRecord["encryptedPassword"] as? Data,
               (try? Self.decryptSecret(encrypted, using: syncKey)) == nil {
                ok = false
            }
            if ok, let encrypted = secretRecord["encryptedPrivateKey"] as? Data,
               (try? Self.decryptSecret(encrypted, using: syncKey)) == nil {
                ok = false
            }
            if ok {
                noteSecretDecryptable(true, serverID: uuid)
            }
        }

        // 1）本地已有的：远端有 → 比新旧；远端没了 → 可能是别处删的。
        for server in store.servers {
            let key = server.id.uuidString
            guard let remoteRecord = snapshot.servers[server.id] else {
                // 远端没了：同步过（在 lastSynced 里）且本地没改过 = 别处删的。
                // 没同步过（新机本地数据）或本地改过 = 等推，不删。
                if lastSynced[key] != nil && dirtyAt[key] == nil {
                    store.delete(server)
                    lastSynced.removeValue(forKey: key)
                    // (第 15 轮 N04) 远端删了服务器，集合里关于它的标记也摘掉
                    //（同 noteLocalDelete 的道理，服务器已不在，标记再也清不掉）。
                    noteSecretDecryptable(true, serverID: server.id)
                    removed += 1
                }
                continue
            }
            let remoteMod = remoteRecord.modificationDate ?? .distantPast
            if let dirty = dirtyAt[key], dirty > remoteMod {
                // 本地改动更新：留本地，等推覆盖云端。
                keptLocal += 1
                continue
            }
            if remoteMod > (lastSynced[key] ?? .distantPast) {
                // 远端更新：整条覆盖（含 lastConnectedAt 等全部字段）。
                updateServer(server, from: remoteRecord)
                store.update(server: server)
                if let secretRecord = snapshot.secrets[server.id] {
                    let ok = applySecret(secretRecord, to: server, syncKey: syncKey)
                    noteSecretDecryptable(ok, serverID: server.id)
                    if !ok {
                        undecryptableSecrets += 1
                    }
                } else {
                    // 云端没有该服务器的密文：没东西可覆盖，摘掉旧标记。
                    noteSecretDecryptable(true, serverID: server.id)
                }
                lastSynced[key] = remoteMod
                applied += 1
            }
        }

        // 2）远端有、本地没有：新建（本地已删但还没推上云的跳过，不复活）。
        for (id, record) in snapshot.servers where localByID[id] == nil {
            let key = id.uuidString
            guard !pendingDeletes.contains(key) else { continue }
            let server = serverFromRecord(record)
            store.add(server)
            if let secretRecord = snapshot.secrets[id] {
                let ok = applySecret(secretRecord, to: server, syncKey: syncKey)
                noteSecretDecryptable(ok, serverID: id)
                if !ok {
                    undecryptableSecrets += 1
                }
            } else {
                // 云端没有该服务器的密文：没东西可覆盖，摘掉旧标记。
                noteSecretDecryptable(true, serverID: id)
            }
            lastSynced[key] = record.modificationDate ?? Date()
            added += 1
        }

        persistDateMap(lastSynced, key: Self.lastSyncedKey)

        var parts: [String] = []
        if added > 0 { parts.append("新增 \(added) 台") }
        if applied > 0 { parts.append("更新 \(applied) 台") }
        if removed > 0 { parts.append("删除 \(removed) 台") }
        if keptLocal > 0 { parts.append("\(keptLocal) 台以本地为准") }
        var summary = parts.isEmpty ? "已同步，无变化。" : "已同步，" + parts.joined(separator: "、") + "。"
        if undecryptableSecrets > 0 {
            summary += "\(undecryptableSecrets) 台的密码解不开（同步密钥未同步到本设备），请重新输入密码。"
        }
        return summary
    }

    /// 远端密文 → 本地 Keychain（只在解密成功时写；解不开不碰本地已有密码）。
    /// 返回是否成功写入（无密文记录时也返回 true：本来就没密码要同步）。
    /// (第 14 轮 M02) 记下本次拉取的解密结果，供 pushNow 查：解不开就进集合，
    /// 解开了或云端已无密文就摘掉。注意 applySecret 在 Keychain 写失败时也
    /// 返回 false（与解密失败分不开）：那次 push 会多跳过一次密文上传，下次
    /// 拉取成功时集合自愈——跳过只保云端密文不被覆盖，不丢本地密码。
    private func noteSecretDecryptable(_ ok: Bool, serverID: UUID) {
        let key = serverID.uuidString
        if ok {
            undecryptableSecretIDs.remove(key)
        } else {
            undecryptableSecretIDs.insert(key)
        }
        UserDefaults.standard.set(Array(undecryptableSecretIDs), forKey: Self.undecryptableSecretsKey)
    }

    private func applySecret(_ record: CKRecord, to server: Server, syncKey: SymmetricKey) -> Bool {
        var wrote = true
        if let encrypted = record["encryptedPassword"] as? Data {
            do {
                let password = try Self.decryptSecret(encrypted, using: syncKey)
                try KeychainStore.shared.savePassword(password, for: server.id)
            } catch {
                wrote = false
            }
        }
        if let encrypted = record["encryptedPrivateKey"] as? Data {
            do {
                let pem = try Self.decryptSecret(encrypted, using: syncKey)
                try KeychainStore.shared.savePrivateKeyPEM(pem, for: server.id)
            } catch {
                wrote = false
            }
        }
        return wrote
    }

    // MARK: - 推（脏数据 + 待删集合）

    /// 推一次：上传脏服务器（含从未同步过的本地服务器）+ 删云端待删记录。
    /// 成功后清 dirty / pendingDeletes、更新 lastSynced；失败只写提示。
    func pushNow() async {
        guard isEnabled, !isSyncing else { return }
        guard let store else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            await refreshAvailability()
            guard availability == .available else {
                lastMessage = "iCloud 不可用，仅本地使用。"
                return
            }
            // 待推集合：脏的 + 从未同步过的（首开同步时全量上云就靠这一项）。
            let servers = store.servers
            let toUpload = servers.filter { server in
                let key = server.id.uuidString
                return dirtyAt[key] != nil || lastSynced[key] == nil
            }
            guard !toUpload.isEmpty || !pendingDeletes.isEmpty else { return }

            let (syncKey, shared) = try Self.loadOrCreateSyncKey()
            isSyncKeyShared = shared

            // 主线程读本地（SwiftData + Keychain）拼记录；上传放后台。
            var recordsToSave: [CKRecord] = []
            var recordIDsToDelete: [CKRecord.ID] = []
            // (第 14 轮 M02) 本次跳过的密文条数，成功后写进 lastMessage。
            var skippedSecrets = 0
            for server in toUpload {
                recordsToSave.append(record(for: server))
                let key = server.id.uuidString
                if undecryptableSecretIDs.contains(key) {
                    // 云端已有另一把密钥加密的密文，本地密钥解不开：不上传、
                    // 也不删云端那份（本地没密码时 else 分支本来会删云端密文，
                    // 那会毁掉另一台设备的密码——同款缺口，一并挡住），只推
                    // 服务器记录。本地 Keychain 里的密码不丢；等同步密钥同步
                    // 到本设备、下次拉取解开后，集合自愈，再推就正常了。
                    skippedSecrets += 1
                    continue
                }
                if let secretRecord = try Self.secretRecord(for: server, syncKey: syncKey) {
                    recordsToSave.append(secretRecord)
                } else {
                    // 本地没密码/私钥了：把云端可能残留的密文记录也删掉。
                    recordIDsToDelete.append(Self.secretRecordID(for: server.id))
                }
            }
            for idString in pendingDeletes {
                // 删服务器记录的同时把同服务器的密文记录也删掉。
                recordIDsToDelete.append(CKRecord.ID(recordName: idString))
                if let uuid = UUID(uuidString: idString) {
                    recordIDsToDelete.append(Self.secretRecordID(for: uuid))
                }
            }

            let savedRecords = try await Task.detached(priority: .background) {
                try await Self.uploadChanges(saving: recordsToSave, deleting: recordIDsToDelete)
            }.value

            // 成功：用云端返回的 modificationDate 更新 lastSynced，清 dirty。
            for record in savedRecords where record.recordType == Self.serverRecordType {
                let key = record.recordID.recordName
                lastSynced[key] = record.modificationDate ?? Date()
                dirtyAt.removeValue(forKey: key)
            }
            // (第 14 轮 M02) 本次成功上传的密文：云端已是本地密钥加密的了，
            // 摘掉旧标记（只在上传成功后清，上传失败时集合保留，下次还跳过）。
            for record in savedRecords where record.recordType == Self.secretRecordType {
                let name = record.recordID.recordName
                if name.hasPrefix("secret-") {
                    undecryptableSecretIDs.remove(String(name.dropFirst("secret-".count)))
                }
            }
            UserDefaults.standard.set(Array(undecryptableSecretIDs), forKey: Self.undecryptableSecretsKey)
            for idString in pendingDeletes {
                dirtyAt.removeValue(forKey: idString)
            }
            pendingDeletes.removeAll()
            persistDateMap(dirtyAt, key: Self.dirtyAtKey)
            persistDateMap(lastSynced, key: Self.lastSyncedKey)
            UserDefaults.standard.set(Array(pendingDeletes), forKey: Self.pendingDeletesKey)
            lastSyncAt = Date()
            lastMessage = "已同步到 iCloud。"
            // (第 14 轮 M02) 跳过的密文要告诉用户：不是没推，是刻意没覆盖。
            if skippedSecrets > 0 {
                lastMessage = "已同步到 iCloud。\(skippedSecrets) 台的密码因云端已有另一把密钥加密，未覆盖（等同步密钥同步到本设备后再推）。"
            }
        } catch {
            lastMessage = Self.friendlyMessage(for: error)
        }
    }

    // MARK: - CloudKit 静态调用点（v3 CI 核对签名只改这里）

    /// 密文记录的 recordName：必须与服务器记录不同。
    /// CloudKit 里 recordID 在同一 zone 内唯一、不分类型——服务器记录与
    /// 密文记录若共用 server.id.uuidString 会撞 ID、互相覆盖，所以密文
    /// 记录名前加 "secret-" 前缀，解码时再剥掉。
    private nonisolated static func secretRecordID(for serverID: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: "secret-\(serverID.uuidString)")
    }
    /// 列表是个人量级（几十条），一页够用；queryCursor 非空说明超页，
    /// v3 CI 若见 cursor 再补翻页（records(matching: cursor)）。
    struct RemoteSnapshot {
        var servers: [UUID: CKRecord]
        var secrets: [UUID: CKRecord]
    }

    private nonisolated static func privateDatabase() -> CKDatabase {
        CKContainer.default().privateCloudDatabase
    }

    private nonisolated static func fetchAllRemote() async throws -> RemoteSnapshot {
        // v3 CI 核对：records(matching:) async 版的返回元组
        // （matchResults / queryCursor）与 CKQuery 构造。
        // 第 3 轮审计 N-02：records(matching:) 只返回一页，cursor 不为空
        // 要继续拉，否则记录一多就拉不全（远端删了的服务器本地删不掉，
        // 新设备也拉不全）。翻页直到 cursor 为空。
        let database = privateDatabase()
        let serverResults = try await fetchAllPages(database: database, recordType: serverRecordType)
        let secretResults = try await fetchAllPages(database: database, recordType: secretRecordType)
        var servers: [UUID: CKRecord] = [:]
        for (id, result) in serverResults {
            if let record = try? result.get(), let uuid = UUID(uuidString: id.recordName) {
                servers[uuid] = record
            }
        }
        var secrets: [UUID: CKRecord] = [:]
        for (id, result) in secretResults {
            // 密文记录名是 "secret-<uuid>"，剥前缀后才是服务器 id。
            let name = id.recordName
            guard name.hasPrefix("secret-"),
                  let uuid = UUID(uuidString: String(name.dropFirst("secret-".count))),
                  let record = try? result.get()
            else { continue }
            secrets[uuid] = record
        }
        return RemoteSnapshot(servers: servers, secrets: secrets)
    }

    /// 拉一个 recordType 的全部记录（翻页到 cursor 为空）。
    /// 需 CI 编译验证：records(continuingMatchFrom:) async 版的签名
    ///（与 records(matching:) 同款返回元组）。
    private nonisolated static func fetchAllPages(
        database: CKDatabase,
        recordType: String
    ) async throws -> [(CKRecord.ID, Result<CKRecord, Error>)] {
        var all: [(CKRecord.ID, Result<CKRecord, Error>)] = []
        var cursor: CKQueryOperation.Cursor? = nil
        repeat {
            let page: ([(CKRecord.ID, Result<CKRecord, Error>)], CKQueryOperation.Cursor?)
            if let cursor {
                page = try await database.records(continuingMatchFrom: cursor)
            } else {
                page = try await database.records(
                    matching: CKQuery(recordType: recordType, predicate: NSPredicate(value: true))
                )
            }
            all.append(contentsOf: page.0)
            cursor = page.1
        } while cursor != nil
        return all
    }

    /// 上传 / 删除一批记录。savePolicy 用 .allKeys：推之前已按 LWW 判定
    /// 本地赢，直接全字段覆盖云端。
    private nonisolated static func uploadChanges(
        saving recordsToSave: [CKRecord],
        deleting recordIDsToDelete: [CKRecord.ID]
    ) async throws -> [CKRecord] {
        // modifyRecords(saving:deleting:savePolicy:) async 版返回两个字典
        // 组成的元组（v3 CI 已核实）：saveResults 是 [CKRecord.ID:
        // Result<CKRecord, Error>]，deleteResults 是 [CKRecord.ID:
        // Result<Void, Error>]；只取成功保存的记录。
        let results = try await privateDatabase().modifyRecords(
            saving: recordsToSave,
            deleting: recordIDsToDelete,
            savePolicy: .allKeys
        )
        return results.saveResults.values.compactMap { try? $0.get() }
    }

    // MARK: - Record 编解码（Server 全部字段，不含密码/私钥明文）

    private func record(for server: Server) -> CKRecord {
        let id = CKRecord.ID(recordName: server.id.uuidString)
        let record = CKRecord(recordType: Self.serverRecordType, recordID: id)
        record["name"] = server.name as CKRecordValue
        record["host"] = server.host as CKRecordValue
        record["port"] = Int64(server.port) as CKRecordValue
        record["username"] = server.username as CKRecordValue
        record["group"] = server.group as CKRecordValue
        record["authMethod"] = server.authMethod.rawValue as CKRecordValue
        record["isFavorite"] = Int64(server.isFavorite ? 1 : 0) as CKRecordValue
        record["colorTag"] = server.colorTag as CKRecordValue
        record["lastKnownReachable"] = Int64(server.lastKnownReachable ? 1 : 0) as CKRecordValue
        if let at = server.lastConnectedAt { record["lastConnectedAt"] = at as CKRecordValue }
        if let location = server.location { record["location"] = location as CKRecordValue }
        if let at = server.locationUpdatedAt { record["locationUpdatedAt"] = at as CKRecordValue }
        if let code = server.countryCode { record["countryCode"] = code as CKRecordValue }
        if let json = server.environmentSnapshotJSON { record["environmentSnapshotJSON"] = json as CKRecordValue }
        if let at = server.environmentUpdatedAt { record["environmentUpdatedAt"] = at as CKRecordValue }
        return record
    }

    /// 远端记录 → 新 Server（本地没有时新建；id 直接用远端 recordName）。
    private func serverFromRecord(_ record: CKRecord) -> Server {
        let id = UUID(uuidString: record.recordID.recordName) ?? UUID()
        let server = Server(
            id: id,
            name: record["name"] as? String ?? "",
            host: record["host"] as? String ?? "",
            port: Int(record["port"] as? Int64 ?? 22),
            username: record["username"] as? String ?? "",
            group: record["group"] as? String ?? "",
            authMethod: AuthMethod(rawValue: record["authMethod"] as? String ?? "") ?? .password,
            lastConnectedAt: record["lastConnectedAt"] as? Date,
            lastKnownReachable: (record["lastKnownReachable"] as? Int64 ?? 0) != 0,
            isFavorite: (record["isFavorite"] as? Int64 ?? 0) != 0,
            colorTag: record["colorTag"] as? String ?? ServerColorTag.none.rawValue,
            location: record["location"] as? String,
            locationUpdatedAt: record["locationUpdatedAt"] as? Date,
            countryCode: record["countryCode"] as? String,
            environmentSnapshotJSON: record["environmentSnapshotJSON"] as? String,
            environmentUpdatedAt: record["environmentUpdatedAt"] as? Date
        )
        return server
    }

    /// 远端记录 → 覆盖本地 Server 的全部字段（LWW 判定远端赢时调）。
    /// 不改 id；不碰 Keychain（密码/私钥由 applySecret 另行处理）。
    private func updateServer(_ server: Server, from record: CKRecord) {
        server.name = record["name"] as? String ?? server.name
        server.host = record["host"] as? String ?? server.host
        server.port = Int(record["port"] as? Int64 ?? Int64(server.port))
        server.username = record["username"] as? String ?? server.username
        server.group = record["group"] as? String ?? server.group
        server.authMethod = AuthMethod(rawValue: record["authMethod"] as? String ?? "") ?? server.authMethod
        server.lastConnectedAt = record["lastConnectedAt"] as? Date
        server.lastKnownReachable = (record["lastKnownReachable"] as? Int64 ?? 0) != 0
        server.isFavorite = (record["isFavorite"] as? Int64 ?? 0) != 0
        server.colorTag = record["colorTag"] as? String ?? server.colorTag
        server.location = record["location"] as? String
        server.locationUpdatedAt = record["locationUpdatedAt"] as? Date
        server.countryCode = record["countryCode"] as? String
        server.environmentSnapshotJSON = record["environmentSnapshotJSON"] as? String
        server.environmentUpdatedAt = record["environmentUpdatedAt"] as? Date
    }

    /// 本地密码/私钥 → 加密后的密文记录（各取其一，有哪个写哪个）；
    /// 两个都没有返回 nil（调用方把云端旧密文记录删掉）。
    private nonisolated static func secretRecord(for server: Server, syncKey: SymmetricKey) throws -> CKRecord? {
        let password = KeychainStore.shared.password(for: server.id)
        let pem = KeychainStore.shared.privateKeyPEM(for: server.id)
        guard password != nil || pem != nil else { return nil }
        let record = CKRecord(recordType: secretRecordType, recordID: secretRecordID(for: server.id))
        if let password {
            record["encryptedPassword"] = try encryptSecret(password, using: syncKey) as CKRecordValue
        }
        if let pem {
            record["encryptedPrivateKey"] = try encryptSecret(pem, using: syncKey) as CKRecordValue
        }
        return record
    }

    // MARK: - 同步密钥与加解密

    /// 取同步密钥（32 字节随机）：有则读，没有则生成并存 Keychain。
    /// 优先可同步存储（kSecAttrSynchronizable = true，进 iCloud 钥匙串，
    /// 其他设备才能解密云端密码）；写同步项失败时退到本机 Keychain，
    /// 返回 shared = false（服务器列表照常同步，密码跨设备解不开）。
    /// 返回（密钥，是否已进 iCloud 钥匙串）。
    /// v3 CI 核对：同步项的查询须带 kSecAttrSynchronizableAny，
    /// 否则可能读不到已同步下来的密钥。
    /// 这把同步密钥是不是真在 iCloud 钥匙串里（可同步项）。
    /// 读查询用 SynchronizableAny 会同时命中可同步项与本机项，
    /// 不能只凭“读到数据”就报 shared（第 3 轮审计 S-11：本机项
    /// 也会读到，若报 shared 用户会误以为新设备能解密云端密码）。
    /// 用 synchronizable=true 再查一次，查到才是真共享。
    /// 需真机验证（iCloud 钥匙串开/关两种状态下的实际行为）。
    private nonisolated static func isSyncKeySynchronizable() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: syncKeyService,
            kSecAttrAccount as String: syncKeyAccount,
            kSecAttrSynchronizable as String: true,
        ]
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    private nonisolated static func loadOrCreateSyncKey() throws -> (key: SymmetricKey, shared: Bool) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: syncKeyService,
            kSecAttrAccount as String: syncKeyAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess,
           let data = item as? Data, data.count == 32 {
            return (SymmetricKey(data: data), isSyncKeySynchronizable())
        }
        // 没有：生成一把新的。先尝试可同步存储，失败退本机存储。
        let key = SymmetricKey(size: .bits256)
        let raw = key.withUnsafeBytes { Data($0) }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: syncKeyService,
            kSecAttrAccount as String: syncKeyAccount,
            kSecValueData as String: raw,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var syncQuery = base
        syncQuery[kSecAttrSynchronizable as String] = true
        if SecItemAdd(syncQuery as CFDictionary, nil) == errSecSuccess {
            return (key, true)
        }
        // 同步项写失败（常见：iCloud 钥匙串未开）：退本机 Keychain。
        // 注意：errSecDuplicateItem 时说明另一路已写好，重读一次。
        if SecItemAdd(base as CFDictionary, nil) == errSecSuccess {
            return (key, false)
        }
        var retry: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &retry) == errSecSuccess,
           let data = retry as? Data, data.count == 32 {
            // 另一路已写好（errSecDuplicateItem 后的重读）：同样要验
            // 是不是真可同步，不能默认 false（第 3 轮审计 S-11）。
            return (SymmetricKey(data: data), isSyncKeySynchronizable())
        }
        throw CloudSyncError.syncKeyUnavailable("写 Keychain 失败。")
    }

    /// 明文 → AES-GCM 密文（SealedBox.combined，含 nonce + tag，直接存 Data）。
    private nonisolated static func encryptSecret(_ plaintext: String, using key: SymmetricKey) throws -> Data {
        guard let data = plaintext.data(using: .utf8) else {
            throw CloudSyncError.syncKeyUnavailable("密码不是有效 UTF-8。")
        }
        let sealed = try AES.GCM.seal(data, using: key)
        guard let combined = sealed.combined else {
            throw CloudSyncError.syncKeyUnavailable("加密结果异常。")
        }
        return combined
    }

    /// AES-GCM 密文 → 明文（认证失败抛错，调用方按“解不开”处理，不覆盖本地密码）。
    private nonisolated static func decryptSecret(_ combined: Data, using key: SymmetricKey) throws -> String {
        let sealedBox = try AES.GCM.SealedBox(combined: combined)
        let plaintext = try AES.GCM.open(sealedBox, using: key)
        guard let string = String(data: plaintext, encoding: .utf8) else {
            throw CloudSyncError.secretDecryptFailed
        }
        return string
    }

    // MARK: - 错误文案与本地持久化

    /// CKError / 网络错误 → 中文一句话。容器未开通（免费侧载最可能遇到的情况）
    /// 明确写出来，不让用户对着英文 code 猜。
    nonisolated static func friendlyMessage(for error: Error) -> String {
        if let ckError = error as? CKError {
            switch ckError.code {
            case .notAuthenticated:
                return "未登录 iCloud，请在系统设置里登录 Apple ID。"
            case .networkUnavailable, .networkFailure:
                return "网络不可用，同步稍后再试；本地数据不受影响。"
            case .quotaExceeded:
                return "iCloud 存储空间不足，同步失败；本地数据不受影响。"
            case .permissionFailure:
                return "没有 iCloud 容器权限（当前签名可能没有 CloudKit 容器），仅本地使用。"
            case .serviceUnavailable:
                return "iCloud 容器未开通或服务不可用，仅本地使用。"
            case .unknownItem:
                return "云端记录找不到了，稍后会重新同步。"
            case .requestRateLimited:
                return "同步请求太频繁，稍后再试；本地数据不受影响。"
            case .changeTokenExpired:
                return "同步状态过期，下次同步会重新拉取。"
            default:
                break
            }
            return "同步失败：\(ckError.localizedDescription)"
        }
        return "同步失败：\(error.localizedDescription)"
    }

    private static func loadDateMap(key: String) -> [String: Date] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let map = try? JSONDecoder().decode([String: Date].self, from: data)
        else { return [:] }
        return map
    }

    private func persistDateMap(_ map: [String: Date], key: String) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// iCloud 可用性（设置页显示用）。
enum CloudSyncAvailability: Equatable {
    /// 还没查过。
    case unknown
    /// 可用。
    case available
    /// 不可用，带中文原因。
    case unavailable(String)
}

// MARK: - 协调人待办（不要在本文件里做，由协调人统一处理 pbxproj / entitlements）
//
// 1. Xcode capability：Target → Signing & Capabilities → + Capability →
//    iCloud → 勾选 CloudKit（不要勾 CloudKit Console 之外的 Key-value storage；
//    同步密钥走 iCloud 钥匙串，不走 NSUbiquitousKeyValueStore）。
// 2. entitlements 文件（新建 zzuu-ssh.entitlements，由协调人建并挂进 pbxproj，
//    本工人不建文件、不改 pbxproj）：
//      com.apple.developer.icloud-container-identifiers = ["iCloud.me.zzuu.zzuu-ssh"]
//      com.apple.developer.icloud-services = ["CloudKit"]
//      com.apple.developer.ubiquity-container-identifiers = ["iCloud.me.zzuu.zzuu-ssh"]
//    （最后一项是 iCloud Documents 的键；只用 CloudKit 时可不加，
//    v3 CI 按 Xcode 报错决定留还是删。）
// 3. 容器开通：首次构建后去 CloudKit Console（CloudKit 控制台）确认容器
//    iCloud.me.zzuu.zzuu-ssh 已创建；开发环境下首次保存会自动建
//    ZZUU_Server / ZZUU_ServerSecret 两个 recordType（开发 schema）。
//    免费 Apple ID（个人免费配置）下容器可能建不出来或报权限错——
//    这是已知前提：代码已按“iCloud 不可用，仅本地使用”优雅降级，
//    若容器长期开不通，同步功能等于只留本地，不影响 App 其他功能。
//    付费开发者账号（$99/年）才能确定开通生产容器并部署 schema 到生产环境；
//    侧载自用 + 同一免费账号签出的多设备共用开发数据库，生产部署暂不做。
// 4. Info.plist：无需新增键（CloudKit 不用 Info.plist 声明）。
// 5. pbxproj：新建的 Services/CloudSyncService.swift 须加进编译源文件
//    （PBXBuildFile + PBXFileReference + PBXSourcesBuildPhase 三处，
//    与 v2 新增 Swift 文件的接线方式一致）。
// 6. App 启动拉取已由 ServerStore.init → attach 实现，不用再改
//    zzuu-sshApp.swift / ContentView；但若协调人另有启动时序要求，
//    可在 ContentView 解锁后补调一次 CloudSyncService.shared.syncNow()。
