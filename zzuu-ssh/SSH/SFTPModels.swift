//  zzuu-ssh — SFTP v3 的模型：目录条目与错误

import Foundation

// MARK: - 目录条目

/// SFTP 目录里的一项。属性直接取自 NAME 包里的 ATTRS（不解析 longname），
/// 文件类型取 permissions 的 S_IFMT 位。
public struct SFTPEntry: Equatable {

    /// 文件名（不含路径）。
    public let name: String

    /// 完整远端路径（由 `listDirectory` 拼出来，删除 / 下载直接用它）。
    public let path: String

    public let isDirectory: Bool
    public let isSymlink: Bool

    /// 字节数（服务器没给时为 nil）。
    public let size: UInt64?

    /// 修改时间（服务器没给时为 nil）。
    public let mtime: Date?

    /// POSIX 权限位掩码（含 S_IFMT 文件类型位）。
    public let permissions: UInt32

    /// 所有者名（longname 解析；解析不到时退数字 uid，0 认作 root；都没有时 nil）。
    public let owner: String?

    /// 群组名（同上）。
    public let group: String?

    /// 普通文件（既不是目录也不是符号链接）。
    public var isFile: Bool { !isDirectory && !isSymlink }

    /// 权限位（去掉 S_IFMT 文件类型位，只留低 12 位：setuid/setgid/sticky + rwx×3）。
    public var permissionBits: UInt32 { permissions & 0o7777 }

    /// 八进制权限，如 "755"；含 setuid/setgid/sticky 时 4 位，如 "4755"。
    public var octalPermissions: String { Self.octalString(for: permissionBits) }

    /// 符号权限，如 "rwxr-xr-x"；setuid/setgid/sticky 按 ls 同款显示
    /// （有 x 时 s/t，无 x 时 S/T）。
    public var symbolicPermissions: String { Self.symbolicString(for: permissionBits) }

    /// 八进制权限串：低 9 位 3 位数，含特殊位时 4 位数。
    public static func octalString(for bits: UInt32) -> String {
        let masked = bits & 0o7777
        if masked & 0o7000 == 0 {
            let digits = String(masked & 0o777, radix: 8)
            return String(repeating: "0", count: max(0, 3 - digits.count)) + digits
        }
        let digits = String(masked, radix: 8)
        return String(repeating: "0", count: max(0, 4 - digits.count)) + digits
    }

    /// 符号权限串（9 位 rwx，特殊位替换对应的 x 位显示）。
    public static func symbolicString(for bits: UInt32) -> String {
        let masks: [(UInt32, Character)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x"),
        ]
        var chars = masks.map { bits & $0.0 != 0 ? $0.1 : "-" }
        // setuid → 所有者 x 位，setgid → 群组 x 位，sticky → 其他 x 位。
        if bits & 0o4000 != 0 { chars[2] = bits & 0o100 != 0 ? "s" : "S" }
        if bits & 0o2000 != 0 { chars[5] = bits & 0o010 != 0 ? "s" : "S" }
        if bits & 0o1000 != 0 { chars[8] = bits & 0o001 != 0 ? "t" : "T" }
        return String(chars)
    }

    public init(
        name: String,
        path: String,
        isDirectory: Bool,
        isSymlink: Bool,
        size: UInt64?,
        mtime: Date?,
        permissions: UInt32,
        owner: String? = nil,
        group: String? = nil
    ) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.size = size
        self.mtime = mtime
        self.permissions = permissions
        self.owner = owner
        self.group = group
    }
}

// MARK: - 错误（中文；STATUS 码在这里映射）

public enum SFTPError: Error, LocalizedError {

    /// 通用失败：STATUS 的 message 原文（STATUS FAILURE=4 时走这里）。
    case message(String)

    /// 没有这个文件 / 目录（STATUS NO_SUCH_FILE=2）。
    case notFound(String)

    /// 权限不足（STATUS PERMISSION_DENIED=3）。
    case permissionDenied(String)

    /// 读到文件末尾（STATUS EOF=1；内部流转用，正常读完不抛给 UI）。
    case eof

    /// 服务器没有响应（Citadel 无单请求超时，见 SFTPClient 文件头）。
    case timeout

    /// 协议异常：包格式不对、响应类型不是预期的那种。
    case protocolError(String)

    /// 连接已关闭（close 时还有没回包的请求）。
    case disconnected

    public var errorDescription: String? {
        switch self {
        case .message(let text):
            return text.isEmpty ? "操作失败" : text
        case .notFound(let path):
            return "没有这个文件或目录：\(path)"
        case .permissionDenied(let path):
            return "权限不足：\(path)"
        case .eof:
            return "已到文件末尾"
        case .timeout:
            return "服务器没有响应"
        case .protocolError(let reason):
            return "SFTP 协议错误：\(reason)"
        case .disconnected:
            return "连接已关闭"
        }
    }
}
