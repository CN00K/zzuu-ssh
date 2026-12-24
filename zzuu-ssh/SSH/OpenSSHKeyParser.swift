//  zzuu-ssh — 私钥全格式解析与规范化（2026-12-20）
//
//  背景：用户导入 .bin 私钥失败。旧实现只认未加密 OpenSSH / PKCS#8 PEM
//  文本，且 AddServerView 用 String(contentsOf:encoding:.utf8) 读文件，
//  二进制文件直接读失败。现改为按内容识别（不看扩展名），支持：
//  - OpenSSH（openssh-key-v1，PEM 或裸二进制）：ed25519 / ECDSA / RSA，
//    未加密 + bcrypt KDF 加密（aes128/192/256-ctr/cbc、3des-cbc、
//    aes128/256-gcm@openssh.com）
//  - PKCS#8（PEM / DER）：ed25519 / ECDSA / RSA（含 RSA-PSS OID 的钥匙材料）
//  - PKCS#8 加密（ENCRYPTED PRIVATE KEY，PEM / DER）：PBES2
//    （PBKDF2-HMAC-SHA1/256/384/512、scrypt + AES-CBC / 3DES-CBC / DES-CBC）
//  - SEC1 EC（BEGIN EC PRIVATE KEY，PEM / DER）：P-256/384/521
//  - PKCS#1 RSA（BEGIN RSA PRIVATE KEY，PEM / DER）
//  - 传统 PEM 加密（Proc-Type / DEK-Info）：AES-*-CBC / DES-EDE3-CBC / DES-CBC
//  - PuTTY PPK v2 / v3：RSA / ECDSA / ed25519，未加密 + 加密
//    （v2: SHA1 派生 + AES-256-CBC + HMAC-SHA1；
//     v3: Argon2d/i/id + AES-256-CBC + HMAC-SHA256）
//  不支持（明确报错并给转换方法）：DSA、Ed448、X25519、secp256k1 等
//  NIOSSH 不支持的算法；OpenSSH chacha20-poly1305@openssh.com 加密；
//  PKCS#12（.p12/.pfx）；多素数 RSA。
//
//  统一规范化：导入时解密/转换后一律写成未加密 openssh-key-v1 PEM 字符串
//  存 Keychain，连接流程不变，旧 Keychain 里的 PEM 继续能连。
//  RSA 签名钥匙构造走 Citadel 公开 API（见 rsaPrivateKey(fromNormalizedPEM:)）：
//  Insecure.RSA.PrivateKey(sshRsa:) + NIOSSHPrivateKey(custom:)。
//  出处：Citadel README「Helpers」节 Insecure.RSA.PrivateKey(sshRsa: sshFile)；
//  本地 Citadel-verification.md 记录的 SSHCert.swift 签名
//  public convenience init(sshRsa key: String, decryptionKey: Data? = nil) throws
//  与 SSHAuthenticationMethod.rsa 内部 NIOSSHPrivateKey(custom:)。
//  注意：核实的是 main 分支与本地笔记，未逐字读 0.12.1 tag 源码，CI 需核对。
//
//  本机无 Swift 工具链，未编译；解析逻辑已用 Python 原型对
//  ssh-keygen/openssl 生成的 34 个样本逐个验证（规范化结果经
//  ssh-keygen -y 验活），Swift 代码为原型的逐行镜像。

import Citadel
import Crypto
import Foundation
import NIOSSH
#if canImport(CommonCrypto)
import CommonCrypto
#endif

// MARK: - 错误（中文）

public enum OpenSSHKeyError: Error, LocalizedError {
    /// 格式认不出来。
    case unsupportedFormat(String)
    /// 加密私钥，需要用户输口令（参数是格式名，如 "OpenSSH" / "PPK"）。
    case needsPassphrase(String)
    /// 口令不对（解密校验 / MAC 校验失败）。
    case wrongPassphrase
    /// 内容损坏 / 字段对不上。
    case invalidKey(String)
    /// 旧版遗留 case（现已支持加密/RSA/SEC1，不再抛出，保留源码兼容）。
    case encryptedKey
    case rsaNotSupported
    case sec1NotSupported

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let detail):
            return "无法识别的私钥格式：\(detail)"
        case .needsPassphrase(let format):
            return "这是加密的\(format)私钥，请输入口令解密导入"
        case .wrongPassphrase:
            return "私钥口令不正确，请重新输入"
        case .invalidKey(let detail):
            return "私钥损坏或不完整：\(detail)"
        case .encryptedKey:
            return "加密私钥需要口令"
        case .rsaNotSupported:
            return "RSA 密钥不受支持"
        case .sec1NotSupported:
            return "SEC1 格式不受支持"
        }
    }

    /// UI 用：是不是“需要输口令”这一类（弹口令框重试）。
    public var isNeedsPassphrase: Bool {
        if case .needsPassphrase = self { return true }
        return false
    }

    /// UI 用：是不是口令不对（只有这一类才重新弹口令框）。
    public var isWrongPassphrase: Bool {
        if case .wrongPassphrase = self { return true }
        return false
    }
}

// MARK: - 规范化结果

/// 导入校验通过的私钥：pem 是未加密 openssh-key-v1 PEM，存 Keychain 的就是它。
public struct NormalizedPrivateKey {
    public let pem: String
    /// 如 "RSA 2048" / "ed25519" / "ECDSA P-256"，给导入状态行显示。
    public let algorithmDescription: String
    /// 如 "OpenSSH" / "PKCS#8 DER" / "PPK v3"，给导入状态行显示。
    public let formatDescription: String
    /// 原文件是否加密（解密后存本机 Keychain，UI 要明说）。
    public let wasEncrypted: Bool
    public let comment: String
}

// MARK: - 内部钥匙材料

private enum KeyMaterial: Equatable {
    case ed25519(seed: Data)
    case ecdsa(curve: String, scalar: Data)  // curve: nistp256/384/521，scalar 为大端量级
    case rsa(n: Data, e: Data, d: Data, iqmp: Data, p: Data, q: Data)

    var algorithmDescription: String {
        switch self {
        case .ed25519: return "ed25519"
        case .ecdsa(let curve, _):
            return "ECDSA P-\(curve.dropFirst("nistp".count))"
        case .rsa(let n, _, _, _, _, _):
            return "RSA \(KeyMaterial.bitLength(of: n))"
        }
    }

    static func bitLength(of magnitude: Data) -> Int {
        let bytes = [UInt8](magnitude.drop(while: { $0 == 0 }))
        guard let first = bytes.first else { return 0 }
        return (bytes.count - 1) * 8 + (8 - first.leadingZeroBitCount)
    }
}

private struct ParsedKey {
    var material: KeyMaterial
    var format: String
    var wasEncrypted: Bool
    var comment: String
}

// MARK: - 解析器入口

public enum OpenSSHKeyParser {

    /// 导入/保存时校验并规范化：按内容识别格式，加密的需要 passphrase
    /// （没给或给空时抛 needsPassphrase，UI 弹口令框后带口令重试）。
    public static func normalize(data: Data, passphrase: String?) throws -> NormalizedPrivateKey {
        let parsed = try parseAny(data: data, passphrase: passphrase, depth: 0)
        let pem = try encodeOpenSSHPEM(material: parsed.material, comment: parsed.comment)
        // 回读自检：规范化结果必须能被自己的解析器读回同一把钥匙，
        // RSA 还要能被 Citadel 构造（连接时走的就是这条路）。
        let reread = try parseAny(data: Data(pem.utf8), passphrase: nil, depth: 0)
        guard reread.material == parsed.material else {
            throw OpenSSHKeyError.invalidKey("规范化回读不一致")
        }
        if case .rsa = parsed.material {
            _ = try rsaPrivateKey(fromNormalizedPEM: pem)
        }
        return NormalizedPrivateKey(
            pem: pem,
            algorithmDescription: parsed.material.algorithmDescription,
            formatDescription: parsed.format,
            wasEncrypted: parsed.wasEncrypted,
            comment: parsed.comment
        )
    }

    /// 粘贴框走同一解析。
    public static func normalize(text: String, passphrase: String?) throws -> NormalizedPrivateKey {
        try normalize(data: Data(text.utf8), passphrase: passphrase)
    }

    /// 连接时用：Keychain 里的字符串（规范化 PEM 或旧版存的 PEM）→ NIOSSHPrivateKey。
    /// 旧的未加密 OpenSSH / PKCS#8 PEM 继续能连；RSA 走 Citadel。
    public static func parse(_ pem: String) throws -> NIOSSHPrivateKey {
        let parsed = try parseAny(data: Data(pem.utf8), passphrase: nil, depth: 0)
        switch parsed.material {
        case .ed25519(let seed):
            return NIOSSHPrivateKey(ed25519Key: try Curve25519.Signing.PrivateKey(rawRepresentation: seed))
        case .ecdsa(let curve, let scalar):
            let size = curveSize(curve)
            let magnitudeScalar = magnitude(scalar)
            guard magnitudeScalar.count <= size,
                  magnitudeScalar.contains(where: { $0 != 0 }) else {
                throw OpenSSHKeyError.invalidKey("ECDSA 标量长度不合法")
            }
            let raw = magnitudeScalar.leftPadded(to: size)
            switch curve {
            case "nistp256":
                return NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(rawRepresentation: raw))
            case "nistp384":
                return NIOSSHPrivateKey(p384Key: try P384.Signing.PrivateKey(rawRepresentation: raw))
            default:
                return NIOSSHPrivateKey(p521Key: try P521.Signing.PrivateKey(rawRepresentation: raw))
            }
        case .rsa:
            let normalized = try encodeOpenSSHPEM(material: parsed.material, comment: parsed.comment)
            return NIOSSHPrivateKey(custom: try rsaPrivateKey(fromNormalizedPEM: normalized))
        }
    }

    /// Citadel 公开 API 构造 RSA 签名钥匙（出处见文件头注释）。
    private static func rsaPrivateKey(fromNormalizedPEM pem: String) throws -> Insecure.RSA.PrivateKey {
        do {
            return try Insecure.RSA.PrivateKey(sshRsa: pem)
        } catch {
            throw OpenSSHKeyError.invalidKey("RSA 密钥构造失败：\(error.localizedDescription)")
        }
    }

    static func curveSize(_ curve: String) -> Int {
        switch curve {
        case "nistp256": return 32
        case "nistp384": return 48
        default: return 66
        }
    }

    // MARK: 内容识别

    private static func parseAny(data: Data, passphrase: String?, depth: Int) throws -> ParsedKey {
        guard data.count <= 1_048_576 else {
            throw OpenSSHKeyError.invalidKey("文件太大，不像私钥")
        }
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }  // BOM
        let trimmed = bytes.trimmedWhitespace()
        guard !trimmed.isEmpty else {
            throw OpenSSHKeyError.unsupportedFormat("内容为空")
        }
        if trimmed.starts(with: [UInt8]("openssh-key-v1\0".utf8)) {
            let (material, comment, encrypted) = try parseOpenSSH(data: trimmed, passphrase: passphrase)
            return ParsedKey(material: material, format: "OpenSSH 二进制", wasEncrypted: encrypted, comment: comment)
        }
        if let text = String(data: trimmed, encoding: .utf8) {
            if text.contains("PuTTY-User-Key-File-") {
                return try parsePPK(text: text, passphrase: passphrase)
            }
            if text.contains("-----BEGIN ") {
                return try parsePEM(text: text, passphrase: passphrase)
            }
            let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            if firstLine.hasPrefix("ssh-rsa ") || firstLine.hasPrefix("ssh-ed25519 ")
                || firstLine.hasPrefix("ecdsa-sha2-") || firstLine.hasPrefix("sk-") {
                throw OpenSSHKeyError.unsupportedFormat("这是公钥（.pub），请导入私钥文件")
            }
            // 纯 base64 粘贴（没有 PEM 头尾）：解出来再按内容识别一次。
            if depth == 0 {
                let compact = text.filter { !$0.isWhitespace }
                let base64Chars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "+/="))
                if compact.count >= 40,
                   compact.unicodeScalars.allSatisfy({ base64Chars.contains($0) }),
                   let decoded = Data(base64Encoded: compact) {
                    return try parseAny(data: decoded, passphrase: passphrase, depth: depth + 1)
                }
            }
            throw OpenSSHKeyError.unsupportedFormat("不是私钥内容（支持 OpenSSH / PKCS#8 / SEC1 / PKCS#1 / PPK，PEM 或二进制 DER）")
        }
        // 二进制：DER 结构识别（PKCS#8 / 加密 PKCS#8 / SEC1 / PKCS#1）
        return try parseDER(data: trimmed, passphrase: passphrase)
    }
}

// MARK: - OpenSSH（openssh-key-v1）

extension OpenSSHKeyParser {

    private struct OpenSSHCipher {
        var keyLength: Int
        var ivLength: Int
        var kind: Kind
        enum Kind { case none, ctr, cbc, gcm }
    }

