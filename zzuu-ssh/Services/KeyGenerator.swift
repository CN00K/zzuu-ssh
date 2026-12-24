//  zzuu-ssh — F1：App 内生成 Ed25519 密钥 + 一键装公钥（v2 安全部分）
//
// 生成：CryptoKit Curve25519.Signing.PrivateKey（Ed25519）。
// 私钥存 Keychain（KeychainStore.saveGeneratedPrivateKeyPEM，按密钥 id 存，
// 与“按服务器 id 存的登录私钥”是两套 account，不冲突）；
// 密钥的元数据（名字、创建时间、指纹、装到过哪台服务器）只放 UserDefaults，
// 不含任何秘密，丢了也只是列表没了，Keychain 里的私钥本身不受影响。
//
// openssh-key-v1 编码格式对照 OpenSSHKeyParser.swift 的解析顺序写：
//   外层：magic "openssh-key-v1\0"（15 字节，无长度前缀）
//       + string "none"（cipher）+ string "none"（kdf）+ string ""（kdfoptions）
//       + uint32 nkeys=1 + string 公钥段 + string 私钥块
//   公钥段：string "ssh-ed25519" + string 32 字节公钥
//   私钥块：uint32 checkint ×2（相同随机数）
//       + string "ssh-ed25519" + string 32 字节公钥
//       + string 64 字节私钥（32 字节 seed + 32 字节公钥）
//       + string ""（注释，空）+ 填充字节 1,2,3… 直到块长为 8 的倍数
//   整个外层 base64 后按 70 字符换行，加 PEM 头尾。
// 生成后立即用 OpenSSHKeyParser.parse() 回读自检，编错了直接报失败，
// 绝不把编坏的私钥存进 Keychain。
// v3 CI 核对：① 回读自检只是自洽证明，还须在 macOS 上用 `ssh-keygen -y -f`
//   对生成的 PEM 验一把；② 填充长度、注释段、nkeys 的写法以 OpenSSH
//   官方格式为准再对一遍（见 generate() 里的注释标记）。
import CryptoKit
import Foundation

// MARK: - 错误（中文）

enum KeyGeneratorError: Error, LocalizedError {
    case encodingFailed(String)

    var errorDescription: String? {
        switch self {
        case .encodingFailed(let detail):
            return "密钥生成失败：\(detail)"
        }
    }
}

// MARK: - 安装结果

enum InstallOutcome: Equatable {
    /// 公钥已写进 authorized_keys。
    case installed
    /// authorized_keys 里本来就有这一行，没动。
    case alreadyInstalled
    /// 失败，附中文原因。
    case failed(String)
}

// MARK: - 生成的密钥（一份记录 + 私钥 PEM）

/// 元数据记录：Codable，只放 UserDefaults；私钥 PEM 另存 Keychain。
struct GeneratedKeyRecord: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var createdAt: Date
    /// "SHA256:..."，与 `ssh-keygen -l` 的指纹一致。
    var fingerprint: String
    /// "ssh-ed25519 <base64> zzuu-ssh"，可直接写进 authorized_keys。
    var publicKeyLine: String
    /// 装到过哪些服务器（存服务器 id，名字在展示时现查，删了服务器就显示“已删除的服务器”）。
    var installedServerIDs: [UUID]
}

/// 生成时一次产出的材料：记录 + 私钥 PEM（调用方负责把 PEM 存 Keychain）。
struct GeneratedKeyMaterial: Sendable {
    var record: GeneratedKeyRecord
    var privateKeyPEM: String
}

// MARK: - 生成器（纯函数，无状态）

enum KeyGenerator {

