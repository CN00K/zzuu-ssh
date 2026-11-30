//  zzuu-ssh — 加密备份导出（v2）：AES-GCM + 口令派生密钥
//
//  文件格式（全部拼成一段二进制）：
//      "ZZU1"（4 字节 magic，前 3 字节 "ZZU" 是标识，最后一位是版本号，
//      当前为 1；以后升级格式时改这个数字，decrypt 按版本分支）
//      + salt（16 字节随机）
//      + AES-GCM 密文（SealedBox.combined：nonce 12 字节 + 密文 + 认证 tag 16 字节；
//      nonce 只在 combined 里存一份，不再单独存——旧写法还多存了一份用不上的 nonce）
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
    /// magic 对但版本号比当前新：文件本身是好的，只是这个版本的 App 打不开
    ///（第 8 轮 L-14）。以前一律报 corruptFile，用户可能据此删掉一个完好的备份。
    case unsupportedVersion
    /// 派生密钥或随机数生成失败（极少见）。
    case cryptoFailure(String)

    var errorDescription: String? {
        switch self {
        case .wrongPassword:
            return "口令不对，请重新输入。"
        case .corruptFile:
            return "备份文件已损坏，打不开。"
        case .unsupportedVersion:
            return "备份版本太新，请更新 App 后再导入。"
        case .cryptoFailure(let detail):
            return "加密失败：\(detail)"
        }
    }
}

enum EncryptedBackupService {

    private static let magic = Data("ZZU1".utf8)
    /// magic 前 3 字节是标识，最后一位是版本号。
    private static let magicPrefix = Data("ZZU".utf8)
    /// 当前格式版本（magic 最后一位）；decrypt 按它分支，别的版本报损坏。
    private static let currentVersion: UInt8 = UInt8(ascii: "1")
    private static let saltLength = 16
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
        // nonce 由 CryptoKit 随机生成，存在 sealed.combined 里（开头 12 字节），
        // 不再单独存一份（第 2 轮审计 #13：旧写法多存了一份，decrypt 从没用过）。
        let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key))
        guard let combined = sealed.combined else {
            throw EncryptedBackupError.cryptoFailure("加密结果异常。")
        }
        var out = Data()
        out.append(magic)
        out.append(salt)
        out.append(combined)
        return out
    }

    /// 加密备份文件数据 → 明文 JSON。口令不对抛 wrongPassword。
    static func decrypt(data: Data, password: String) throws -> Data {
        // magic 前 3 字节是标识，最后一位是版本号：只认当前版本 1，
        // 别的版本（以后升级格式用）现在打不开，报损坏，不按 v1 硬解
        //（第 2 轮审计 #12；旧写法只比对整个 "ZZU1"，版本号是死的）。
        // (第 8 轮 L-14) 标识不对与版本不对分开报：magic 对但版本新时报
        // unsupportedVersion，别让用户把一个完好的新版备份当损坏删掉。
        guard data.count > magic.count + saltLength,
              data.prefix(magicPrefix.count) == magicPrefix else {
            throw EncryptedBackupError.corruptFile
        }
        guard data[magicPrefix.count] == currentVersion else {
            throw EncryptedBackupError.unsupportedVersion
        }
        let salt = data.subdata(in: magic.count..<(magic.count + saltLength))
        let combined = data.subdata(in: (magic.count + saltLength)..<data.count)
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