    private static func openSSHCipher(_ name: String) -> OpenSSHCipher? {
        switch name {
        case "none": return OpenSSHCipher(keyLength: 0, ivLength: 0, kind: .none)
        case "aes128-ctr": return OpenSSHCipher(keyLength: 16, ivLength: 16, kind: .ctr)
        case "aes192-ctr": return OpenSSHCipher(keyLength: 24, ivLength: 16, kind: .ctr)
        case "aes256-ctr": return OpenSSHCipher(keyLength: 32, ivLength: 16, kind: .ctr)
        case "aes128-cbc": return OpenSSHCipher(keyLength: 16, ivLength: 16, kind: .cbc)
        case "aes192-cbc": return OpenSSHCipher(keyLength: 24, ivLength: 16, kind: .cbc)
        case "aes256-cbc": return OpenSSHCipher(keyLength: 32, ivLength: 16, kind: .cbc)
        case "3des-cbc": return OpenSSHCipher(keyLength: 24, ivLength: 8, kind: .cbc)
        case "aes128-gcm@openssh.com": return OpenSSHCipher(keyLength: 16, ivLength: 12, kind: .gcm)
        case "aes256-gcm@openssh.com": return OpenSSHCipher(keyLength: 32, ivLength: 12, kind: .gcm)
        default: return nil
        }
    }

    private static func parseOpenSSH(data: Data, passphrase: String?) throws
        -> (material: KeyMaterial, comment: String, wasEncrypted: Bool) {
        var reader = SSHReader(data: data)
        guard try reader.readRaw(count: 15) == Data("openssh-key-v1\0".utf8) else {
            throw OpenSSHKeyError.invalidKey("不是 openssh-key-v1 格式")
        }
        let cipherName = try reader.readString()
        let kdfName = try reader.readString()
        let kdfOptions = try reader.readData()
        guard let cipher = openSSHCipher(cipherName) else {
            if cipherName.hasPrefix("chacha20-poly1305") {
                throw OpenSSHKeyError.unsupportedFormat(
                    "OpenSSH chacha20-poly1305 加密暂不支持，请用 ssh-keygen -p -Z aes256-ctr 换一种加密方式或去掉口令再导入")
            }
            throw OpenSSHKeyError.unsupportedFormat("OpenSSH 加密算法 \(cipherName)")
        }
        let keyCount = try reader.readUInt32()
        guard keyCount == 1 else {
            throw OpenSSHKeyError.unsupportedFormat("OpenSSH 文件含 \(keyCount) 把钥匙，只支持 1 把")
        }
        _ = try reader.readData()  // 公钥部分
        let encryptedBlock = try reader.readData()

        let plainBlock: Data
        var wasEncrypted = false
        if cipher.kind == .none {
            plainBlock = encryptedBlock
        } else {
            wasEncrypted = true
            guard let passphrase, !passphrase.isEmpty else {
                throw OpenSSHKeyError.needsPassphrase("OpenSSH")
            }
            guard kdfName == "bcrypt" else {
                throw OpenSSHKeyError.unsupportedFormat("OpenSSH KDF \(kdfName)")
            }
            var kdfReader = SSHReader(data: kdfOptions)
            let salt = try kdfReader.readData()
            let rounds = try kdfReader.readUInt32()
            // H04：轮数上限收紧（ssh-keygen 默认 16；128 已远超常规，
            // 再高只会把导入拖成分钟级卡死）。
            guard rounds >= 1, rounds <= 128 else {
                throw OpenSSHKeyError.invalidKey("bcrypt 轮数异常：\(rounds)")
            }
            guard (8...64).contains(salt.count) else {
                throw OpenSSHKeyError.invalidKey("bcrypt 盐长度异常：\(salt.count)")
            }
            let keyMaterial = bcryptPBKDF(
                password: Data(passphrase.utf8), salt: salt,
                keyLength: cipher.keyLength + cipher.ivLength, rounds: Int(rounds))
            let key = keyMaterial.prefix(cipher.keyLength)
            let iv = keyMaterial.suffix(cipher.ivLength)
            switch cipher.kind {
            case .ctr:
                plainBlock = try aesCTRDecrypt(key: Data(key), iv: Data(iv), data: encryptedBlock)
            case .cbc:
                let algorithm: SymAlgorithm = cipherName == "3des-cbc" ? .tripleDES : .aes
                plainBlock = try symDecrypt(
                    algorithm: algorithm, key: Data(key), iv: Data(iv),
                    data: encryptedBlock, pkcs7Padding: false)
            case .gcm:
                guard encryptedBlock.count > 16 else {
                    throw OpenSSHKeyError.invalidKey("GCM 密文太短")
                }
                do {
                    let nonce = try AES.GCM.Nonce(data: iv)
                    let box = try AES.GCM.SealedBox(
                        nonce: nonce,
                        ciphertext: encryptedBlock.dropLast(16),
                        tag: encryptedBlock.suffix(16))
                    plainBlock = try AES.GCM.open(box, using: SymmetricKey(data: key))
                } catch {
                    throw OpenSSHKeyError.wrongPassphrase
                }
            case .none:
                plainBlock = encryptedBlock
            }
        }

        var block = SSHReader(data: plainBlock)
        let check1 = try block.readUInt32()
        let check2 = try block.readUInt32()
        guard check1 == check2 else {
            // 加密文件校验值对不上 = 口令不对（未加密则是文件损坏）。
            if wasEncrypted { throw OpenSSHKeyError.wrongPassphrase }
            throw OpenSSHKeyError.invalidKey("校验值不一致")
        }
        let keyType = try block.readString()
        switch keyType {
        case "ssh-ed25519":
            let publicKey = try block.readData()
            let privateKey = try block.readData()
            // OpenSSH 私钥段应为 64 字节 seed+公钥（少数工具写 32 字节 seed）；
            // 超长不截断，公钥对不上直接报错，避免静默换钥匙。
            guard publicKey.count == 32,
                  privateKey.count == 32 || privateKey.count == 64 else {
                throw OpenSSHKeyError.invalidKey("ed25519 私钥段长度不合法")
            }
            let seed = Data(privateKey.prefix(32))
            if privateKey.count == 64,
               Data(privateKey.suffix(32)) != publicKey {
                throw OpenSSHKeyError.invalidKey("ed25519 私钥段与公钥对不上")
            }
            if let derived = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed),
               derived.publicKey.rawRepresentation != publicKey {
                throw OpenSSHKeyError.invalidKey("ed25519 私钥与公钥对不上")
            }
            let comment = (try? block.readString()) ?? ""
            return (.ed25519(seed: seed), comment, wasEncrypted)
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            let curve = String(keyType.dropFirst("ecdsa-sha2-".count))
            _ = try block.readString()  // 曲线名
            _ = try block.readData()    // 公钥点
            let scalar = try block.readData()
            let comment = (try? block.readString()) ?? ""
            return (.ecdsa(curve: curve,
                           scalar: try validatedECDSAScalar(curve: curve, scalar: scalar)),
                    comment, wasEncrypted)
        case "ssh-rsa":
            let n = try block.readData()
            let e = try block.readData()
            let d = try block.readData()
            let iqmp = try block.readData()
            let p = try block.readData()
            let q = try block.readData()
            let comment = (try? block.readString()) ?? ""
            return (.rsa(n: magnitude(n), e: magnitude(e), d: magnitude(d),
                         iqmp: magnitude(iqmp), p: magnitude(p), q: magnitude(q)),
                    comment, wasEncrypted)
        default:
            throw OpenSSHKeyError.unsupportedFormat(
                "OpenSSH 密钥类型 \(keyType)（只支持 ed25519 / ECDSA / RSA）")
        }
    }
}

// MARK: - DER 容器（PKCS#8 / SEC1 / PKCS#1 / 加密 PKCS#8）

extension OpenSSHKeyParser {

    private static let oidEd25519 = "1.3.101.112"
    private static let oidECPublicKey = "1.2.840.10045.2.1"
    private static let oidRSA = "1.2.840.113549.1.1.1"
    private static let oidRSAPSS = "1.2.840.113549.1.1.10"
    private static let oidCurve: [String: String] = [
        "1.2.840.10045.3.1.7": "nistp256",
        "1.3.132.0.34": "nistp384",
        "1.3.132.0.35": "nistp521",
    ]

    /// 裸 DER 按结构识别：加密 PKCS#8 / PKCS#8 / SEC1 / PKCS#1。
    private static func parseDER(data: Data, passphrase: String?) throws -> ParsedKey {
        var reader = DERReader(data: data)
        let (tag, content) = try reader.readTLV()
        guard tag == 0x30 else {
            throw OpenSSHKeyError.unsupportedFormat("二进制内容不是 DER 私钥（支持 PKCS#8 / SEC1 / PKCS#1 DER）")
        }
        let children = try derChildren(content)
        if children.count == 2, children[0].tag == 0x30, children[1].tag == 0x04 {
            let material = try parseEncryptedPKCS8(content: content, passphrase: passphrase)
            return ParsedKey(material: material, format: "PKCS#8 加密 DER", wasEncrypted: true, comment: "")
        }
        if children.count >= 3, children[0].tag == 0x02,
           children[1].tag == 0x30, children[2].tag == 0x04 {
            return ParsedKey(material: try parsePKCS8(content: content),
                             format: "PKCS#8 DER", wasEncrypted: false, comment: "")
        }
        if children.count >= 2, children[0].tag == 0x02, children[1].tag == 0x04 {
            return ParsedKey(material: try parseSEC1(content: content, curveHint: nil),
                             format: "SEC1 DER", wasEncrypted: false, comment: "")
        }
        if children.count >= 9, children.prefix(9).allSatisfy({ $0.tag == 0x02 }) {
            return ParsedKey(material: try parsePKCS1(content: content),
                             format: "PKCS#1 DER", wasEncrypted: false, comment: "")
        }
        throw OpenSSHKeyError.unsupportedFormat("DER 结构认不出来（可能是证书或 PKCS#12；.p12/.pfx 请先用 openssl pkcs8 转出私钥再导入）")
    }

    private static func parsePKCS8(content: Data) throws -> KeyMaterial {
        let children = try derChildren(content)
        guard children.count >= 3, children[0].tag == 0x02,
              children[1].tag == 0x30, children[2].tag == 0x04 else {
            throw OpenSSHKeyError.invalidKey("PKCS#8 字段不完整")
        }
        let algorithm = try derChildren(children[1].content)
        guard let first = algorithm.first, first.tag == 0x06 else {
            throw OpenSSHKeyError.invalidKey("PKCS#8 缺算法 OID")
        }
        let oid = try oidString(first.content)
        let privateOctets = children[2].content
        switch oid {
        case oidEd25519:
            let inner = try derChildren(privateOctets)
            guard let seed = inner.first, seed.tag == 0x04, seed.content.count == 32 else {
                throw OpenSSHKeyError.invalidKey("ed25519 seed 不是 32 字节")
            }
            return .ed25519(seed: seed.content)
        case oidECPublicKey:
            var curve: String?
            if algorithm.count > 1, algorithm[1].tag == 0x06 {
                let curveOID = try oidString(algorithm[1].content)
                guard let found = oidCurve[curveOID] else {
                    throw OpenSSHKeyError.unsupportedFormat(
                        "椭圆曲线 \(curveOID)（只支持 P-256/384/521）")
                }
                curve = found
            }
            var innerReader = DERReader(data: privateOctets)
            let (tag, sec1Content) = try innerReader.readTLV()
            guard tag == 0x30 else { throw OpenSSHKeyError.invalidKey("PKCS#8 EC 内层不是 SEC1") }
            return try parseSEC1(content: sec1Content, curveHint: curve)
        case oidRSA, oidRSAPSS:
            var innerReader = DERReader(data: privateOctets)
            let (tag, pkcs1Content) = try innerReader.readTLV()
            guard tag == 0x30 else { throw OpenSSHKeyError.invalidKey("PKCS#8 RSA 内层不是 PKCS#1") }
            return try parsePKCS1(content: pkcs1Content)
        default:
            throw OpenSSHKeyError.unsupportedFormat(
                "PKCS#8 算法 OID \(oid)（只支持 ed25519 / ECDSA / RSA）")
        }
    }

    private static func parseSEC1(content: Data, curveHint: String?) throws -> KeyMaterial {
        let children = try derChildren(content)
        guard children.count >= 2, children[0].tag == 0x02, children[1].tag == 0x04 else {
            throw OpenSSHKeyError.invalidKey("SEC1 字段不完整")
        }
        let scalar = children[1].content
        var curve = curveHint
        for child in children.dropFirst(2) where child.tag == 0xA0 {
            let inner = try derChildren(child.content)
            if let first = inner.first, first.tag == 0x06 {
                let curveOID = try oidString(first.content)
                guard let found = oidCurve[curveOID] else {
                    throw OpenSSHKeyError.unsupportedFormat(
                        "椭圆曲线 \(curveOID)（只支持 P-256/384/521）")
                }
                curve = found
            }
        }
        if curve == nil {
            // 无曲线参数时按标量长度推断（32/48/66 互不重叠才敢认）。
            switch scalar.count {
            case 32: curve = "nistp256"
            case 48: curve = "nistp384"
            case 66: curve = "nistp521"
            default: break
            }
        }
        guard let resolvedCurve = curve else {
            throw OpenSSHKeyError.invalidKey("SEC1 缺曲线参数且标量长度无法推断曲线")
        }
        return .ecdsa(curve: resolvedCurve,
                      scalar: try validatedECDSAScalar(curve: resolvedCurve, scalar: scalar))
    }

