//  zzuu-ssh — 把私钥文件内容解析成 NIOSSHPrivateKey

import Crypto
import Foundation
import NIOSSH

// MARK: - 错误（中文）

public enum OpenSSHKeyError: Error, LocalizedError {

    /// 格式认不出来。
    case unsupportedFormat(String)

    /// 加密私钥：v1 不支持，要用户先用 ssh-keygen -p 去掉口令。
    case encryptedKey

    /// RSA：swift-nio-ssh 没有 RSA 支持（BackingKey 只有 ed25519 / P256 / P384 / P521），
    /// 不是解析 bug，是库的硬限制。
    case rsaNotSupported

    /// SEC1（BEGIN EC PRIVATE KEY）：v1 不接，用户转成 OpenSSH 或 PKCS#8 格式再导。
    case sec1NotSupported

    /// 内容损坏 / 字段对不上。
    case invalidKey(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let detail):
            return "无法识别的私钥格式：\(detail)"
        case .encryptedKey:
            return "加密私钥暂不支持：请先用 ssh-keygen -p 去掉口令，再导入未加密的私钥"
        case .rsaNotSupported:
            return "v1 不支持 RSA 密钥：swift-nio-ssh 只支持 ed25519 与 ECDSA，请用 ed25519 或 ECDSA 密钥"
        case .sec1NotSupported:
            return "SEC1 格式（BEGIN EC PRIVATE KEY）暂不支持：请用 ssh-keygen -p -m PEM 或 -m PKCS8 转换后再导入"
        case .invalidKey(let detail):
            return "私钥损坏或不完整：\(detail)"
        }
    }
}

// MARK: - 解析器

/// 支持：
/// - 未加密 OpenSSH 格式（`BEGIN OPENSSH PRIVATE KEY`，openssh-key-v1，
///   cipher/kdf 均为 none；ed25519 与 ecdsa-sha2-nistp256/384/521）
/// - PKCS#8 PEM（`BEGIN PRIVATE KEY`；ed25519 走手工 DER 解析取 seed，
///   NIST 曲线走 swift-crypto 已核实的 `init(pemRepresentation:)`）
/// 一律拒绝：加密私钥、RSA、SEC1（`BEGIN EC PRIVATE KEY`）。
/// 密钥类型在解析时就按名字判断，RSA 在两种格式里都会被拦下并报清楚，
/// 不会静默失败、也不会把 RSA 字节硬塞给 ed25519 / ECDSA 的构造器。
public enum OpenSSHKeyParser {

    public static func parse(_ pem: String) throws -> NIOSSHPrivateKey {
        let trimmed = pem.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("BEGIN OPENSSH PRIVATE KEY") {
            return try parseOpenSSHPrivateKey(trimmed)
        }
        if trimmed.contains("BEGIN PRIVATE KEY") {
            return try parsePKCS8PrivateKey(trimmed)
        }
        if trimmed.contains("BEGIN RSA PRIVATE KEY")
            || trimmed.contains("BEGIN ENCRYPTED PRIVATE KEY") {
            // ENCRYPTED PRIVATE KEY 在没有口令的情况下本来也解不开；
            // 这里先按最常见的 RSA 情况报，见下。
            if trimmed.contains("BEGIN RSA PRIVATE KEY") { throw OpenSSHKeyError.rsaNotSupported }
            throw OpenSSHKeyError.encryptedKey
        }
        if trimmed.contains("BEGIN EC PRIVATE KEY") {
            throw OpenSSHKeyError.sec1NotSupported
        }
        throw OpenSSHKeyError.unsupportedFormat("仅支持未加密的 OpenSSH 格式与 PKCS#8 PEM")
    }

    // MARK: OpenSSH 格式（openssh-key-v1）