    /// 默认名 "zzuu-ssh-YYYYMMDD"。
    static func defaultName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        // (第 11 轮 N08) 固定 en_US_POSIX：跟随系统 locale 时非拉丁数字
        // locale 下会产出非 ASCII 数字的密钥名。
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return "zzuu-ssh-" + formatter.string(from: date)
    }

    /// 生成一对 Ed25519 密钥。name 为空时用默认名。
    /// 生成在调用方给的线程上跑（密钥生成本身很快；UI 层仍应在 Task.detached 里调，
    /// 见 GeneratedKeyStore.createKey）。
    static func generate(name: String?) throws -> GeneratedKeyMaterial {
        let privateKey = Curve25519.Signing.PrivateKey()
        let seed = privateKey.rawRepresentation  // 32 字节
        let publicKey = privateKey.publicKey.rawRepresentation  // 32 字节

        let pem = opensshPrivateKeyPEM(seed: seed, publicKey: publicKey)
        // 自检：自己编的必须能被自家解析器读回来，否则直接失败不存。
        guard parsesBack(pem) else {
            throw KeyGeneratorError.encodingFailed("编码自检未通过（v3 CI 须核对字节布局）")
        }

        let blob = sshPublicKeyBlob(publicKey: publicKey)
        let record = GeneratedKeyRecord(
            id: UUID(),
            name: name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? defaultName(),
            createdAt: Date(),
            fingerprint: fingerprint(of: blob),
            publicKeyLine: publicKeyLine(blob: blob),
            installedServerIDs: []
        )
        return GeneratedKeyMaterial(record: record, privateKeyPEM: pem)
    }

    /// 公钥行：`ssh-ed25519 <base64> zzuu-ssh`。
    static func publicKeyLine(blob: Data) -> String {
        "ssh-ed25519 \(blob.base64EncodedString()) zzuu-ssh"
    }

    /// OpenSSH SHA256 指纹：对公钥 blob 做 SHA256 再 base64（去尾部 `=`），
    /// 与 `ssh-keygen -l` 显示的 `SHA256:...` 一致。
    static func fingerprint(of blob: Data) -> String {
        let digest = SHA256.hash(data: blob)
        let base64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:" + base64
    }

    /// 公钥 blob（线格式）：string "ssh-ed25519" + string 32 字节公钥。
    /// 这也是指纹的输入、authorized_keys 里 base64 段解出来的内容。
    static func sshPublicKeyBlob(publicKey: Data) -> Data {
        sshString("ssh-ed25519") + sshData(publicKey)
    }

    // MARK: openssh-key-v1 编码（对照 OpenSSHKeyParser.swift）

    static func opensshPrivateKeyPEM(seed: Data, publicKey: Data) -> String {
        precondition(seed.count == 32 && publicKey.count == 32)

        // --- 私钥块 ---
        var block = Data()
        // v3 CI 核对点①：checkint 用随机数即可（解析只要求两个相等），
        // 但须确认 OpenSSH 官方是否要求非零——目前用全范围随机数。
        let check = UInt32.random(in: UInt32.min...UInt32.max)
        block.append(uint32BE(check))
        block.append(uint32BE(check))
        block.append(sshString("ssh-ed25519"))
        block.append(sshData(publicKey))
        block.append(sshData(seed + publicKey))  // 64 字节：seed + 公钥
        block.append(sshString(""))  // 注释：空
        // v3 CI 核对点②：填充。cipher 为 none 时块大小按 8 算，
        // 填充字节依次为 1,2,3…；须确认官方在注释为空时是否仍这样垫。
        var pad: UInt8 = 1
        while block.count % 8 != 0 {
            block.append(pad)
            pad += 1
        }

        // --- 外层 ---
        var outer = Data()
        outer.append(Data("openssh-key-v1\0".utf8))  // magic，15 字节，无长度前缀
        outer.append(sshString("none"))  // cipher
        outer.append(sshString("none"))  // kdf
        outer.append(sshString(""))      // kdfoptions：空串
        // v3 CI 核对点③：解析器在这里读一个 uint32（nkeys）再读公钥段；
        // 官方格式 nkeys=1，写 1。
        outer.append(uint32BE(1))
        outer.append(sshData(sshPublicKeyBlob(publicKey: publicKey)))
        outer.append(sshData(block))

        // PEM：base64 每 70 字符一行（OpenSSH 默认行宽）。
        let base64 = outer.base64EncodedString()
        var lines = ["-----BEGIN OPENSSH PRIVATE KEY-----"]
        var index = base64.startIndex
        while index < base64.endIndex {
            let end = base64.index(index, offsetBy: 70, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[index..<end]))
            index = end
        }
        lines.append("-----END OPENSSH PRIVATE KEY-----")
        return lines.joined(separator: "\n")
    }

    /// 自检：生成的 PEM 能不能被自家解析器读回。
    static func parsesBack(_ pem: String) -> Bool {
        (try? OpenSSHKeyParser.parse(pem)) != nil
    }

    // MARK: 一键安装

    /// 安装命令：幂等，先 grep 查 authorized_keys 里有没有这一行，有就跳过。
    /// 做好目录权限：mkdir -p ~/.ssh；chmod 700 ~/.ssh；
    /// touch authorized_keys；chmod 600 authorized_keys。
    /// 回显用固定标记，供 parseInstallResult 判断“已安装 / 本来就有”。
    /// 注意：整条命令以单条字符串交给 SSHConnectionManager.exec，
    /// 远端 shell 展开 `~`；公钥行用单引号包住（base64 与注释里没有单引号，
    /// shellSingleQuoted 仍做了转义兜底）。
    static func installCommand(publicKeyLine: String) -> String {
        let quoted = shellSingleQuoted(publicKeyLine)
        return "mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys && if grep -qxF \(quoted) ~/.ssh/authorized_keys; then echo ZUUU_SSH_KEY_ALREADY_PRESENT; else printf '%s\\n' \(quoted) >> ~/.ssh/authorized_keys && echo ZUUU_SSH_KEY_INSTALLED; fi"
    }

    /// 按 exec 的 (output, exitCode) 判安装结果。
    static func parseInstallResult(output: String, exitCode: Int) -> InstallOutcome {
        if output.contains("ZUUU_SSH_KEY_ALREADY_PRESENT") { return .alreadyInstalled }
        if output.contains("ZUUU_SSH_KEY_INSTALLED") { return .installed }
        if exitCode != 0 {
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(detail.isEmpty ? "命令退出码 \(exitCode)，无输出" : detail)
        }
        return .failed("未收到安装回显，输出：\(output.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    // MARK: 小工具

    private static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// string：uint32 大端长度 + 字节。
    private static func sshString(_ string: String) -> Data {
        sshData(Data(string.utf8))
    }

    private static func sshData(_ data: Data) -> Data {
        uint32BE(UInt32(data.count)) + data
    }

    private static func uint32BE(_ value: UInt32) -> Data {
        Data([
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ])
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - 生成密钥的仓库：元数据放 UserDefaults，私钥放 Keychain

/// @MainActor：只在主线程碰元数据数组；密钥生成与 Keychain 读写本身不在主线程做重活
///（生成在 Task.detached 里，exec 在 NIO 线程上，见 KeyManagementView）。
@MainActor
@Observable
final class GeneratedKeyStore {
    static let shared = GeneratedKeyStore()

    private static let storageKey = "zzuu-ssh.generatedKeys"

    /// 全部记录（未排序）；展示用 sortedKeys。
    var keys: [GeneratedKeyRecord] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([GeneratedKeyRecord].self, from: data) {
            self.keys = decoded
        }
    }

    /// 按创建时间倒序（新的在前）。
    var sortedKeys: [GeneratedKeyRecord] {
        keys.sorted { $0.createdAt > $1.createdAt }
    }

    /// 新建密钥：后台生成 → 私钥进 Keychain → 元数据落 UserDefaults。
    func createKey(named name: String?) async throws -> GeneratedKeyRecord {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        // 密钥生成放后台线程，主线程只做 UI（120Hz / 流畅规则）。
        let material = try await Task.detached {
            try KeyGenerator.generate(name: trimmed)
        }.value
        try KeychainStore.shared.saveGeneratedPrivateKeyPEM(material.privateKeyPEM, for: material.record.id)
        keys.append(material.record)
        // （第 10 轮 L01）元数据落盘失败就回滚：内存里撤掉记录、Keychain
        // 里删掉私钥并报错，不要留一把重启后找不到的孤儿私钥，
        // 也不要让用户以为密钥已建好。
        guard persist() else {
            keys.removeAll { $0.id == material.record.id }
            KeychainStore.shared.deleteGeneratedPrivateKey(for: material.record.id)
            throw KeyGeneratorError.encodingFailed("密钥记录保存失败，请重试")
        }
        return material.record
    }

    /// 该密钥的私钥 PEM（Keychain 里读）；读不到返回 nil（不抛错、不崩）。
    func privateKeyPEM(for record: GeneratedKeyRecord) -> String? {
        KeychainStore.shared.generatedPrivateKeyPEM(for: record.id)
    }

    func rename(_ record: GeneratedKeyRecord, to newName: String) {
        guard let index = keys.firstIndex(where: { $0.id == record.id }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        keys[index].name = trimmed
        persist()
    }

    /// 记下“已装到这台服务器”（安装成功 / 本来就有时都调）。
    func markInstalled(_ recordID: UUID, on serverID: UUID) {
        guard let index = keys.firstIndex(where: { $0.id == recordID }) else { return }
        if !keys[index].installedServerIDs.contains(serverID) {
            keys[index].installedServerIDs.append(serverID)
        }
        persist()
    }

    /// 删密钥：Keychain 里的私钥 + 元数据一起删。
    /// 注意：这不会把公钥从服务器的 authorized_keys 里撤掉，
    /// 仍需用户手动去服务器上删那一行（删除确认框里会写明）。
    /// 返回是否删净。私钥没删掉（第 6 轮 M3）就不动元数据——
    /// 元数据是找到这把私钥的唯一线索，先删元数据会让私钥成无主孤儿。
    @discardableResult
    func delete(_ record: GeneratedKeyRecord) -> Bool {
        guard KeychainStore.shared.deleteGeneratedPrivateKey(for: record.id) else {
            return false
        }
        keys.removeAll { $0.id == record.id }
        persist()
        return true
    }

    /// （第 10 轮 L01）编码失败直接返回 false、绝不写 UserDefaults：
    /// 旧写法把 try? 的 nil 传给 set(_:forKey:)，等于删掉已存的全部
    /// 密钥元数据。返回是否落盘成功，供 createKey 回滚判断。
    @discardableResult
    private func persist() -> Bool {
        guard let data = try? JSONEncoder().encode(keys) else { return false }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
        return true
    }
}