    private static func parsePKCS1(content: Data) throws -> KeyMaterial {
        let children = try derChildren(content)
        guard children.count >= 9, children.prefix(9).allSatisfy({ $0.tag == 0x02 }) else {
            throw OpenSSHKeyError.invalidKey("PKCS#1 字段不完整")
        }
        let version = try derInteger(children[0].content)
        guard version == 0 else {
            throw OpenSSHKeyError.unsupportedFormat("多素数 RSA（version=\(version)）")
        }
        // version, n, e, d, p, q, dP, dQ, qInv（qInv 即 OpenSSH 的 iqmp）
        let values = children[1...8].map { magnitude($0.content) }
        return .rsa(n: values[0], e: values[1], d: values[2],
                    iqmp: values[7], p: values[3], q: values[4])
    }

    // MARK: PKCS#8 加密（PBES2）

    private static func parseEncryptedPKCS8(content: Data, passphrase: String?) throws -> KeyMaterial {
        let children = try derChildren(content)
        guard children.count == 2, children[0].tag == 0x30, children[1].tag == 0x04 else {
            throw OpenSSHKeyError.invalidKey("加密 PKCS#8 字段不完整")
        }
        let algorithm = try derChildren(children[0].content)
        guard let first = algorithm.first, first.tag == 0x06 else {
            throw OpenSSHKeyError.invalidKey("加密 PKCS#8 缺算法 OID")
        }
        let oid = try oidString(first.content)
        guard oid == "1.2.840.113549.1.5.13" else {  // PBES2
            throw OpenSSHKeyError.unsupportedFormat(
                "PKCS#8 加密方案 OID \(oid)（只支持 PBES2，请用 openssl pkcs8 -topk8 重新加密）")
        }
        guard let passphrase, !passphrase.isEmpty else {
            throw OpenSSHKeyError.needsPassphrase("PKCS#8")
        }
        guard algorithm.count > 1 else { throw OpenSSHKeyError.invalidKey("PBES2 缺参数") }
        let params = try derChildren(algorithm[1].content)
        guard params.count == 2 else { throw OpenSSHKeyError.invalidKey("PBES2 参数不完整") }

        // 加密算法
        let encAlgorithm = try derChildren(params[1].content)
        guard let encFirst = encAlgorithm.first, encFirst.tag == 0x06,
              encAlgorithm.count > 1 else {
            throw OpenSSHKeyError.invalidKey("PBES2 缺加密算法")
        }
        let encOID = try oidString(encFirst.content)
        let symAlgorithm: SymAlgorithm
        let keyLength: Int
        switch encOID {
        case "2.16.840.1.101.3.4.1.2": symAlgorithm = .aes; keyLength = 16
        case "2.16.840.1.101.3.4.1.22": symAlgorithm = .aes; keyLength = 24
        case "2.16.840.1.101.3.4.1.42": symAlgorithm = .aes; keyLength = 32
        case "1.2.840.113549.3.7": symAlgorithm = .tripleDES; keyLength = 24
        case "1.3.14.3.2.7": symAlgorithm = .des; keyLength = 8
        default:
            throw OpenSSHKeyError.unsupportedFormat("PBES2 加密算法 OID \(encOID)")
        }
        // H01：CBC IV 必须是 OCTET STRING 且长度与算法块大小一致
        //（AES 16 / DES·3DES 8），不让 CommonCrypto 读越界或静默截断。
        guard encAlgorithm[1].tag == 0x04 else {
            throw OpenSSHKeyError.invalidKey("PBES2 IV 不是 OCTET STRING")
        }
        let iv = encAlgorithm[1].content
        let expectedIVLength = symAlgorithm == .aes ? 16 : 8
        guard iv.count == expectedIVLength else {
            throw OpenSSHKeyError.invalidKey(
                "PBES2 IV 长度不合法：\(iv.count)（应为 \(expectedIVLength)）")
        }

        // KDF
        let kdfAlgorithm = try derChildren(params[0].content)
        guard let kdfFirst = kdfAlgorithm.first, kdfFirst.tag == 0x06,
              kdfAlgorithm.count > 1 else {
            throw OpenSSHKeyError.invalidKey("PBES2 缺 KDF")
        }
        let kdfOID = try oidString(kdfFirst.content)
        let key: Data
        if kdfOID == "1.2.840.113549.1.5.12" {  // PBKDF2
            let kdfParams = try derChildren(kdfAlgorithm[1].content)
            guard kdfParams.count >= 2 else { throw OpenSSHKeyError.invalidKey("PBKDF2 参数不完整") }
            let salt = kdfParams[0].content
            guard (1...1024).contains(salt.count) else {
                throw OpenSSHKeyError.invalidKey("PBKDF2 盐长度异常：\(salt.count)")
            }
            let iterations = try derInteger(kdfParams[1].content)
            // H04：上限收紧到 100 万（OWASP 建议量级；纯 Swift HMAC
            // 再高导入会长时间卡死）。
            guard iterations >= 1, iterations <= 1_000_000 else {
                throw OpenSSHKeyError.invalidKey("PBKDF2 轮数异常：\(iterations)")
            }
            var derivedLength = keyLength
            var prf: HashKind = .sha1
            for param in kdfParams.dropFirst(2) {
                if param.tag == 0x02 {
                    derivedLength = try derInteger(param.content)
                } else if param.tag == 0x30 {
                    let prfAlgorithm = try derChildren(param.content)
                    if let prfFirst = prfAlgorithm.first, prfFirst.tag == 0x06 {
                        switch try oidString(prfFirst.content) {
                        case "1.2.840.113549.2.7": prf = .sha1
                        case "1.2.840.113549.2.9": prf = .sha256
                        case "1.2.840.113549.2.10": prf = .sha384
                        case "1.2.840.113549.2.11": prf = .sha512
                        default:
                            throw OpenSSHKeyError.unsupportedFormat("PBKDF2 PRF 不是 HMAC-SHA1/256/384/512")
                        }
                    }
                }
            }
            // H04：derivedLength 只接受 keyLength...64，不按攻击者给的
            // 长度派生大块内存；小于 keyLength 的参数本身就不成立。
            guard (keyLength...64).contains(derivedLength) else {
                throw OpenSSHKeyError.invalidKey("PBKDF2 derivedLength 异常：\(derivedLength)")
            }
            key = Data(pbkdf2(password: Data(passphrase.utf8), salt: salt,
                              iterations: iterations, keyLength: derivedLength,
                              hash: prf).prefix(keyLength))
        } else if kdfOID == "1.3.6.1.4.1.11591.4.11" {  // scrypt
            let kdfParams = try derChildren(kdfAlgorithm[1].content)
            guard kdfParams.count >= 4 else { throw OpenSSHKeyError.invalidKey("scrypt 参数不完整") }
            let salt = kdfParams[0].content
            guard (1...1024).contains(salt.count) else {
                throw OpenSSHKeyError.invalidKey("scrypt 盐长度异常：\(salt.count)")
            }
            let n = try derInteger(kdfParams[1].content)
            let r = try derInteger(kdfParams[2].content)
            let p = try derInteger(kdfParams[3].content)
            var derivedLength = keyLength
            if kdfParams.count > 4, kdfParams[4].tag == 0x02 {
                derivedLength = try derInteger(kdfParams[4].content)
            }
            guard (keyLength...64).contains(derivedLength) else {
                throw OpenSSHKeyError.invalidKey("scrypt derivedLength 异常：\(derivedLength)")
            }
            key = Data(try scrypt(password: Data(passphrase.utf8), salt: salt,
                                  n: n, r: r, p: p,
                                  keyLength: derivedLength).prefix(keyLength))
        } else {
            throw OpenSSHKeyError.unsupportedFormat("PBES2 KDF OID \(kdfOID)（只支持 PBKDF2 / scrypt）")
        }

        let plain: Data
        do {
            plain = try symDecrypt(algorithm: symAlgorithm, key: key, iv: iv,
                                   data: children[1].content, pkcs7Padding: true)
        } catch {
            throw OpenSSHKeyError.wrongPassphrase
        }
        var reader = DERReader(data: plain)
        guard let (tag, pkcs8Content) = try? reader.readTLV(), tag == 0x30,
              let material = try? parsePKCS8(content: pkcs8Content) else {
            throw OpenSSHKeyError.wrongPassphrase
        }
        return material
    }
}

// MARK: - PEM（含传统 Proc-Type / DEK-Info 加密）

extension OpenSSHKeyParser {

    private static func parsePEM(text: String, passphrase: String?) throws -> ParsedKey {
        var label: String?
        var headers: [String: String] = [:]
        var base64 = ""
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("-----BEGIN "), line.hasSuffix("-----") {
                label = String(line.dropFirst("-----BEGIN ".count).dropLast("-----".count))
                continue
            }
            if line.hasPrefix("-----END ") { break }
            guard label != nil, !line.isEmpty else { continue }
            // PEM 头（Proc-Type / DEK-Info / Comment）：base64 开始前带冒号的行。
            if base64.isEmpty, let colon = line.firstIndex(of: ":"),
               line[..<colon].allSatisfy({ $0.isLetter || $0 == "-" }) {
                let key = String(line[..<colon])
                let value = line[line.index(after: colon)...]
                    .trimmingCharacters(in: .whitespaces)
                headers[key] = value
                continue
            }
            base64 += line
        }
        guard let label else {
            throw OpenSSHKeyError.unsupportedFormat("PEM 头不完整")
        }
        guard let der = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
            throw OpenSSHKeyError.invalidKey("PEM base64 解码失败")
        }
        let comment = headers["Comment"] ?? ""

        if label == "OPENSSH PRIVATE KEY" {
            let (material, keyComment, encrypted) = try parseOpenSSH(data: der, passphrase: passphrase)
            return ParsedKey(material: material, format: "OpenSSH",
                             wasEncrypted: encrypted,
                             comment: keyComment.isEmpty ? comment : keyComment)
        }
        if label == "ENCRYPTED PRIVATE KEY" {
            var reader = DERReader(data: der)
            let (tag, content) = try reader.readTLV()
            guard tag == 0x30 else { throw OpenSSHKeyError.invalidKey("加密 PKCS#8 不是 DER SEQUENCE") }
            let material = try parseEncryptedPKCS8(content: content, passphrase: passphrase)
            return ParsedKey(material: material, format: "PKCS#8 加密",
                             wasEncrypted: true, comment: comment)
        }
        if label == "DSA PRIVATE KEY" {
            throw OpenSSHKeyError.unsupportedFormat("DSA 密钥（NIOSSH 不支持，请换 ed25519 / ECDSA / RSA）")
        }
        if label == "CERTIFICATE" || label.hasSuffix("CERTIFICATE") {
            throw OpenSSHKeyError.unsupportedFormat("这是证书，不是私钥")
        }

        var plainDER = der
        var wasEncrypted = false
        if let dekInfo = headers["DEK-Info"] {
            // 传统 PEM 加密：EVP_BytesToKey（MD5，1 轮，盐 = IV 前 8 字节）
            wasEncrypted = true
            guard let passphrase, !passphrase.isEmpty else {
                throw OpenSSHKeyError.needsPassphrase("传统 PEM")
            }
            let parts = dekInfo.split(separator: ",", maxSplits: 1)
            guard parts.count == 2, let iv = Data(hexString: String(parts[1]).trimmingCharacters(in: .whitespaces)) else {
                throw OpenSSHKeyError.invalidKey("DEK-Info 头损坏")
            }
            let cipherName = String(parts[0]).trimmingCharacters(in: .whitespaces)
            let algorithm: SymAlgorithm
            let keyLength: Int
            switch cipherName {
            case "AES-128-CBC": algorithm = .aes; keyLength = 16
            case "AES-192-CBC": algorithm = .aes; keyLength = 24
            case "AES-256-CBC": algorithm = .aes; keyLength = 32
            case "DES-EDE3-CBC": algorithm = .tripleDES; keyLength = 24
            case "DES-CBC": algorithm = .des; keyLength = 8
            default:
                throw OpenSSHKeyError.unsupportedFormat("传统 PEM 加密算法 \(cipherName)")
            }
            // H01：IV 长度必须与算法块大小一致（AES 16 / DES·3DES 8）；
            // 盐取 IV 前 8 字节，IV 太短时旧代码会拿短盐派生错钥匙。
            let expectedIVLength = algorithm == .aes ? 16 : 8
            guard iv.count == expectedIVLength else {
                throw OpenSSHKeyError.invalidKey(
                    "DEK-Info IV 长度不合法：\(iv.count)（应为 \(expectedIVLength)）")
            }
            var material = Data()
            var previous = Data()
            while material.count < keyLength {
                previous = Data(Insecure.MD5.hash(data: previous + Data(passphrase.utf8) + iv.prefix(8)))
                material += previous
            }
            do {
                plainDER = try symDecrypt(algorithm: algorithm, key: Data(material.prefix(keyLength)),
                                          iv: iv, data: der, pkcs7Padding: true)
            } catch {
                throw OpenSSHKeyError.wrongPassphrase
            }
        }

        var reader = DERReader(data: plainDER)
        guard let (tag, content) = try? reader.readTLV(), tag == 0x30 else {
            if wasEncrypted { throw OpenSSHKeyError.wrongPassphrase }
            throw OpenSSHKeyError.invalidKey("PEM 内容不是 DER SEQUENCE")
        }
        switch label {
        case "PRIVATE KEY":
            return ParsedKey(material: try parsePKCS8(content: content),
                             format: "PKCS#8", wasEncrypted: wasEncrypted, comment: comment)
        case "EC PRIVATE KEY":
            return ParsedKey(material: try parseSEC1(content: content, curveHint: nil),
                             format: "SEC1", wasEncrypted: wasEncrypted, comment: comment)
        case "RSA PRIVATE KEY":
            return ParsedKey(material: try parsePKCS1(content: content),
                             format: "PKCS#1", wasEncrypted: wasEncrypted, comment: comment)
        default:
            // 不认识的标签：按 DER 结构再认一次。
            var parsed = try parseDER(data: plainDER, passphrase: passphrase)
            parsed.wasEncrypted = parsed.wasEncrypted || wasEncrypted
            if parsed.comment.isEmpty { parsed.comment = comment }
            return parsed
        }
    }
}

