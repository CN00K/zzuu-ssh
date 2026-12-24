//  zzuu-ssh — Keychain 封装：服务器密码与私钥的存取（Security 框架）
import Foundation
import Security

enum KeychainError: Error, LocalizedError {
    case operationFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .operationFailed(let status):
            return "Keychain 操作失败（\(status)）"
        }
    }
}

/// 单例。service 固定为 "me.zzuu.zzuu-ssh"。
/// 读不到返回 nil、写失败抛错，任何情况都不崩。
/// 注意：密码只在用户点“连接”时才读，列表加载时不逐行读 Keychain。
final class KeychainStore {
    static let shared = KeychainStore()

    private let service = "me.zzuu.zzuu-ssh"

    private init() {}

    func password(for serverID: UUID) -> String? {
        read(account: "password:\(serverID.uuidString)")
    }

    func savePassword(_ password: String, for serverID: UUID) throws {
        try write(password, account: "password:\(serverID.uuidString)")
    }

    func privateKeyPEM(for serverID: UUID) -> String? {
        read(account: "privatekey:\(serverID.uuidString)")
    }

    func savePrivateKeyPEM(_ pem: String, for serverID: UUID) throws {
        try write(pem, account: "privatekey:\(serverID.uuidString)")
    }

    /// 删掉该服务器的密码与私钥（删服务器时由 ServerStore 调用）。
    /// （第 6 轮 M3）返回是否删净：本来就不存在（errSecItemNotFound）
    /// 算成功；任一真失败（锁着、权限等）返回 false，调用方据此保留
    /// 孤儿标记、下次再清，不要清标记后把凭据永久留在 Keychain。
    @discardableResult
    func deleteSecrets(for serverID: UUID) -> Bool {
        let passwordDeleted = delete(account: "password:\(serverID.uuidString)")
        let privateKeyDeleted = delete(account: "privatekey:\(serverID.uuidString)")
        return passwordDeleted && privateKeyDeleted
    }

    // MARK: - v2 F1：App 内生成的密钥（按密钥 id 存，与按服务器 id 存的登录私钥分开）

    /// 读一把 App 内生成的密钥的私钥 PEM（Keychain 里没有返回 nil）。
    func generatedPrivateKeyPEM(for keyID: UUID) -> String? {
        read(account: "generatedkey:\(keyID.uuidString)")
    }

    /// 存一把 App 内生成的密钥的私钥 PEM（按密钥 id 存）。
    func saveGeneratedPrivateKeyPEM(_ pem: String, for keyID: UUID) throws {
        try write(pem, account: "generatedkey:\(keyID.uuidString)")
    }

    /// 删一把 App 内生成的密钥的私钥（删密钥时由 GeneratedKeyStore 调用）。
    /// （第 6 轮 M3）返回是否删净，notFound 算成功；失败时调用方应保留
    /// 元数据，否则私钥成无主孤儿、再也找不到删。
    @discardableResult
    func deleteGeneratedPrivateKey(for keyID: UUID) -> Bool {
        delete(account: "generatedkey:\(keyID.uuidString)")
    }

    /// 设备重启后首次解锁前 Keychain 是否拒绝读取（第 8 轮 L-01）：
    /// kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly 下，read 失败分不清“没存过”
    /// 还是“锁着”，凭据明明存在却读不到。密码与私钥两个 account 都探：
    /// 任一报 errSecInteractionNotAllowed 即锁着（只用密码登录的服务器
    /// 没有私钥条目，单探密码会漏私钥登录的；反之亦然）。
    func isLocked(for serverID: UUID) -> Bool {
        for account in ["password:\(serverID.uuidString)", "privatekey:\(serverID.uuidString)"] {
            var query = baseQuery(account: account)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &item) == errSecInteractionNotAllowed {
                return true
            }
        }
        return false
    }

    // MARK: - 私有实现

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private func read(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8)
        else { return nil }
        return value
    }

    private func write(_ value: String, account: String) throws {
        // 编码失败不能静默当成功（调用方会以为凭据已存）。
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.operationFailed(errSecParam)
        }
        // 第 3 轮审计 N-01：SecItemUpdate 改不了 accessibility（文档限制，
        // 各版本行为不一），只把 kSecAttrAccessible 放进 Add 路径；
        // Update 只改值。
        // （M1）新写入改 AfterFirstUnlockThisDeviceOnly：解锁时机与原档
        // 相同（首次解锁后可读，后台/小组件不受影响），差别只是不随
        // 加密备份迁移到新设备。存量条目仍是旧档、Update 改值照常生效
        //（只是档位不升级），未做 delete+re-add 存量迁移——那中间有
        // 删了加不回、丢凭据的窗口，待拍板后再做。
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
        ]
        // 已存在就更新，不存在就新增
        var status = SecItemUpdate(baseQuery(account: account) as CFDictionary, updateAttributes as CFDictionary)
        if status == errSecItemNotFound {
            var query = baseQuery(account: account)
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(query as CFDictionary, nil)
        }
        // 第 4 轮审计 C-15：Update→Add 不是原子的。两路并发写同一
        // account 时两路的 Update 都报 NotFound、都去 Add，第二路拿
        // errSecDuplicateItem——值其实已写进去（第一路写成功），但第二路
        // 仍按失败处理。Duplicate 说明值已在，重试一次 Update 即成功。
        if status == errSecDuplicateItem {
            status = SecItemUpdate(baseQuery(account: account) as CFDictionary, updateAttributes as CFDictionary)
        }
        guard status == errSecSuccess else {
            throw KeychainError.operationFailed(status)
        }
    }

    /// （第 6 轮 M3）删净返回 true：成功或本来就不存在都算删净。
    private func delete(account: String) -> Bool {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
