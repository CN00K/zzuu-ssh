//  zzuu-ssh — Host key 仓库：首次连接的主机密钥存 Keychain（F18）
//
// 存的是主机公钥原文（"算法 base64"，known_hosts 同款），不是秘密——
// 但按 F18 要求不放 UserDefaults，放 Keychain（service 与密码/私钥同一个，
// account 用 "hostkey:<host>:<port>" 区分）。
// 公开接口与原来（UserDefaults 版）完全一致，调用方不用改。
// 读写失败时读不到返回 nil、写失败静默（下次连接会重新走确认流程，
// 宁可多确认一次，也不悄悄接受一把没存住的 key）。
import Foundation
import Security

/// 单例。key 是 "host:port"，value 是 "算法 base64" 原文。
final class HostKeyStore {
    static let shared = HostKeyStore()

    private let service = "me.zzuu.zzuu-ssh"
    private let accountPrefix = "hostkey:"

    private init() {}

    func knownKey(forHost host: String, port: Int) -> String? {
        read(account: account(forHost: host, port: port))
    }

    /// 供 F18 警告弹窗比对：存过的 key 的 SHA256 指纹（与 ssh-keygen -l 一致）。
    /// 没存过返回 nil。
    func knownFingerprint(forHost host: String, port: Int) -> String? {
        guard let key = knownKey(forHost: host, port: port) else { return nil }
        return SSHHostKeyFingerprint.fingerprint(ofOpenSSHKeyLine: key)
    }

    func save(key: String, forHost host: String, port: Int) {
        write(key, account: account(forHost: host, port: port))
    }

    func remove(forHost host: String, port: Int) {
        SecItemDelete(baseQuery(account: account(forHost: host, port: port)) as CFDictionary)
    }

    // MARK: - 私有实现（SecItem 写法与 KeychainStore 同款）

    private func account(forHost host: String, port: Int) -> String {
        "\(accountPrefix)\(host):\(port)"
    }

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

    private func write(_ value: String, account: String) {
        guard let data = value.data(using: .utf8) else { return }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var status = SecItemUpdate(baseQuery(account: account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var query = baseQuery(account: account)
            query.merge(attributes) { _, new in new }
            status = SecItemAdd(query as CFDictionary, nil)
        }
        // 写失败不抛：下次连接会重新走指纹确认，不会悄悄信任。
        _ = status
    }
}