// MARK: - PuTTY PPK v2 / v3

extension OpenSSHKeyParser {

    private static func parsePPK(text: String, passphrase: String?) throws -> ParsedKey {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let first = lines.first, first.hasPrefix("PuTTY-User-Key-File-") else {
            throw OpenSSHKeyError.invalidKey("不是 PPK 文件")
        }
        // 首行：PuTTY-User-Key-File-2: ssh-rsa / -3: ssh-ed25519 等
        let afterPrefix = first.dropFirst("PuTTY-User-Key-File-".count)
        guard let colon = afterPrefix.firstIndex(of: ":"),
              let version = Int(afterPrefix[..<colon]) else {
            throw OpenSSHKeyError.invalidKey("PPK 首行损坏")
        }
        let algorithm = afterPrefix[afterPrefix.index(after: colon)...]
            .trimmingCharacters(in: .whitespaces)

        var fields: [String: String] = [:]
        var publicBlob = Data()
        var privateBlob = Data()
        var index = 1
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("Public-Lines:") || line.hasPrefix("Private-Lines:") {
                // H03：count 必须落在 0...剩余行数，负数/超大/非数字
                // 直接报错；旧写法 min() 钳制会把截断文件当完整文件读，
                // 负数还会让 index 倒退死循环。
                let isPublic = line.hasPrefix("Public-Lines:")
                let countText = line.dropFirst(isPublic ? "Public-Lines:".count
                                                         : "Private-Lines:".count)
                    .trimmingCharacters(in: .whitespaces)
                guard let count = Int(countText),
                      (0...(lines.count - index - 1)).contains(count) else {
                    throw OpenSSHKeyError.invalidKey(
                        "PPK \(isPublic ? "Public-Lines" : "Private-Lines") 行数不合法：\(countText)")
                }
                let chunk = lines[(index + 1)..<(index + 1 + count)].joined()
                guard let decoded = Data(base64Encoded: chunk) else {
                    throw OpenSSHKeyError.invalidKey(
                        "PPK \(isPublic ? "公钥" : "私钥")段 base64 解码失败")
                }
                if isPublic { publicBlob = decoded } else { privateBlob = decoded }
                index += 1 + count
                continue
            }
            if let colon = line.firstIndex(of: ":") {
                let key = String(line[..<colon])
                let value = line[line.index(after: colon)...]
                    .trimmingCharacters(in: .whitespaces)
                fields[key] = value
            }
            index += 1
        }
        guard !publicBlob.isEmpty, !privateBlob.isEmpty else {
            throw OpenSSHKeyError.invalidKey("PPK 缺公钥/私钥段")
        }
        let encryption = fields["Encryption"] ?? "none"
        let comment = fields["Comment"] ?? ""
        // M03：缺 Private-MAC / Private-Hash 直接判损坏——没有 MAC 就
        // 无法验证口令与文件完整性，旧代码会跳过校验照单全收。
        guard let macHex = (fields["Private-MAC"] ?? fields["Private-Hash"])?.lowercased(),
              !macHex.isEmpty else {
            throw OpenSSHKeyError.invalidKey("PPK 缺 Private-MAC / Private-Hash，文件不完整")
        }
        let expectedMACLength = version == 3 ? 64 : 40
        guard macHex.count == expectedMACLength,
              macHex.allSatisfy({ $0.isHexDigit }) else {
            throw OpenSSHKeyError.invalidKey("PPK MAC 格式不合法")
        }
        let encrypted = encryption != "none"
        if encrypted {
            guard encryption == "aes256-cbc" else {
                throw OpenSSHKeyError.unsupportedFormat("PPK 加密方式 \(encryption)")
            }
            guard let passphrase, !passphrase.isEmpty else {
                throw OpenSSHKeyError.needsPassphrase("PPK")
            }
        }

        let plainPrivate: Data
        if version == 3, encrypted {
            let derivation = fields["Key-Derivation"] ?? ""
            let argonType: Int
            switch derivation {
            case "Argon2d": argonType = 0
            case "Argon2i": argonType = 1
            case "Argon2id": argonType = 2
            default:
                throw OpenSSHKeyError.unsupportedFormat("PPK v3 派生方式 \(derivation)")
            }
            guard let memory = Int(fields["Argon2-Memory"] ?? ""),
                  let passes = Int(fields["Argon2-Passes"] ?? ""),
                  let parallelism = Int(fields["Argon2-Parallelism"] ?? ""),
                  let salt = Data(hexString: fields["Argon2-Salt"] ?? "") else {
                throw OpenSSHKeyError.invalidKey("PPK v3 Argon2 参数不完整")
            }
            guard (8...64).contains(salt.count) else {
                throw OpenSSHKeyError.invalidKey("PPK v3 Argon2 盐长度异常：\(salt.count)")
            }
            let keyMaterial = try argon2(
                password: Data(passphrase!.utf8), salt: salt,
                passes: passes, memoryKiB: memory, parallelism: parallelism,
                outputLength: 80, type: argonType)
            plainPrivate = try symDecrypt(
                algorithm: .aes, key: Data(keyMaterial.prefix(32)),
                iv: Data(keyMaterial[32..<48]), data: privateBlob, pkcs7Padding: false)
            let mac = hmac(
                key: Data(keyMaterial.suffix(32)),
                message: ppkMACMessage(algorithm: algorithm, encryption: encryption,
                                       comment: comment, publicBlob: publicBlob,
                                       privateBlob: plainPrivate),
                hash: .sha256)
            if mac.hexString != macHex {
                throw OpenSSHKeyError.wrongPassphrase
            }
        } else if version == 2 {
            let macKey: Data
            if encrypted {
                let hash0 = Data(Insecure.SHA1.hash(data: Data([0, 0, 0, 0]) + Data(passphrase!.utf8)))
                let hash1 = Data(Insecure.SHA1.hash(data: Data([0, 0, 0, 1]) + Data(passphrase!.utf8)))
                let key = Data((hash0 + hash1).prefix(32))
                plainPrivate = try symDecrypt(
                    algorithm: .aes, key: key, iv: Data(count: 16),
                    data: privateBlob, pkcs7Padding: false)
                macKey = Data(Insecure.SHA1.hash(
                    data: Data("putty-private-key-file-mac-key".utf8) + Data(passphrase!.utf8)))
            } else {
                plainPrivate = privateBlob
                macKey = Data(Insecure.SHA1.hash(
                    data: Data("putty-private-key-file-mac-key".utf8)))
            }
            let mac = hmac(
                key: macKey,
                message: ppkMACMessage(algorithm: algorithm, encryption: encryption,
                                       comment: comment, publicBlob: publicBlob,
                                       privateBlob: plainPrivate),
                hash: .sha1)
            if mac.hexString != macHex {
                if encrypted { throw OpenSSHKeyError.wrongPassphrase }
                throw OpenSSHKeyError.invalidKey("PPK MAC 校验失败，文件可能损坏")
            }
        } else if version == 3, !encrypted {
            plainPrivate = privateBlob
            let mac = hmac(
                key: Data(),
                message: ppkMACMessage(algorithm: algorithm, encryption: encryption,
                                       comment: comment, publicBlob: publicBlob,
                                       privateBlob: plainPrivate),
                hash: .sha256)
            if mac.hexString != macHex {
                throw OpenSSHKeyError.invalidKey("PPK MAC 校验失败，文件可能损坏")
            }
        } else {
            throw OpenSSHKeyError.unsupportedFormat("PPK 版本 \(version)（只支持 v2 / v3）")
        }

        var publicReader = SSHReader(data: publicBlob)
        let publicAlgorithm = try publicReader.readString()
        guard publicAlgorithm == algorithm else {
            throw OpenSSHKeyError.invalidKey("PPK 算法字段不一致")
        }
        var privateReader = SSHReader(data: plainPrivate)
        let material: KeyMaterial
        switch algorithm {
        case "ssh-rsa":
            let e = try publicReader.readData()
            let n = try publicReader.readData()
            let d = try privateReader.readData()
            let p = try privateReader.readData()
            let q = try privateReader.readData()
            let iqmp = try privateReader.readData()
            material = .rsa(n: magnitude(n), e: magnitude(e), d: magnitude(d),
                            iqmp: magnitude(iqmp), p: magnitude(p), q: magnitude(q))
        case "ssh-ed25519":
            let publicKey = try publicReader.readData()
            let blob = try privateReader.readData()
            // PuTTY 实际写的是 string 包 32 字节种子；规范文本写 mpint，
            // 两种拆法都兼容，最后用公钥一致性把关。
            let seed: Data
            if blob.count >= 32 {
                seed = Data(blob.suffix(32))
            } else {
                seed = blob.leftPadded(to: 32)
            }
            guard let derived = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed),
                  derived.publicKey.rawRepresentation == publicKey else {
                throw OpenSSHKeyError.invalidKey("PPK ed25519 私钥与公钥对不上")
            }
            material = .ed25519(seed: seed)
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            let curve = String(algorithm.dropFirst("ecdsa-sha2-".count))
            _ = try publicReader.readString()
            _ = try publicReader.readData()
            let scalar = try privateReader.readData()
            material = .ecdsa(curve: curve,
                              scalar: try validatedECDSAScalar(curve: curve, scalar: scalar))
        default:
            throw OpenSSHKeyError.unsupportedFormat(
                "PPK 算法 \(algorithm)（只支持 RSA / ECDSA / ed25519）")
        }
        return ParsedKey(material: material, format: "PPK v\(version)",
                         wasEncrypted: encrypted, comment: comment)
    }

    private static func ppkMACMessage(algorithm: String, encryption: String,
                                      comment: String, publicBlob: Data,
                                      privateBlob: Data) -> Data {
        sshString(Data(algorithm.utf8)) + sshString(Data(encryption.utf8))
            + sshString(Data(comment.utf8)) + sshString(publicBlob)
            + sshString(privateBlob)
    }
}

// MARK: - 规范化编码（未加密 openssh-key-v1 PEM）

extension OpenSSHKeyParser {