    private static func parseOpenSSHPrivateKey(_ pem: String) throws -> NIOSSHPrivateKey {
        guard let der = base64Body(of: pem, beginMarker: "BEGIN OPENSSH PRIVATE KEY") else {
            throw OpenSSHKeyError.invalidKey("base64 解码失败")
        }
        var reader = SSHReader(data: der)
        // 魔数 "openssh-key-v1\0"
        guard let magic = reader.readRaw(count: 15),
              magic == Data("openssh-key-v1\0".utf8) else {
            throw OpenSSHKeyError.invalidKey("不是 openssh-key-v1 格式")
        }
        guard let cipherName = reader.readString(),
              let kdfName = reader.readString(),
              reader.readData() != nil else {  // kdfoptions
            throw OpenSSHKeyError.invalidKey("头部不完整")
        }
        guard cipherName == "none", kdfName == "none" else {
            throw OpenSSHKeyError.encryptedKey
        }
        guard reader.readUInt32() != nil,           // ncheck（跳过）
              reader.readData() != nil,              // 公钥部分（跳过）
              let privateBlock = reader.readData() else {
            throw OpenSSHKeyError.invalidKey("私钥段缺失")
        }

        var block = SSHReader(data: privateBlock)
        guard let check1 = block.readUInt32(),
              let check2 = block.readUInt32(), check1 == check2 else {
            throw OpenSSHKeyError.invalidKey("校验值不一致")
        }
        guard let keyType = block.readString() else {
            throw OpenSSHKeyError.invalidKey("缺密钥类型")
        }

        switch keyType {
        case "ssh-ed25519":
            guard block.readData() != nil,  // 公钥（32 字节，构造私钥时不需要）
                  let privateKey = block.readData(), privateKey.count >= 32 else {
                throw OpenSSHKeyError.invalidKey("ed25519 私钥段不完整")
            }
            // 私钥段是 64 字节：32 字节 seed + 32 字节公钥，取前 32 字节做 seed。
            let seed = Data(privateKey.prefix(32))
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            return NIOSSHPrivateKey(ed25519Key: key)

        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard block.readString() != nil,  // 曲线名（与 keyType 对得上即可）
                  block.readData() != nil,    // 公钥点（构造私钥时不需要）
                  let privateScalar = block.readData() else {
                throw OpenSSHKeyError.invalidKey("\(keyType) 私钥段不完整")
            }
            return try ecdsaPrivateKey(keyType: keyType, mpint: privateScalar)

        case "ssh-rsa":
            throw OpenSSHKeyError.rsaNotSupported

        default:
            throw OpenSSHKeyError.unsupportedFormat("不支持的密钥类型：\(keyType)")
        }
    }

    /// ECDSA：mpint 是大端整数，可能带一个前导 0x00（防符号位），取最后 N 字节做标量。
    /// 构造器标签说明：`ed25519Key:` 已在 Citadel 文档里核实；
    /// `p256Key:` / `p384Key:` / `p521Key:` 与之同构，取自任务给定的已核实 API 事实，
    /// 本次没有在上游源码里逐项看到，CI 编译时是第一批要核对的点。
    private static func ecdsaPrivateKey(keyType: String, mpint: Data) throws -> NIOSSHPrivateKey {
        switch keyType {
        case "ecdsa-sha2-nistp256":
            guard mpint.count >= 32 else { throw OpenSSHKeyError.invalidKey("P-256 标量太短") }
            let key = try P256.Signing.PrivateKey(rawRepresentation: Data(mpint.suffix(32)))
            return NIOSSHPrivateKey(p256Key: key)
        case "ecdsa-sha2-nistp384":
            guard mpint.count >= 48 else { throw OpenSSHKeyError.invalidKey("P-384 标量太短") }
            let key = try P384.Signing.PrivateKey(rawRepresentation: Data(mpint.suffix(48)))
            return NIOSSHPrivateKey(p384Key: key)
        case "ecdsa-sha2-nistp521":
            guard mpint.count >= 66 else { throw OpenSSHKeyError.invalidKey("P-521 标量太短") }
            let key = try P521.Signing.PrivateKey(rawRepresentation: Data(mpint.suffix(66)))
            return NIOSSHPrivateKey(p521Key: key)
        default:
            throw OpenSSHKeyError.unsupportedFormat("不支持的密钥类型：\(keyType)")
        }
    }

    // MARK: PKCS#8 PEM（BEGIN PRIVATE KEY）

