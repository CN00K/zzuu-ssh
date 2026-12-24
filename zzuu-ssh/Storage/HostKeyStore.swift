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

/// （第 1 轮 #7）读结果：区分“没存过”和“读失败”。
/// 旧 knownKey 把两者都压成 nil，调用方分不清首次连接与 Keychain
/// 锁着/出错——后者若当首次连接重新确认并覆盖，等于绕过变更警告。
/// 新调用方应改用 knownKeyResult：.failed 时不要当首次连接放行，
/// 应报错/稍后重试；.notFound 才走首次信任流程。
enum HostKeyReadResult: Equatable {
    case found(String)
    case notFound
    case failed(OSStatus)
}

/// 单例。key 是 "host:port"，value 是 "算法 base64" 原文。
final class HostKeyStore {
    static let shared = HostKeyStore()

    private let service = "me.zzuu.zzuu-ssh"
    private let accountPrefix = "hostkey:"

    private init() {}

    /// 旧 API，语义不变（没存过与读失败都返回 nil），供未迁移的调用方用。
    func knownKey(forHost host: String, port: Int) -> String? {
        if case .found(let key) = knownKeyResult(forHost: host, port: port) {
            return key
        }
        return nil
    }

    /// （第 1 轮 #7）新 API：区分 notFound 与其他读错误，见 HostKeyReadResult。
    func knownKeyResult(forHost host: String, port: Int) -> HostKeyReadResult {
        readResult(account: account(forHost: host, port: port))
    }

    /// 供 F18 警告弹窗比对：存过的 key 的 SHA256 指纹（与 ssh-keygen -l 一致）。
    /// 没存过返回 nil。
    func knownFingerprint(forHost host: String, port: Int) -> String? {
        guard let key = knownKey(forHost: host, port: port) else { return nil }
        return SSHHostKeyFingerprint.fingerprint(ofOpenSSHKeyLine: key)
    }

    /// （第 1 轮 #7）返回是否存住；旧调用方不接返回值照常编译
    ///（@discardableResult），新调用方失败时应提示用户“信任未保存、
    /// 下次还会再确认”，不要假装已信任。
    @discardableResult
    func save(key: String, forHost host: String, port: Int) -> Bool {
        write(key, account: account(forHost: host, port: port))
    }

    /// 返回是否删净（本来就不存在算成功），同 KeychainStore M3 口径。
    @discardableResult
    func remove(forHost host: String, port: Int) -> Bool {
        let status = SecItemDelete(baseQuery(account: account(forHost: host, port: port)) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: - 私有实现（SecItem 写法与 KeychainStore 同款）

    private func account(forHost host: String, port: Int) -> String {
        // 第 3 轮审计 N-03：host 先归一化再拼 account，否则
        // EXAMPLE.com / example.com / example.com. / [::1] / ::1 各算一条
        // 信任记录。方向是 fail-safe（多弹一次信任框，绝不会少弹）；
        // 旧版按原样存的记录查不到会多弹一次，属一次性迁移成本。
        "\(accountPrefix)\(Self.normalizedHost(host)):\(port)"
    }

    /// host 归一化：小写、去尾点、去 IPv6 方括号。
    private static func normalizedHost(_ host: String) -> String {
        var h = host.lowercased()
        if h.hasSuffix(".") { h.removeLast() }
        if h.hasPrefix("[") && h.hasSuffix("]") {
            h = String(h.dropFirst().dropLast())
        }
        return h
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private func readResult(account: String) -> HostKeyReadResult {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return .notFound }
        guard status == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8)
        else {
            // 数据在但解不出 UTF-8 也算失败（errSecDecode），不是没存过。
            return .failed(status == errSecSuccess ? errSecDecode : status)
        }
        return .found(value)
    }

    private func write(_ value: String, account: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        // 第 3 轮审计 N-01：同 KeychainStore，accessibility 只进 Add 路径，
        // Update 只改值（SecItemUpdate 改不了 accessibility）。
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
        ]
        var status = SecItemUpdate(baseQuery(account: account) as CFDictionary, updateAttributes as CFDictionary)
        if status == errSecItemNotFound {
            var query = baseQuery(account: account)
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(query as CFDictionary, nil)
        }
        // 第 4 轮审计 C-15：同 KeychainStore，Add 报 Duplicate 时值已在，
        // 重试一次 Update（见 KeychainStore.write 的注释）。
        if status == errSecDuplicateItem {
            status = SecItemUpdate(baseQuery(account: account) as CFDictionary, updateAttributes as CFDictionary)
        }
        // 写失败不抛（旧行为）：下次连接会重新走指纹确认，不会悄悄信任；
        // 成败由返回值告诉调用方（第 1 轮 #7）。
        return status == errSecSuccess
    }
}