    private static func encodeOpenSSHPEM(material: KeyMaterial, comment: String) throws -> String {
        let publicBlob = try publicKeyBlob(material: material)
        var block = Data()
        let check: UInt32 = 0x5A5A_5A5A
        block += uint32Data(check) + uint32Data(check)
        switch material {
        case .ed25519(let seed):
            let publicKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
                .publicKey.rawRepresentation
            block += sshString(Data("ssh-ed25519".utf8))
            block += sshString(publicKey)
            block += sshString(seed + publicKey)
        case .ecdsa(let curve, let scalar):
            var reader = SSHReader(data: publicBlob)
            _ = try reader.readString()
            _ = try reader.readString()
            let publicPoint = try reader.readData()
            block += sshString(Data("ecdsa-sha2-\(curve)".utf8))
            block += sshString(Data(curve.utf8))
            block += sshString(publicPoint)
            block += sshMPInt(scalar)
        case .rsa(let n, let e, let d, let iqmp, let p, let q):
            block += sshString(Data("ssh-rsa".utf8))
            block += sshMPInt(n) + sshMPInt(e) + sshMPInt(d)
            block += sshMPInt(iqmp) + sshMPInt(p) + sshMPInt(q)
        }
        block += sshString(Data(comment.utf8))
        let padding = (8 - (block.count % 8)) % 8
        if padding > 0 {
            block += Data((1...padding).map { UInt8($0) })
        }
        var body = Data("openssh-key-v1\0".utf8)
        body += sshString(Data("none".utf8))
        body += sshString(Data("none".utf8))
        body += sshString(Data())
        body += uint32Data(1)
        body += sshString(publicBlob)
        body += sshString(block)
        let base64 = body.base64EncodedString()
        var lines: [String] = []
        var start = base64.startIndex
        while start < base64.endIndex {
            let end = base64.index(start, offsetBy: 70, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[start..<end]))
            start = end
        }
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n"
            + lines.joined(separator: "\n")
            + "\n-----END OPENSSH PRIVATE KEY-----\n"
    }

    private static func publicKeyBlob(material: KeyMaterial) throws -> Data {
        switch material {
        case .ed25519(let seed):
            let publicKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
                .publicKey.rawRepresentation
            return sshString(Data("ssh-ed25519".utf8)) + sshString(publicKey)
        case .ecdsa(let curve, let scalar):
            let size = curveSize(curve)
            let magnitudeScalar = magnitude(scalar)
            guard magnitudeScalar.count <= size,
                  magnitudeScalar.contains(where: { $0 != 0 }) else {
                throw OpenSSHKeyError.invalidKey("ECDSA 标量长度不合法")
            }
            let raw = magnitudeScalar.leftPadded(to: size)
            let publicPoint: Data
            do {
                switch curve {
                case "nistp256":
                    publicPoint = try P256.Signing.PrivateKey(rawRepresentation: raw)
                        .publicKey.x963Representation
                case "nistp384":
                    publicPoint = try P384.Signing.PrivateKey(rawRepresentation: raw)
                        .publicKey.x963Representation
                default:
                    publicPoint = try P521.Signing.PrivateKey(rawRepresentation: raw)
                        .publicKey.x963Representation
                }
            } catch {
                throw OpenSSHKeyError.invalidKey("ECDSA 标量不合法")
            }
            return sshString(Data("ecdsa-sha2-\(curve)".utf8))
                + sshString(Data(curve.utf8)) + sshString(publicPoint)
        case .rsa(let n, let e, _, _, _, _):
            return sshString(Data("ssh-rsa".utf8)) + sshMPInt(e) + sshMPInt(n)
        }
    }

    // MARK: SSH 线格式小工具

    private static func uint32Data(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24), UInt8((value >> 16) & 0xFF),
              UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    private static func sshString(_ data: Data) -> Data {
        uint32Data(UInt32(data.count)) + data
    }

    private static func sshMPInt(_ magnitude: Data) -> Data {
        var value = Data(magnitude.drop(while: { $0 == 0 }))
        if value.isEmpty { return sshString(Data()) }
        if let first = value.first, first & 0x80 != 0 {
            value = Data([0]) + value
        }
        return sshString(value)
    }

    /// M02：ECDSA 标量校验——去前导零后不得超过曲线长度、不得为零；
    /// 超长直接报错，绝不截断成另一把钥匙。
    private static func validatedECDSAScalar(curve: String, scalar: Data) throws -> Data {
        let value = magnitude(scalar)
        guard value.count <= curveSize(curve),
              value.contains(where: { $0 != 0 }) else {
            throw OpenSSHKeyError.invalidKey(
                "ECDSA 标量长度不合法（\(curve) 应不超过 \(curveSize(curve)) 字节）")
        }
        return value
    }

    /// 去掉 mpint / DER INTEGER 的前导零，留量级。
    private static func magnitude(_ data: Data) -> Data {
        let stripped = Data(data.drop(while: { $0 == 0 }))
        return stripped.isEmpty ? Data([0]) : stripped
    }
}

// MARK: - SSH 线格式读数

private struct SSHReader {
    let bytes: [UInt8]
    var offset: Int = 0

    init(data: Data) { bytes = [UInt8](data) }

    mutating func readUInt32() throws -> UInt32 {
        guard offset + 4 <= bytes.count else {
            throw OpenSSHKeyError.invalidKey("数据截断")
        }
        let value = (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
        offset += 4
        return value
    }

    mutating func readData() throws -> Data {
        let length = Int(try readUInt32())
        guard length >= 0, offset + length <= bytes.count else {
            throw OpenSSHKeyError.invalidKey("长度字段超出数据")
        }
        let result = Data(bytes[offset..<(offset + length)])
        offset += length
        return result
    }

    mutating func readString() throws -> String {
        String(decoding: try readData(), as: UTF8.self)
    }

    mutating func readRaw(count: Int) throws -> Data {
        guard offset + count <= bytes.count else {
            throw OpenSSHKeyError.invalidKey("数据截断")
        }
        let result = Data(bytes[offset..<(offset + count)])
        offset += count
        return result
    }
}

// MARK: - DER 读数

private struct DERReader {
    let bytes: [UInt8]
    var offset: Int = 0

    init(data: Data) { bytes = [UInt8](data) }

    mutating func readTLV() throws -> (tag: UInt8, content: Data) {
        guard offset < bytes.count else {
            throw OpenSSHKeyError.invalidKey("DER 截断")
        }
        let tag = bytes[offset]
        offset += 1
        guard tag & 0x1F != 0x1F else {
            throw OpenSSHKeyError.invalidKey("DER 多字节 tag 不支持")
        }
        guard offset < bytes.count else {
            throw OpenSSHKeyError.invalidKey("DER 截断")
        }
        var length = Int(bytes[offset])
        offset += 1
        if length & 0x80 != 0 {
            let lengthBytes = length & 0x7F
            guard lengthBytes > 0, lengthBytes <= 4, offset + lengthBytes <= bytes.count else {
                throw OpenSSHKeyError.invalidKey("DER 长度损坏")
            }
            length = 0
            for _ in 0..<lengthBytes {
                length = (length << 8) | Int(bytes[offset])
                offset += 1
            }
        }
        guard offset + length <= bytes.count else {
            throw OpenSSHKeyError.invalidKey("DER 长度超出数据")
        }
        let content = Data(bytes[offset..<(offset + length)])
        offset += length
        return (tag, content)
    }

    var isAtEnd: Bool { offset >= bytes.count }
}

extension OpenSSHKeyParser {

    private static func derChildren(_ content: Data) throws -> [(tag: UInt8, content: Data)] {
        var reader = DERReader(data: content)
        var children: [(tag: UInt8, content: Data)] = []
        while !reader.isAtEnd {
            children.append(try reader.readTLV())
        }
        return children
    }

    private static func oidString(_ content: Data) throws -> String {
        // H02：OID 内容限长、每个 arc 累加前查溢出、末尾未终止的
        // arc（continuation bit 未清）判损坏，防恶意 DER 整数溢出崩溃。
        guard !content.isEmpty, content.count <= 128 else {
            throw OpenSSHKeyError.invalidKey("OID 长度不合法")
        }
        let first = content[content.startIndex]
        var parts: [Int]
        if first < 80 {
            parts = [Int(first) / 40, Int(first) % 40]
        } else {
            parts = [2, Int(first) - 80]
        }
        var value = 0
        var arcBytes = 0
        for byte in content.dropFirst() {
            if arcBytes == 0, byte == 0x80 {
                throw OpenSSHKeyError.invalidKey("OID arc 非最短编码")
            }
            guard value <= (Int.max - 0x7F) / 128 else {
                throw OpenSSHKeyError.invalidKey("OID arc 数值溢出")
            }
            value = (value << 7) | Int(byte & 0x7F)
            arcBytes += 1
            if byte & 0x80 == 0 {
                parts.append(value)
                value = 0
                arcBytes = 0
            }
        }
        guard arcBytes == 0 else {
            throw OpenSSHKeyError.invalidKey("OID arc 未终止")
        }
        return parts.map(String.init).joined(separator: ".")
    }

    /// H02：DER INTEGER 限长防溢出——只接受非负、≤8 字节、值不超
    /// Int.max 的编码；空/负数/超长直接判损坏，不做截断。
    private static func derInteger(_ content: Data) throws -> Int {
        guard !content.isEmpty, content.count <= 8 else {
            throw OpenSSHKeyError.invalidKey("DER INTEGER 长度不合法：\(content.count)")
        }
        guard let first = content.first, first & 0x80 == 0 else {
            throw OpenSSHKeyError.invalidKey("DER INTEGER 为负数")
        }
        var value: UInt64 = 0
        for byte in content {
            value = (value << 8) | UInt64(byte)
        }
        guard value <= UInt64(Int.max) else {
            throw OpenSSHKeyError.invalidKey("DER INTEGER 数值溢出")
        }
        return Int(value)
    }
}

// MARK: - Data 小工具

private extension Data {
    func trimmedWhitespace() -> Data {
        var start = startIndex
        var end = endIndex
        while start < end, self[start] == 0x20 || self[start] == 0x09
            || self[start] == 0x0A || self[start] == 0x0D {
            start = index(after: start)
        }
        while end > start {
            let previous = index(before: end)
            guard self[previous] == 0x20 || self[previous] == 0x09
                || self[previous] == 0x0A || self[previous] == 0x0D else { break }
            end = previous
        }
        return Data(self[start..<end])
    }

    func leftPadded(to length: Int) -> Data {
        guard count < length else { return self }
        return Data(count: length - count) + self
    }

    init?(hexString: String) {
        let cleaned = hexString.filter { !$0.isWhitespace }
        guard cleaned.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self = Data(bytes)
    }

    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - 哈希 / HMAC / PBKDF2 / scrypt

private enum HashKind {
    case sha1, sha256, sha384, sha512

    var blockSize: Int {
        switch self {
        case .sha1, .sha256: return 64
        case .sha384, .sha512: return 128
        }
    }

    func hash(_ data: Data) -> Data {
        switch self {
        case .sha1: return Data(Insecure.SHA1.hash(data: data))
        case .sha256: return Data(SHA256.hash(data: data))
        case .sha384: return Data(SHA384.hash(data: data))
        case .sha512: return Data(SHA512.hash(data: data))
        }
    }
}

extension OpenSSHKeyParser {

    private static func hmac(key: Data, message: Data, hash: HashKind) -> Data {
        var keyBlock = key
        if keyBlock.count > hash.blockSize {
            keyBlock = hash.hash(keyBlock)
        }
        if keyBlock.count < hash.blockSize {
            keyBlock += Data(count: hash.blockSize - keyBlock.count)
        }
        let innerPad = Data(keyBlock.map { $0 ^ 0x36 })
        let outerPad = Data(keyBlock.map { $0 ^ 0x5C })
        return hash.hash(outerPad + hash.hash(innerPad + message))
    }

    private static func pbkdf2(password: Data, salt: Data, iterations: Int,
                               keyLength: Int, hash: HashKind) -> Data {
        var derived = Data()
        var blockIndex: UInt32 = 1
        while derived.count < keyLength {
            var block = salt
            block += Data([UInt8(blockIndex >> 24), UInt8((blockIndex >> 16) & 0xFF),
                           UInt8((blockIndex >> 8) & 0xFF), UInt8(blockIndex & 0xFF)])
            var u = hmac(key: password, message: block, hash: hash)
            var result = u
            for _ in 1..<iterations {
                u = hmac(key: password, message: u, hash: hash)
                result = Data(zip(result, u).map { $0 ^ $1 })
            }
            derived += result
            blockIndex += 1
        }
        return Data(derived.prefix(keyLength))
    }

    private static func scrypt(password: Data, salt: Data, n: Int, r: Int, p: Int,
                               keyLength: Int) throws -> Data {
        // H04：上限收紧——内存 128·r·N ≤64MiB（OpenSSL 默认约 32MiB），
        // r/p 各 ≤16 且 128·r·p 的初始块也封顶防大分配。
        guard n > 1, (n & (n - 1)) == 0, r > 0, p > 0,
              n <= 262_144, r <= 16, p <= 16 else {
            throw OpenSSHKeyError.unsupportedFormat("scrypt 参数超出可接受范围（N=\(n) r=\(r) p=\(p)）")
        }
        guard 128 * r * n <= 67_108_864,
              128 * r * p <= 1_048_576 else {
            throw OpenSSHKeyError.unsupportedFormat("scrypt 参数超出可接受范围（N=\(n) r=\(r) p=\(p)）")
        }
        var buffer = pbkdf2(password: password, salt: salt, iterations: 1,
                            keyLength: p * 128 * r, hash: .sha256)
        for chunk in 0..<p {
            let start = chunk * 128 * r
            let mixed = scryptROMix(block: Data(buffer[start..<(start + 128 * r)]), n: n, r: r)
            buffer.replaceSubrange(start..<(start + 128 * r), with: mixed)
        }
        return pbkdf2(password: password, salt: buffer, iterations: 1,
                      keyLength: keyLength, hash: .sha256)
    }

    private static func scryptROMix(block: Data, n: Int, r: Int) -> Data {
        var x = [UInt32](repeating: 0, count: 32 * r)
        for i in 0..<(32 * r) {
            x[i] = UInt32(block[block.startIndex + i * 4])
                | (UInt32(block[block.startIndex + i * 4 + 1]) << 8)
                | (UInt32(block[block.startIndex + i * 4 + 2]) << 16)
                | (UInt32(block[block.startIndex + i * 4 + 3]) << 24)
        }
        var stored: [[UInt32]] = []
        stored.reserveCapacity(n)
        for _ in 0..<n {
            stored.append(x)
            x = scryptBlockMix(x, r: r)
        }
        for _ in 0..<n {
            let j = Int(x[(2 * r - 1) * 16] & UInt32(n - 1))
            for i in 0..<(32 * r) { x[i] ^= stored[j][i] }
            x = scryptBlockMix(x, r: r)
        }
        var result = Data(count: 128 * r)
        for i in 0..<(32 * r) {
            result[i * 4] = UInt8(x[i] & 0xFF)
            result[i * 4 + 1] = UInt8((x[i] >> 8) & 0xFF)
            result[i * 4 + 2] = UInt8((x[i] >> 16) & 0xFF)
            result[i * 4 + 3] = UInt8((x[i] >> 24) & 0xFF)
        }
        return result
    }

