//  zzuu-ssh — 加密备份导出（v2）：AES-GCM + 口令派生密钥
//
//  文件格式（全部拼成一段二进制）：
//      "ZZU1"（4 字节 magic）+ salt（16 字节随机）+ nonce（12 字节随机）
//      + AES-GCM 密文（含 16 字节认证 tag，SealedBox.combined 形式）
//  密钥：口令经 PBKDF2-HMAC-SHA256 派生（32 字节，210_000 轮，OWASP 对
//  SHA256 的建议轮数），盐随文件存。
//  口令错了：AES-GCM 认证失败，decrypt 抛 wrongPassword，界面显示中文
//  “口令不对，请重新输入”，不崩、不丢原文件。
//
//  注意（v3 CI 必须核对）：CryptoKit 没有 PBKDF2，这里用 CommonCrypto 的
//  CCKeyDerivationPBKDF。CommonCrypto 在 Swift 里 `import CommonCrypto`
//  的模块名、C 指针参数（password / salt / derivedKey 的 UnsafePointer
//  类型）与返回值约定（0 为成功）未经本机编译核对——本机无 Swift 工具链，
//  v3 CI 在 macOS 上编译时按报错逐项核对签名，不要直接当定稿。
//  如果 CommonCrypto 的 Swift 导入有问题，备选方案是自己写
//  PBKDF2-HMAC-SHA256（HMAC 用 CryptoKit 的 HMAC<SHA256>，约 30 行），
//  接口（encrypt / decrypt / 错误）保持不变。

import CryptoKit
import Foundation
import Security
#if canImport(CommonCrypto)
import CommonCrypto
#endif

enum EncryptedBackupError: Error, LocalizedError {
    /// 口令不对（GCM 认证失败）或文件被改过：都按这个报，不区分。
    case wrongPassword
    /// 文件太短 / magic 不对 / 结构损坏。
    case corruptFile
    /// 派生密钥或随机数生成失败（极少见）。
    case cryptoFailure(String)

    var errorDescription: String? {
        switch self {
        case .wrongPassword:
            return "口令不对，请重新输入。"
        case .corruptFile:
            return "备份文件已损坏，打不开。"
        case .cryptoFailure(let detail):
            return "加密失败：\(detail)"
        }
    }
}

enum EncryptedBackupService {

    private static let magic = Data("ZZU1".utf8)
    private static let saltLength = 16
    private static let nonceLength = 12
    private static let keyLength = 32
    /// PBKDF2 轮数：OWASP 对 HMAC-SHA256 的建议值（210,000）。
    /// 手机上约几百毫秒，只在导入导出时跑一次，不影响列表滚动。
    private static let pbkdf2Rounds: UInt32 = 210_000

    /// 明文 JSON → 加密备份文件数据。口令为空直接报错，不生成弱口令文件。
    static func encrypt(plaintext: Data, password: String) throws -> Data {
        guard !password.isEmpty else {
            throw EncryptedBackupError.cryptoFailure("口令不能为空。")
        }
        let salt = try randomBytes(count: saltLength)
        let key = try deriveKey(password: password, salt: salt)
        let nonceData = try randomBytes(count: nonceLength)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: nonce)
        guard let combined = sealed.combined else {
            throw EncryptedBackupError.cryptoFailure("加密结果异常。")
        }
        var out = Data()
        out.append(magic)
        out.append(salt)
        out.append(nonceData)
        out.append(combined)
        return out
    }

    /// 加密备份文件数据 → 明文 JSON。口令不对抛 wrongPassword。
    static func decrypt(data: Data, password: String) throws -> Data {
        guard data.count > magic.count + saltLength + nonceLength,
              data.prefix(magic.count) == magic else {
            throw EncryptedBackupError.corruptFile
        }
        let salt = data.subdata(in: magic.count..<(magic.count + saltLength))
        let nonceData = data.subdata(in: (magic.count + saltLength)..<(magic.count + saltLength + nonceLength))
        let combined = data.subdata(in: (magic.count + saltLength + nonceLength)..<data.count)
        let key = try deriveKey(password: password, salt: salt)
        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.SealedBox(combined: combined)
        } catch {
            throw EncryptedBackupError.corruptFile
        }
        do {
            return try AES.GCM.open(sealedBox, using: SymmetricKey(data: key))
        } catch {
            // GCM 认证失败：口令不对或文件被改过，对用户只说口令不对。
            throw EncryptedBackupError.wrongPassword
        }
    }

    // MARK: - PBKDF2-HMAC-SHA256（CommonCrypto）

    private static func deriveKey(password: String, salt: Data) throws -> Data {
        // v3 CI 核对：CCKeyDerivationPBKDF 的 Swift 签名（尤其 password 指针
        // 类型与 rounds 参数类型）以 Xcode 报错为准，这里按文档写的常见形式。
        var derived = Data(count: keyLength)
        let status = password.withCString { passwordPtr in
            salt.withUnsafeBytes { saltPtr in
                derived.withUnsafeMutableBytes { derivedPtr in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordPtr,
                        password.utf8.count,
                        saltPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        pbkdf2Rounds,
                        derivedPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        keyLength
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw EncryptedBackupError.cryptoFailure("密钥派生失败（\(status)）。")
        }
        return derived
    }

    private static func randomBytes(count: Int) throws -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, count, ptr.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw EncryptedBackupError.cryptoFailure("随机数生成失败（\(status)）。")
        }
        return data
    }
}