    private static func parsePKCS8PrivateKey(_ pem: String) throws -> NIOSSHPrivateKey {
        guard let der = base64Body(of: pem, beginMarker: "BEGIN PRIVATE KEY") else {
            throw OpenSSHKeyError.invalidKey("base64 解码失败")
        }
        // PrivateKeyInfo ::= SEQUENCE { INTEGER 0, SEQUENCE { OID, ... }, OCTET STRING }
        var outer = DERReader(data: der)
        guard let seq = outer.readTLV(), seq.tag == 0x30 else {
            throw OpenSSHKeyError.invalidKey("不是 DER SEQUENCE")
        }
        var inner = DERReader(data: seq.content)
        guard let version = inner.readTLV(), version.tag == 0x02 else {
            throw OpenSSHKeyError.invalidKey("缺版本号")
        }
        guard let algorithm = inner.readTLV(), algorithm.tag == 0x30 else {
            throw OpenSSHKeyError.invalidKey("缺算法标识")
        }
        var algReader = DERReader(data: algorithm.content)
        guard let oid = algReader.readTLV(), oid.tag == 0x06 else {
            throw OpenSSHKeyError.invalidKey("缺算法 OID")
        }
        guard let privateKeyOctets = inner.readTLV(), privateKeyOctets.tag == 0x04 else {
            throw OpenSSHKeyError.invalidKey("缺私钥 OCTET STRING")
        }

        switch oid.content {
        case Data([0x2B, 0x65, 0x70]):  // 1.3.101.112 ed25519
            // RFC 8410：OCTET STRING 里包着一个 OCTET STRING（32 字节 seed）。
            // Curve25519 只有 rawRepresentation（没有 pemRepresentation，
            // 已核实），所以这里手工把 seed 抠出来。
            var keyReader = DERReader(data: privateKeyOctets.content)
            guard let seedTLV = keyReader.readTLV(), seedTLV.tag == 0x04,
                  seedTLV.content.count == 32 else {
                throw OpenSSHKeyError.invalidKey("ed25519 seed 不是 32 字节")
            }
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seedTLV.content)
            return NIOSSHPrivateKey(ed25519Key: key)

        case Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]):  // 1.2.840.10045.2.1 ecPublicKey
            // 参数是曲线 OID；NIST 曲线直接用 swift-crypto 已核实的
            // init(pemRepresentation:) 读整段 PEM，不用手工拆标量。
            guard let curve = algReader.readTLV(), curve.tag == 0x06 else {
                throw OpenSSHKeyError.invalidKey("缺曲线 OID")
            }
            switch curve.content {
            case Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]):  // P-256
                return NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(pemRepresentation: pem))
            case Data([0x2B, 0x81, 0x04, 0x00, 0x22]):  // P-384
                return NIOSSHPrivateKey(p384Key: try P384.Signing.PrivateKey(pemRepresentation: pem))
            case Data([0x2B, 0x81, 0x04, 0x00, 0x23]):  // P-521
                return NIOSSHPrivateKey(p521Key: try P521.Signing.PrivateKey(pemRepresentation: pem))
            default:
                throw OpenSSHKeyError.unsupportedFormat("不支持的椭圆曲线")
            }

        case Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]):  // 1.2.840.113549.1.1.1 rsaEncryption
            throw OpenSSHKeyError.rsaNotSupported

        default:
            throw OpenSSHKeyError.unsupportedFormat("不支持的算法 OID")
        }
    }

    // MARK: 小工具

    /// 取 PEM 里 header / footer 之间的 base64 解出来。
    private static func base64Body(of pem: String, beginMarker: String) -> Data? {
        let lines = pem.components(separatedBy: .newlines)
        var collecting = false
        var base64 = ""
        for line in lines {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.contains(beginMarker) {
                collecting = true
                continue
            }
            if line.hasPrefix("-----END") {
                break
            }
            if collecting, !line.isEmpty {
                base64 += line
            }
        }
        guard !base64.isEmpty else { return nil }
        return Data(base64Encoded: base64, options: .ignoreUnknownCharacters)
    }
}

// MARK: - SSH 线格式读数（openssh-key-v1）

/// 读 openssh-key-v1：string（uint32 长度 + 字节）与 uint32。
private struct SSHReader {
    let data: Data
    var offset: Int = 0

    mutating func readUInt32() -> UInt32? {
        guard offset + 4 <= data.count else { return nil }
        let b0 = UInt32(data[data.startIndex + offset])
        let b1 = UInt32(data[data.startIndex + offset + 1])
        let b2 = UInt32(data[data.startIndex + offset + 2])
        let b3 = UInt32(data[data.startIndex + offset + 3])
        offset += 4
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    mutating func readData() -> Data? {
        guard let length = readUInt32(), offset + Int(length) <= data.count else { return nil }
        let result = data.subdata(in: offset..<(offset + Int(length)))
        offset += Int(length)
        return result
    }

    mutating func readString() -> String? {
        guard let bytes = readData() else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    mutating func readRaw(count: Int) -> Data? {
        guard offset + count <= data.count else { return nil }
        let result = data.subdata(in: offset..<(offset + count))
        offset += count
        return result
    }
}

// MARK: - DER 读数（PKCS#8）

/// 最小 DER 解析器：只读 tag / length / value 三段（支持短长度与长长度），
/// 够拆 PrivateKeyInfo 的三层结构，不做完整 ASN.1 校验。
private struct DERReader {
    let data: Data
    var offset: Int = 0

    /// 返回 (tag, content)。tag 只处理单字节（这里的结构里全是单字节 tag）。
    mutating func readTLV() -> (tag: UInt8, content: Data)? {
        guard offset < data.count else { return nil }
        let tag = data[data.startIndex + offset]
        offset += 1
        guard offset < data.count else { return nil }
        var length = Int(data[data.startIndex + offset])
        offset += 1
        if length & 0x80 != 0 {
            let lengthBytes = length & 0x7F
            guard lengthBytes > 0, lengthBytes <= 4, offset + lengthBytes <= data.count else { return nil }
            length = 0
            for _ in 0..<lengthBytes {
                length = (length << 8) | Int(data[data.startIndex + offset])
                offset += 1
            }
        }
        guard offset + length <= data.count else { return nil }
        let content = data.subdata(in: offset..<(offset + length))
        offset += length
        return (tag, content)
    }
}