    private static func scryptBlockMix(_ input: [UInt32], r: Int) -> [UInt32] {
        var x = Array(input[((2 * r - 1) * 16)..<(2 * r * 16)])
        var y: [[UInt32]] = []
        for i in 0..<(2 * r) {
            for j in 0..<16 { x[j] ^= input[i * 16 + j] }
            x = salsa208(x)
            y.append(x)
        }
        var result: [UInt32] = []
        for i in stride(from: 0, to: 2 * r, by: 2) { result += y[i] }
        for i in stride(from: 1, to: 2 * r, by: 2) { result += y[i] }
        return result
    }

    private static func salsa208(_ input: [UInt32]) -> [UInt32] {
        var x = input
        func rotate(_ value: UInt32, _ amount: UInt32) -> UInt32 {
            (value << amount) | (value >> (32 - amount))
        }
        func quarterRound(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            x[b] ^= rotate(x[a] &+ x[d], 7)
            x[c] ^= rotate(x[b] &+ x[a], 9)
            x[d] ^= rotate(x[c] &+ x[b], 13)
            x[a] ^= rotate(x[d] &+ x[c], 18)
        }
        for _ in 0..<4 {
            // 列轮 + 行轮（Salsa20/8 = 4 次双轮）
            quarterRound(0, 4, 8, 12)
            quarterRound(5, 9, 13, 1)
            quarterRound(10, 14, 2, 6)
            quarterRound(15, 3, 7, 11)
            quarterRound(0, 1, 2, 3)
            quarterRound(5, 6, 7, 4)
            quarterRound(10, 11, 8, 9)
            quarterRound(15, 12, 13, 14)
        }
        return zip(x, input).map { $0 &+ $1 }
    }
}

// MARK: - 对称解密（CommonCrypto CBC / ECB，CTR 用 ECB 加密计数器实现）

private enum SymAlgorithm {
    case aes, des, tripleDES
}

extension OpenSSHKeyParser {

    /// CBC 解密（pkcs7Padding=false 时不去填充，OpenSSH/PPK 私钥段用）。
    private static func symDecrypt(algorithm: SymAlgorithm, key: Data, iv: Data,
                                   data: Data, pkcs7Padding: Bool) throws -> Data {
        #if canImport(CommonCrypto)
        let ccAlgorithm: CCAlgorithm
        switch algorithm {
        case .aes: ccAlgorithm = CCAlgorithm(kCCAlgorithmAES)
        case .des: ccAlgorithm = CCAlgorithm(kCCAlgorithmDES)
        case .tripleDES: ccAlgorithm = CCAlgorithm(kCCAlgorithm3DES)
        }
        let options: CCOptions = pkcs7Padding ? CCOptions(kCCOptionPKCS7Padding) : 0
        return try ccCrypt(operation: CCOperation(kCCDecrypt), algorithm: ccAlgorithm,
                           options: options, key: key, iv: iv, input: data)
        #else
        throw OpenSSHKeyError.unsupportedFormat("当前平台无 CommonCrypto")
        #endif
    }

    /// AES-CTR 解密：ECB 加密大端计数器生成密钥流再异或（与加密同路）。
    private static func aesCTRDecrypt(key: Data, iv: Data, data: Data) throws -> Data {
        guard iv.count == 16 else { throw OpenSSHKeyError.invalidKey("CTR IV 不是 16 字节") }
        var counters = Data()
        var counter = [UInt8](iv)
        let blockCount = (data.count + 15) / 16
        for _ in 0..<blockCount {
            counters += Data(counter)
            var position = 15
            while position >= 0 {
                counter[position] &+= 1
                if counter[position] != 0 { break }
                position -= 1
            }
        }
        #if canImport(CommonCrypto)
        let keystream = try ccCrypt(
            operation: CCOperation(kCCEncrypt), algorithm: CCAlgorithm(kCCAlgorithmAES),
            options: CCOptions(kCCOptionECBMode), key: key, iv: nil, input: counters)
        #else
        throw OpenSSHKeyError.unsupportedFormat("当前平台无 CommonCrypto")
        #endif
        return Data(zip(data, keystream).map { $0 ^ $1 })
    }

    #if canImport(CommonCrypto)
    private static func ccCrypt(operation: CCOperation, algorithm: CCAlgorithm,
                                options: CCOptions, key: Data, iv: Data?,
                                input: Data) throws -> Data {
        // H01：入口统一校验 key / IV / 输入长度——key 长度须与算法
        // 匹配，CBC 的 IV 须为块大小（AES 16 / DES·3DES 8），ECB 不
        // 带 IV；输入须为整块。不合规直接报错，不把短 IV 交给
        // CommonCrypto 越界读。
        let blockSize: Int
        let validKeyLengths: [Int]
        if algorithm == CCAlgorithm(kCCAlgorithmAES) {
            blockSize = 16
            validKeyLengths = [16, 24, 32]
        } else if algorithm == CCAlgorithm(kCCAlgorithm3DES) {
            blockSize = 8
            validKeyLengths = [24]
        } else if algorithm == CCAlgorithm(kCCAlgorithmDES) {
            blockSize = 8
            validKeyLengths = [8]
        } else {
            throw OpenSSHKeyError.unsupportedFormat("对称算法不受支持")
        }
        guard validKeyLengths.contains(key.count) else {
            throw OpenSSHKeyError.invalidKey("对称密钥长度不合法：\(key.count)")
        }
        if options & CCOptions(kCCOptionECBMode) != 0 {
            guard iv == nil || iv?.isEmpty == true else {
                throw OpenSSHKeyError.invalidKey("ECB 模式不应带 IV")
            }
        } else {
            guard iv?.count == blockSize else {
                throw OpenSSHKeyError.invalidKey(
                    "IV 长度不合法：\(iv?.count ?? 0)（应为 \(blockSize)）")
            }
        }
        guard !input.isEmpty, input.count % blockSize == 0 else {
            throw OpenSSHKeyError.invalidKey("密文长度不是块大小的整数倍")
        }
        var keyBytes = [UInt8](key)
        var ivBytes = iv.map { [UInt8]($0) } ?? []
        var inputBytes = [UInt8](input)
        var outputBytes = [UInt8](repeating: 0, count: input.count + 32)
        var moved = 0
        let status: CCCryptorStatus
        if iv != nil {
            status = CCCrypt(operation, algorithm, options,
                             &keyBytes, keyBytes.count,
                             &ivBytes,
                             &inputBytes, inputBytes.count,
                             &outputBytes, outputBytes.count, &moved)
        } else {
            status = CCCrypt(operation, algorithm, options,
                             &keyBytes, keyBytes.count,
                             nil,
                             &inputBytes, inputBytes.count,
                             &outputBytes, outputBytes.count, &moved)
        }
        guard status == CCCryptorStatus(kCCSuccess) else {
            throw OpenSSHKeyError.invalidKey("对称解密失败（CommonCrypto \(status)）")
        }
        return Data(outputBytes.prefix(moved))
    }
    #endif
}

// MARK: - Blowfish / bcrypt_pbkdf（OpenSSH 加密私钥）
//
// 算法按 OpenBSD bcrypt_pbkdf.c：密码与盐先 SHA512；bcrypt_hash 做
// EksBlowfish expandstate(sha2salt, sha2pass) 后 64 次
// expand0state(sha2salt)/expand0state(sha2pass)，再把魔数串
// "OxychromaticBlowfishSwatDynamite" 加密 64 次，输出小端。
// 外层 rounds 次：hsalt = SHA512(tmp)，tmp = bcrypt_hash，异或累积；
// 多块输出按 stride 交错。已用 Python 原型对 ssh-keygen 加密钥匙验证
// （校验值对上），Blowfish 本体对过标准测试向量。
// P-array / S-box 初值是圆周率十六进制小数位，下面整串即 π 的前 8336 位
// 十六进制小数（1042 个 32 位字），运行时解析，不手抄常量表。

private struct Blowfish {
    var pArray: [UInt32]
    var sBoxes: [[UInt32]]

    init() {
        let words = Blowfish.initialWords
        pArray = Array(words[0..<18])
        sBoxes = (0..<4).map { Array(words[(18 + $0 * 256)..<(18 + ($0 + 1) * 256)]) }
    }

