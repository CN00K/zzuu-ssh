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

    /// 删掉该服务器的密码与私钥（删服务器时由 ServerStore 调用）；
    /// 本来就不存在时不报错
    func deleteSecrets(for serverID: UUID) {
        delete(account: "password:\(serverID.uuidString)")
        delete(account: "privatekey:\(serverID.uuidString)")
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

    /// 删一把 App 内生成的密钥的私钥（删密钥时由 GeneratedKeyStore 调用）；
    /// 本来就不存在时不报错。
    func deleteGeneratedPrivateKey(for keyID: UUID) {
        delete(account: "generatedkey:\(keyID.uuidString)")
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
        guard let data = value.data(using: .utf8) else { return }
        var attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        // 已存在就更新，不存在就新增
        var status = SecItemUpdate(baseQuery(account: account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var query = baseQuery(account: account)
            query.merge(attributes) { _, new in new }
            status = SecItemAdd(query as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw KeychainError.operationFailed(status)
        }
    }

    private func delete(account: String) {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
    }
}
