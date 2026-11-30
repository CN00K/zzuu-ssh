//  zzuu-ssh — 服务器导入导出（v2）：明文 JSON 备份恢复
//
//  导出内容：全部服务器条目 + 分组 + 颜色标签 + 收藏。
//  明确不含：密码、私钥（它们只活在 Keychain 里，绝不进导出文件）。
//  这一点导出前在界面上告诉用户（ServerListView 的导出菜单里写明），
//  恢复后需要重新输入密码 / 私钥。
//  导入去重：同 host + port + username（host 不区分大小写）算重复，跳过
//  并告诉用户跳过几条（见 ServerStore.importDTOs）。
//  加密版见 EncryptedBackupService：先由这里生成明文 JSON，再加密。

import Foundation
import UniformTypeIdentifiers
import SwiftUI

// MARK: - 导出格式

/// 单台服务器的导出条目（只含可公开的连接信息，不含任何凭据）。
struct ServerExportDTO: Codable {
    var name: String
    var host: String
    var port: Int
    var username: String
    var group: String
    var authMethod: String
    var isFavorite: Bool
    var colorTag: String

    init(server: Server) {
        self.name = server.name
        self.host = server.host
        self.port = server.port
        self.username = server.username
        self.group = server.group
        self.authMethod = server.authMethod.rawValue
        self.isFavorite = server.isFavorite
        self.colorTag = server.colorTag
    }

    init(name: String, host: String, port: Int, username: String, group: String,
         authMethod: String, isFavorite: Bool, colorTag: String) {
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.group = group
        self.authMethod = authMethod
        self.isFavorite = isFavorite
        self.colorTag = colorTag
    }

    // 旧版导出文件可能缺 isFavorite / colorTag：缺失时按默认值解，不报错。
    enum CodingKeys: String, CodingKey {
        case name, host, port, username, group, authMethod, isFavorite, colorTag
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        host = try container.decode(String.self, forKey: .host)
        port = try container.decode(Int.self, forKey: .port)
        username = try container.decode(String.self, forKey: .username)
        group = try container.decodeIfPresent(String.self, forKey: .group) ?? ""
        authMethod = try container.decodeIfPresent(String.self, forKey: .authMethod) ?? AuthMethod.password.rawValue
        isFavorite = try container.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        colorTag = try container.decodeIfPresent(String.self, forKey: .colorTag) ?? ServerColorTag.none.rawValue
    }
}

/// 导出文件顶层：版本号 + 导出时间 + 服务器列表。
struct ServerExportFile: Codable {
    var formatVersion: Int
    var exportedAt: Date
    var servers: [ServerExportDTO]

    static let currentVersion = 1
}

/// 导入失败时的中文原因（直接显示给用户）。
enum ServerImportError: Error, LocalizedError {
    case invalidJSON(String)
    case unsupportedVersion(Int)

    var errorDescription: String? {
        switch self {
        case .invalidJSON(let detail):
            return "备份文件解析失败：\(detail)"
        case .unsupportedVersion(let version):
            return "备份文件版本（\(version)）太新，当前 App 打不开，请更新 App 后再试。"
        }
    }
}

enum ServerImportExport {

    /// 生成明文 JSON 导出数据（.fileExporter 与加密备份共用这一步）。
    static func exportData(servers: [Server]) throws -> Data {
        let file = ServerExportFile(
            formatVersion: ServerExportFile.currentVersion,
            exportedAt: Date(),
            servers: servers.map(ServerExportDTO.init(server:))
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(file)
    }

    /// 解析导入文件：返回待入库的条目（去重由 ServerStore.importDTOs 做）与跳过的损坏条目数。
    /// host / port / username 非法（空 host、端口越界）的条目直接丢弃，不报错。
    /// 逐条容错解码：一条坏数据只跳过该条并计数，不让它毁掉整个备份文件
    ///（第 2 轮审计 #19）。逐条解用 JSONSerialization 取原始对象再单条解码，
    /// 不依赖 JSONDecoder 的 unkeyed 容器在失败时是否前进下标（该行为未保证）。
    static func parseImport(data: Data) throws -> (servers: [ServerExportDTO], skippedMalformed: Int) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let formatVersion = top["formatVersion"] as? Int else {
            throw ServerImportError.invalidJSON("备份文件不是合法的 JSON。")
        }
        guard formatVersion <= ServerExportFile.currentVersion else {
            throw ServerImportError.unsupportedVersion(formatVersion)
        }
        guard let rawServers = top["servers"] as? [Any] else {
            throw ServerImportError.invalidJSON("备份文件里没有服务器列表。")
        }
        var servers: [ServerExportDTO] = []
        var skipped = 0
        for raw in rawServers {
            guard JSONSerialization.isValidJSONObject(raw),
                  let elementData = try? JSONSerialization.data(withJSONObject: raw),
                  let dto = try? decoder.decode(ServerExportDTO.self, from: elementData) else {
                skipped += 1
                continue
            }
            servers.append(dto)
        }
        // (第 8 轮 L-15) filterValid 滤掉的非法条目也要计入 skipped，
        // 别让“损坏条目数”与实际入库数对不上。
        let (valid, filterSkipped) = filterValid(servers)
        return (valid, skipped + filterSkipped)
    }

    /// host / port / username 非法（空 host、端口越界）的条目直接丢弃，不报错。
    /// (第 8 轮 L-15) authMethod 非法（如 "banana"）的条目也丢弃：以前
    /// importDTOs 里 `AuthMethod(rawValue:) ?? .password` 会把它静默降级
    /// 成密码登录——原来用私钥的服务器导入后变成密码登录，用户要到连接
    /// 失败时才发现，且私钥需要重新导入。返回（合法条目，滤掉条数）。
    private static func filterValid(_ dtos: [ServerExportDTO]) -> (valid: [ServerExportDTO], skipped: Int) {
        var valid: [ServerExportDTO] = []
        var skipped = 0
        for dto in dtos {
            guard !dto.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !dto.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  (1...65535).contains(dto.port),
                  AuthMethod(rawValue: dto.authMethod) != nil else {
                skipped += 1
                continue
            }
            valid.append(dto)
        }
        return (valid, skipped)
    }

    /// 默认导出文件名：zzuu-ssh-备份-20261130-001122.json 这类。
    static func defaultExportFileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        // (第 12 轮 R12-N05) 固定格式加 en_US_POSIX（与 R11-N08 同款）：
        // 文件名带非 ASCII 数字时，部分接收方/脚本按 ASCII 时间解析会失败。
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return "zzuu-ssh-备份-\(formatter.string(from: date)).json"
    }

    /// 加密备份默认文件名（扩展名 .zzuussh，见 EncryptedBackupDocument）。
    static func defaultEncryptedFileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return "zzuu-ssh-加密备份-\(formatter.string(from: date)).zzuussh"
    }
}

// MARK: - .fileExporter / .fileImporter 用的文档类型

/// 明文 JSON 备份文档（.fileExporter 导出、.fileImporter 读回时用）。
struct ServerBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// 加密备份文档（扩展名 .zzuussh）。
/// 注意：UTType(filenameExtension:) 是动态类型声明，系统不认这个扩展名时
/// 回落到 .data；v3 CI 编译时核对导出文件的扩展名与类型是否如预期。
struct EncryptedBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] {
        if let type = UTType(filenameExtension: "zzuussh") {
            return [type]
        }
        return [.data]
    }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