    private static let initialWords: [UInt32] = {
        let piHex = "243f6a8885a308d313198a2e03707344a4093822299f31d0082efa98ec4e6c89452821e638d01377be5466cf34e90c6cc0ac29b7c97c50dd3f84d5b5b54709179216d5d98979fb1bd1310ba698dfb5ac2ffd72dbd01adfb7b8e1afed6a267e96ba7c9045f12c7f9924a19947b3916cf70801f2e2858efc16636920d871574e69a458fea3f4933d7e0d95748f728eb658718bcd5882154aee7b54a41dc25a59b59c30d5392af26013c5d1b023286085f0ca417918b8db38ef8e79dcb0603a180e6c9e0e8bb01e8a3ed71577c1bd314b2778af2fda55605c60e65525f3aa55ab945748986263e8144055ca396a2aab10b6b4cc5c341141e8cea15486af7c72e993b3ee1411636fbc2a2ba9c55d741831f6ce5c3e169b87931eafd6ba336c24cf5c7a325381289586773b8f48986b4bb9afc4bfe81b6628219361d809ccfb21a991487cac605dec8032ef845d5de98575b1dc262302eb651b8823893e81d396acc50f6d6ff383f442392e0b4482a484200469c8f04a9e1f9b5e21c66842f6e96c9a670c9c61abd388f06a51a0d2d8542f68960fa728ab5133a36eef0b6c137a3be4ba3bf0507efb2a98a1f1651d39af017666ca593e82430e888cee8619456f9fb47d84a5c33b8b5ebee06f75d885c12073401a449f56c16aa64ed3aa62363f77061bfedf72429b023d37d0d724d00a1248db0fead349f1c09b075372c980991b7b25d479d8f6e8def7e3" + "fe501ab6794c3b976ce0bd04c006bac1a94fb6409f60c45e5c9ec2196a246368fb6faf3e6c53b51339b2eb3b52ec6f6dfc511f9b30952ccc814544af5ebd09bee3d004de334afd660f2807192e4bb3c0cba85745c8740fd20b5f39b9d3fbdb5579c0bd1a60320ad6a100c6402c7279679f25fefb1fa3cc8ea5e9f8db3222f83c7516dffd616b152f501ec8ad0552ab323db5fafd23876053317b483e00df829e5c57bbca6f8ca01a87562edf1769dbd542a8f6287effc3ac6732c68c4f5573695b27b0bbca58c8e1ffa35db8f011a010fa3d98fd2183b84afcb56c2dd1d35b9a53e479b6f84565d28e49bc4bfb9790e1ddf2daa4cb7e3362fb1341cee4c6e8ef20cada36774c01d07e9efe2bf11fb495dbda4dae909198eaad8e716b93d5a0d08ed1d0afc725e08e3c5b2f8e7594b78ff6e2fbf2122b648888b812900df01c4fad5ea0688fc31cd1cff191b3a8c1ad2f2f2218be0e1777ea752dfe8b021fa1e5a0cc0fb56f74e818acf3d6ce89e299b4a84fe0fd13e0b77cc43b81d2ada8d9165fa2668095770593cc7314211a1477e6ad206577b5fa86c75442f5fb9d35cfebcdaf0c7b3e89a0d6411bd3ae1e7e4900250e2d2071b35e226800bb57b8e0af2464369bf009b91e5563911d59dfa6aa78c14389d95a537f207d5ba202e5b9c5832603766295cfa911c819684e734a41b3472dca7b14a94a1b5100529a532915d60f573fbc9bc6e42b60" + "a47681e6740008ba6fb5571be91ff296ec6b2a0dd915b6636521e7b9f9b6ff34052ec585566453b02d5da99f8fa108ba47996e85076a4b7a70e9b5b32944db75092ec4192623ad6ea6b049a7df7d9cee60b88fedb266ecaa8c71699a17ff5664526cc2b19ee1193602a575094c29a0591340e4183a3e3f54989a5b429d656b8fe4d699f73fd6a1d29c07efe830f54d2d38e6f0255dc14cdd20868470eb266382e9c6021ecc5e09686b3f3ebaefc93c9718146b6a70a1687f358452a0e286b79c5305aa5007373e07841c7fdeae5c8e7d44ec5716f2b8b03ada37f0500c0df01c1f040200b3ffae0cf51a3cb574b225837a58dc0921bdd19113f97ca92ff69432477322f547013ae5e58137c2dadcc8b576349af3dda7a94461460fd0030eecc8c73ea4751e41e238cd993bea0e2f3280bba1183eb3314e548b384f6db9086f420d03f60a04bf2cb8129024977c795679b072bcaf89afde9a771fd9930810b38bae12dccf3f2e5512721f2e6b7124501adde69f84cd877a5847187408da17bc9f9abce94b7d8cec7aec3adb851dfa63094366c464c3d2ef1c18473215d908dd433b3724c2ba1612a14d432a65c45150940002133ae4dd71dff89e10314e5581ac77d65f11199b043556f1d7a3c76b3c11183b5924a509f28fe6ed97f1fbfa9ebabf2c1e153c6e86e34570eae96fb1860e5e0a5a3e2ab3771fe71c4e3d06fa2965dcb999e71d0f803e89" + "d65266c8252e4cc9789c10b36ac6150eba94e2ea78a5fc3c531e0a2df4f2f74ea7361d2b3d1939260f19c279605223a708f71312b6ebadfe6eeac31f66e3bc4595a67bc883b17f37d1018cff28c332ddefbe6c5aa56558218568ab9802eecea50fdb2f953b2aef7dad5b6e2f841521b62829076170ecdd4775619f151013cca830eb61bd960334fe1eaa0363cfb5735c904c70a239d59e9e0bcbaade14eecc86bc60622ca79cab5cabb2f3846e648b1eaf19bdf0caa02369b9655abb5040685a323c2ab4b3319ee9d5c021b8f79b540b19875fa09995f7997e623d7da8f837889a97e32d7711ed935f166812810e358829c7e61fd696dedfa17858ba9957f584a51b2272639b83c3ff1ac24696cdb30aeb532e30548fd948e46dbc312858ebf2ef34c6ffeafe28ed61ee7c3c735d4a14d9e864b7e342105d14203e13e045eee2b6a3aaabeadb6c4f15facb4fd0c742f442ef6abbb5654f3b1d41cd2105d81e799e86854dc7e44b476a3d816250cf62a1f25b8d2646fc8883a0c1c7b6a37f1524c369cb749247848a0b5692b285095bbf00ad19489d1462b17423820e0058428d2a0c55f5ea1dadf43e233f70613372f0928d937e41d65fecf16c223bdb7cde3759cbee74604085f2a7ce77326ea607808419f8509ee8efd85561d99735a969a7aac50c06c25a04abfc800bcadc9e447a2ec3453484fdd567050e1e9ec9db73dbd3105588cd675fda79" + "e3674340c5c43465713e38d83d28f89ef16dff20153e21e78fb03d4ae6e39f2bdb83adf7e93d5a68948140f7f64c261c94692934411520f77602d4f7bcf46b2ed4a20068d40824713320f46a43b7d4b7500061af1e39f62e9724454614214f74bf8b88404d95fc1d96b591af70f4ddd366a02f45bfbc09ec03bd97857fac6dd031cb850496eb27b355fd3941da2547e6abca0a9a28507825530429f40a2c86dae9b66dfb68dc1462d7486900680ec0a427a18dee4f3ffea2e887ad8cb58ce0067af4d6b6aace1e7cd3375fecce78a399406b2a4220fe9e35d9f385b9ee39d7ab3b124e8b1dc9faf74b6d185626a36631eae397b23a6efa74dd5b43326841e7f7ca7820fbfb0af54ed8feb397454056acba48952755533a3a20838d87fe6ba9b7d096954b55a867bca1159a58cca9296399e1db33a62a4a563f3125f95ef47e1c9029317cfdf8e80204272f7080bb155c05282ce395c11548e4c66d2248c1133fc70f86dc07f9c9ee41041f0f404779a45d886e17325f51ebd59bc0d1f2bcc18f41113564257b7834602a9c60dff8e8a31f636c1b0e12b4c202e1329eaf664fd1cad181156b2395e0333e92e13b240b62eebeb92285b2a20ee6ba0d99de720c8c2da2f728d012784595b794fd647d0862e7ccf5f05449a36f877d48fac39dfd27f33e8d1e0a476341992eff743a6f6eabf4f8fd37a812dc60a1ebddf8991be14cdb6e6b0dc67b55106d" + "672c372765d43bdcd0e804f1290dc7cc00ffa3b5390f92690fed0b667b9ffbcedb7d9ca091cf0bd9155ea3bb132f88515bad247b9479bf763bd6eb37392eb3cc1159798026e297f42e312d6842ada7c66a2b3b12754ccc782ef11c6a124237b79251e706a1bbe64bfb63501a6b101811caedfa3d25bdd8e2e1c3c9444216590a121386d90cec6ed5abea2a64af674eda86a85fbebfe98864e4c3fe9dbc8057f0f7c08660787bf86003604dd1fd8346f6381fb07745ae04d736fccc83426b33f01eab71b08041873c005e5f77a057bebde8ae2455464299bf582e614e58f48ff2ddfda2f474ef388789bdc25366f9c3c8b38e74b475f25546fcd9b97aeb26618b1ddf84846a0e79915f95e2466e598e20b457708cd55591c902de4cb90bace1bb8205d011a862487574a99eb77f19b6e0a9dc09662d09a1c4324633e85a1f0209f0be8c4a99a0251d6efe101ab93d1d0ba5a4dfa186f20f2868f169dcb7da83573906fea1e2ce9b4fcd7f5250115e01a70683faa002b5c40de6d0279af88c27773f8641c3604c0661a806b5f0177a28c0f586e0006058aa30dc7d6211e69ed72338ea6353c2dd94c2c21634bbcbee5690bcb6deebfc7da1ce591d766f05e4094b7c018839720a3d7c927c2486e3725f724d9db91ac15bb4d39eb8fced54557808fca5b5d83d7cd34dad0fc41e50ef5eb161e6f8a28514d96c51133c6fd5c7e756e14ec4362abfceddc6" + "c837d79a323492638212670efa8e406000e03a39ce37d3faf5cfabc277375ac52d1b5cb0679e4fa33742d382274099bc9bbed5118e9dbf0f7315d62d1c7ec700c47bb78c1b6b21a19045b26eb1be6a366eb45748ab2fbc946e79c6a376d26549c2c8530ff8ee468dde7dd5730a1d4cd04dc62939bbdba9ba4650ac9526e8be5ee304a1fad5f06a2d519a63ef8ce29a86ee22c089c2b843242ef6a51e03aa9cf2d0a483c061ba9be96a4d8fe51550ba645bd62826a2f9a73a3ae14ba99586ef5562e9c72fefd3f752f7da3f046f6977fa0a5980e4a91587b086019b09e6ad3b3ee593e990fd5a9e34d7972cf0b7d9022b8b5196d5ac3a017da67dd1cf3ed67c7d2d281f9f25cfadf2b89b5ad6b4725a88f54ce029ac71e019a5e647b0acfded93fa9be8d3c48d283b57ccf8d5662979132e28785f0191ed756055f7960e44e3d35e8c15056dd488f46dba03a161250564f0bdc3eb9e153c9057a297271aeca93a072a1b3f6d9b1e6321f5f59c66fb26dcf3197533d928b155fdf5035634828aba3cbb28517711c20ad9f8abcc5167ccad925f4de817513830dc8e379d58629320f991ea7a90c2fb3e7bce5121ce64774fbe32a8b6e37ec3293d4648de53696413e680a2ae0810dd6db22469852dfd09072166b39a460a6445c0dd586cdecf1c20c8ae5bbef7dd1b588d40ccd2017f6bb4e3bbdda26a7e3a59ff453e350a44bcb4cdd572eacea8fa6484" + "bb8d6612aebf3c6f47d29be463542f5d9eaec2771bf64e6370740e0d8de75b1357f8721671af537d5d4040cb084eb4e2cc34d2466a0115af84e1b0042895983a1d06b89fb4ce6ea0486f3f3b823520ab82011a1d4b277227f8611560b1e7933fdcbb3a792b344525bda08839e151ce794b2f32c9b7a01fbac9e01cc87ebcc7d1f6cf0111c3a1e8aac71a908749d44fbd9ad0dadecbd50ada380339c32ac69136678df9317ce0b12b4ff79e59b743f5bb3af2d519ff27d9459cbf97222c15e6fc2a0f91fc719b941525fae59361ceb69cebc2a8645912baa8d1b6c1075ee3056a0c10d25065cb03a442e0ec6e0e1698db3b4c98a0be3278e9649f1f9532e0d392dfd3a0342b8971f21e1b0a74414ba3348cc5be7120c37632d8df359f8d9b992f2ee60b6f470fe3f11de54cda541edad891ce6279cfcd3e7e6f1618b166fd2c1d05848fd2c5f6fb2299f523f357a632762393a8353156cccd02acf081625a75ebb56e16369788d273ccde96629281b949d04c50901b71c65614e6c6c7bd327a140a45e1d006c3f27b9ac9aa53fd62a80f00bb25bfe235bdd2f671126905b2040222b6cbcf7ccd769c2b53113ec01640e3d338abbd602547adf0ba38209cf746ce7677afa1c52075606085cbfe4e8ae88dd87aaaf9b04cf9aa7e1948c25c02fb8a8c01c36ae4d6ebe1f990d4f869a65cdea03f09252dc208e69fb74e6132ce77e25b578fdfe33ac372e6"
        var words: [UInt32] = []
        words.reserveCapacity(1042)
        var value: UInt32 = 0
        var digits = 0
        for character in piHex {
            guard let digit = character.hexDigitValue else { continue }
            value = (value << 4) | UInt32(digit)
            digits += 1
            if digits == 8 {
                words.append(value)
                value = 0
                digits = 0
            }
        }
        return words
    }()

    mutating func encipher(_ left: inout UInt32, _ right: inout UInt32) {
        var l = left
        var r = right
        for i in 0..<16 {
            l ^= pArray[i]
            var f = sBoxes[0][Int(l >> 24)] &+ sBoxes[1][Int((l >> 16) & 0xFF)]
            f ^= sBoxes[2][Int((l >> 8) & 0xFF)]
            f = f &+ sBoxes[3][Int(l & 0xFF)]
            r ^= f
            swap(&l, &r)
        }
        swap(&l, &r)
        r ^= pArray[16]
        l ^= pArray[17]
        left = l
        right = r
    }

    /// EksBlowfish ExpandKey：salt 为空即 expand0state。
    mutating func expandKey(salt: [UInt8], key: [UInt8]) {
        var keyIndex = 0
        for i in 0..<18 {
            var word: UInt32 = 0
            for _ in 0..<4 {
                word = (word << 8) | UInt32(key[keyIndex])
                keyIndex = (keyIndex + 1) % key.count
            }
            pArray[i] ^= word
        }
        var saltIndex = 0
        func nextSaltWord() -> UInt32 {
            var word: UInt32 = 0
            for _ in 0..<4 {
                word = (word << 8) | UInt32(salt[saltIndex])
                saltIndex = (saltIndex + 1) % salt.count
            }
            return word
        }
        var l: UInt32 = 0
        var r: UInt32 = 0
        for i in stride(from: 0, to: 18, by: 2) {
            if !salt.isEmpty { l ^= nextSaltWord(); r ^= nextSaltWord() }
            encipher(&l, &r)
            pArray[i] = l
            pArray[i + 1] = r
        }
        for box in 0..<4 {
            for i in stride(from: 0, to: 256, by: 2) {
                if !salt.isEmpty { l ^= nextSaltWord(); r ^= nextSaltWord() }
                encipher(&l, &r)
                sBoxes[box][i] = l
                sBoxes[box][i + 1] = r
            }
        }
    }
}

extension OpenSSHKeyParser {

    private static func bcryptHash(sha2Pass: Data, sha2Salt: Data) -> Data {
        var blowfish = Blowfish()
        blowfish.expandKey(salt: [UInt8](sha2Salt), key: [UInt8](sha2Pass))
        for _ in 0..<64 {
            blowfish.expandKey(salt: [], key: [UInt8](sha2Salt))
            blowfish.expandKey(salt: [], key: [UInt8](sha2Pass))
        }
        let magic = [UInt8]("OxychromaticBlowfishSwatDynamite".utf8)
        var words: [UInt32] = []
        for i in 0..<8 {
            var word: UInt32 = UInt32(magic[i * 4]) << 24
            word |= UInt32(magic[i * 4 + 1]) << 16
            word |= UInt32(magic[i * 4 + 2]) << 8
            word |= UInt32(magic[i * 4 + 3])
            words.append(word)
        }
        for _ in 0..<64 {
            for i in stride(from: 0, to: 8, by: 2) {
                var left = words[i]
                var right = words[i + 1]
                blowfish.encipher(&left, &right)
                words[i] = left
                words[i + 1] = right
            }
        }
        var output = Data()
        for word in words {  // 小端输出（OpenBSD bcrypt_hash 的 copy out）
            output += Data([UInt8(word & 0xFF), UInt8((word >> 8) & 0xFF),
                            UInt8((word >> 16) & 0xFF), UInt8(word >> 24)])
        }
        return output
    }

    private static func bcryptPBKDF(password: Data, salt: Data,
                                    keyLength: Int, rounds: Int) -> Data {
        let sha2Pass = Data(SHA512.hash(data: password))
        let blockCount = (keyLength + 31) / 32
        var output = Data(count: keyLength)
        for block in 1...blockCount {
            var countSalt = salt
            countSalt += Data([UInt8(UInt32(block) >> 24),
                               UInt8((UInt32(block) >> 16) & 0xFF),
                               UInt8((UInt32(block) >> 8) & 0xFF),
                               UInt8(UInt32(block) & 0xFF)])
            var sha2Salt = Data(SHA512.hash(data: countSalt))
            var tmp = bcryptHash(sha2Pass: sha2Pass, sha2Salt: sha2Salt)
            var accumulated = tmp
            for _ in 1..<rounds {
                sha2Salt = Data(SHA512.hash(data: tmp))
                tmp = bcryptHash(sha2Pass: sha2Pass, sha2Salt: sha2Salt)
                accumulated = Data(zip(accumulated, tmp).map { $0 ^ $1 })
            }
            for i in 0..<32 {
                let position = i * blockCount + (block - 1)
                if position < keyLength {
                    output[position] = accumulated[accumulated.startIndex + i]
                }
            }
        }
        return output
    }
}

// MARK: - Blake2b / Argon2（PPK v3）
//
// Blake2b 无密钥版（Argon2 只用无密钥）；Argon2d/i/id，version 0x13，
// secret / associated data 为空（PuTTY 规范）。已用 Python 原型对
// Node crypto.argon2 三种类型逐字验证一致，Blake2b 对 hashlib 验证。

extension OpenSSHKeyParser {

    private static let blake2bIV: [UInt64] = [
        0x6A09_E667_F3BC_C908, 0xBB67_AE85_84CA_A73B,
        0x3C6E_F372_FE94_F82B, 0xA54F_F53A_5F1D_36F1,
        0x510E_527F_ADE6_82D1, 0x9B05_688C_2B3E_6C1F,
        0x1F83_D9AB_FB41_BD6B, 0x5BE0_CD19_137E_2179,
    ]
    private static let blake2bSigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
    ]

    private static func blake2b(data: Data, outputLength: Int) -> Data {
        var h = blake2bIV
        h[0] ^= 0x0101_0000 ^ UInt64(outputLength)
        let bytes = [UInt8](data)
        var blocks: [[UInt8]] = []
        if bytes.isEmpty {
            blocks = [[]]
        } else {
            var start = 0
            while start < bytes.count {
                blocks.append(Array(bytes[start..<min(start + 128, bytes.count)]))
                start += 128
            }
        }
        var counter: UInt64 = 0
        for (blockIndex, block) in blocks.enumerated() {
            let isLast = blockIndex == blocks.count - 1
            counter += UInt64(block.count)
            var padded = block + [UInt8](repeating: 0, count: 128 - block.count)
            var message: [UInt64] = []
            for i in 0..<16 {
                var word: UInt64 = 0
                for j in 0..<8 {
                    word |= UInt64(padded[i * 8 + j]) << UInt64(j * 8)
                }
                message.append(word)
            }
            padded = []
            var v = h + blake2bIV
            v[12] ^= counter
            if isLast { v[14] = ~v[14] }
            func g(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
                v[a] = v[a] &+ v[b] &+ x
                v[d] = rotateRight(v[d] ^ v[a], 32)
                v[c] = v[c] &+ v[d]
                v[b] = rotateRight(v[b] ^ v[c], 24)
                v[a] = v[a] &+ v[b] &+ y
                v[d] = rotateRight(v[d] ^ v[a], 16)
                v[c] = v[c] &+ v[d]
                v[b] = rotateRight(v[b] ^ v[c], 63)
            }
            for round in 0..<12 {
                let s = blake2bSigma[round]
                g(0, 4, 8, 12, message[s[0]], message[s[1]])
                g(1, 5, 9, 13, message[s[2]], message[s[3]])
                g(2, 6, 10, 14, message[s[4]], message[s[5]])
                g(3, 7, 11, 15, message[s[6]], message[s[7]])
                g(0, 5, 10, 15, message[s[8]], message[s[9]])
                g(1, 6, 11, 12, message[s[10]], message[s[11]])
                g(2, 7, 8, 13, message[s[12]], message[s[13]])
                g(3, 4, 9, 14, message[s[14]], message[s[15]])
            }
            message = []
            for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
        }
        var output = Data()
        for word in h {
            for i in 0..<8 { output.append(UInt8((word >> UInt64(i * 8)) & 0xFF)) }
        }
        return Data(output.prefix(outputLength))
    }

    /// Argon2 的变长哈希 H'。
    private static func blake2bLong(data: Data, outputLength: Int) -> Data {
        let lengthLE = Data([UInt8(outputLength & 0xFF),
                             UInt8((outputLength >> 8) & 0xFF),
                             UInt8((outputLength >> 16) & 0xFF),
                             UInt8((outputLength >> 24) & 0xFF)])
        if outputLength <= 64 {
            return blake2b(data: lengthLE + data, outputLength: outputLength)
        }
        var output = Data()
        var v = blake2b(data: lengthLE + data, outputLength: 64)
        output += v.prefix(32)
        var remaining = outputLength - 32
        while remaining > 64 {
            v = blake2b(data: v, outputLength: 64)
            output += v.prefix(32)
            remaining -= 32
        }
        output += blake2b(data: v, outputLength: remaining)
        return output
    }

    private static func rotateRight(_ value: UInt64, _ amount: UInt64) -> UInt64 {
        (value >> amount) | (value << (64 - amount))
    }

    // MARK: Argon2

    private static func argon2(password: Data, salt: Data, passes: Int,
                               memoryKiB: Int, parallelism: Int,
                               outputLength: Int, type: Int) throws -> Data {
        // H04：上限收紧——内存 ≤128MiB、passes ≤32、并行 ≤8，且
        // 内存×passes 总工作量封顶（PuTTY 默认 8MiB×13 远在限内）。
        guard passes >= 1, passes <= 32,
              memoryKiB >= 8, memoryKiB <= 131_072,
              parallelism >= 1, parallelism <= 8 else {
            throw OpenSSHKeyError.unsupportedFormat(
                "PPK Argon2 参数超出可接受范围（memory=\(memoryKiB)KiB passes=\(passes) parallelism=\(parallelism)）")
        }
        guard memoryKiB * passes <= 524_288 else {
            throw OpenSSHKeyError.unsupportedFormat(
                "PPK Argon2 参数超出可接受范围（memory=\(memoryKiB)KiB passes=\(passes) parallelism=\(parallelism)）")
        }
        func le32(_ value: Int) -> Data {
            Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
                  UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)])
        }
        var h0Input = Data()
        h0Input += le32(parallelism) + le32(outputLength) + le32(memoryKiB)
        h0Input += le32(passes) + le32(0x13) + le32(type)
        h0Input += le32(password.count) + password
        h0Input += le32(salt.count) + salt
        h0Input += le32(0) + le32(0)  // secret / associated data 为空
        let h0 = blake2b(data: h0Input, outputLength: 64)

        let segmentLength = max(2, memoryKiB / (parallelism * 4))
        let laneLength = segmentLength * 4
        var memory: [[[UInt64]]] = Array(
            repeating: Array(repeating: [UInt64](repeating: 0, count: 128), count: laneLength),
            count: parallelism)
        for lane in 0..<parallelism {
            for j in 0..<2 {
                let blockBytes = blake2bLong(data: h0 + le32(j) + le32(lane), outputLength: 1024)
                memory[lane][j] = (0..<128).map { i in
                    (0..<8).reduce(UInt64(0)) {
                        $0 | (UInt64(blockBytes[blockBytes.startIndex + i * 8 + $1]) << UInt64($1 * 8))
                    }
                }
            }
        }

        for pass in 0..<passes {
            for slice in 0..<4 {
                for lane in 0..<parallelism {
                    fillArgon2Segment(
                        memory: &memory, pass: pass, slice: slice, lane: lane,
                        segmentLength: segmentLength, laneLength: laneLength,
                        passes: passes, parallelism: parallelism, type: type)
                }
            }
        }
        var finalBlock = memory[0][laneLength - 1]
        for lane in 1..<parallelism {
            for i in 0..<128 { finalBlock[i] ^= memory[lane][laneLength - 1][i] }
        }
        var finalBytes = Data()
        for word in finalBlock {
            for i in 0..<8 { finalBytes.append(UInt8((word >> UInt64(i * 8)) & 0xFF)) }
        }
        return blake2bLong(data: finalBytes, outputLength: outputLength)
    }

    private static func fillArgon2Segment(
        memory: inout [[[UInt64]]], pass: Int, slice: Int, lane: Int,
        segmentLength: Int, laneLength: Int,
        passes: Int, parallelism: Int, type: Int
    ) {
        let dataIndependent = type == 1 || (type == 2 && pass == 0 && slice < 2)
        let startIndex = (pass == 0 && slice == 0) ? 2 : 0
        var inputBlock = [UInt64](repeating: 0, count: 128)
        var addressBlock = [UInt64](repeating: 0, count: 128)
        var addressCounter: UInt64 = 0
        if dataIndependent {
            inputBlock[0] = UInt64(pass)
            inputBlock[1] = UInt64(lane)
            inputBlock[2] = UInt64(slice)
            inputBlock[3] = UInt64(laneLength * parallelism)
            inputBlock[4] = UInt64(passes)
            inputBlock[5] = UInt64(type)
        }
        func nextAddresses() {
            addressCounter += 1
            inputBlock[6] = addressCounter
            let zero = [UInt64](repeating: 0, count: 128)
            addressBlock = argon2Compress(previous: zero,
                                          reference: argon2Compress(previous: zero, reference: inputBlock, old: nil),
                                          old: nil)
        }
        if dataIndependent, startIndex == 2 {
            nextAddresses()
        }
        for i in startIndex..<segmentLength {
            let current = slice * segmentLength + i
            let previous = current == 0 ? laneLength - 1 : current - 1
            let pseudoRandom: UInt64
            if dataIndependent {
                if i % 128 == 0 { nextAddresses() }
                pseudoRandom = addressBlock[i % 128]
            } else {
                pseudoRandom = memory[lane][previous][0]
            }
            var referenceLane = Int((pseudoRandom >> 32) % UInt64(parallelism))
            if pass == 0, slice == 0 { referenceLane = lane }
            let referenceAreaSize: Int
            if pass == 0 {
                if slice == 0 {
                    referenceAreaSize = i - 1
                } else if referenceLane == lane {
                    referenceAreaSize = slice * segmentLength + i - 1
                } else {
                    referenceAreaSize = slice * segmentLength + (i == 0 ? -1 : 0)
                }
            } else if referenceLane == lane {
                referenceAreaSize = laneLength - segmentLength + i - 1
            } else {
                referenceAreaSize = laneLength - segmentLength + (i == 0 ? -1 : 0)
            }
            var relative = pseudoRandom & 0xFFFF_FFFF
            relative = (relative * relative) >> 32
            relative = UInt64(referenceAreaSize - 1)
                - ((UInt64(referenceAreaSize) * relative) >> 32)
            let startPosition = pass != 0 ? (slice == 3 ? 0 : (slice + 1) * segmentLength) : 0
            let absolutePosition = (startPosition + Int(relative)) % laneLength
            let old = pass != 0 ? memory[lane][current] : nil
            memory[lane][current] = argon2Compress(
                previous: memory[lane][previous],
                reference: memory[referenceLane][absolutePosition],
                old: old)
        }
    }

    private static func argon2Compress(previous: [UInt64], reference: [UInt64],
                                       old: [UInt64]?) -> [UInt64] {
        var r = (0..<128).map { previous[$0] ^ reference[$0] }
        var z = r
        for row in 0..<8 {
            var values = Array(z[(row * 16)..<(row * 16 + 16)])
            argon2Round(&values)
            z.replaceSubrange((row * 16)..<(row * 16 + 16), with: values)
        }
        for column in 0..<8 {
            var positions: [Int] = []
            for row in 0..<8 {
                positions.append(row * 16 + column * 2)
                positions.append(row * 16 + column * 2 + 1)
            }
            var values = positions.map { z[$0] }
            argon2Round(&values)
            for (index, position) in positions.enumerated() {
                z[position] = values[index]
            }
        }
        for i in 0..<128 {
            r[i] = z[i] ^ r[i]
            if let old { r[i] ^= old[i] }
        }
        return r
    }

    private static func argon2Round(_ v: inout [UInt64]) {
        func fBlaMka(_ x: UInt64, _ y: UInt64) -> UInt64 {
            x &+ y &+ 2 &* (x & 0xFFFF_FFFF) &* (y & 0xFFFF_FFFF)
        }
        func g(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            v[a] = fBlaMka(v[a], v[b])
            v[d] = rotateRight(v[d] ^ v[a], 32)
            v[c] = fBlaMka(v[c], v[d])
            v[b] = rotateRight(v[b] ^ v[c], 24)
            v[a] = fBlaMka(v[a], v[b])
            v[d] = rotateRight(v[d] ^ v[a], 16)
            v[c] = fBlaMka(v[c], v[d])
            v[b] = rotateRight(v[b] ^ v[c], 63)
        }
        g(0, 4, 8, 12); g(1, 5, 9, 13); g(2, 6, 10, 14); g(3, 7, 11, 15)
        g(0, 5, 10, 15); g(1, 6, 11, 12); g(2, 7, 8, 13); g(3, 4, 9, 14)
    }
}
