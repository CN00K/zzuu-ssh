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

    /// 普通文件（既不是目录也不是符号链接）。
    public var isFile: Bool { !isDirectory && !isSymlink }

    public init(
        name: String,
        path: String,
        isDirectory: Bool,
        isSymlink: Bool,
        size: UInt64?,
        mtime: Date?,
        permissions: UInt32
    ) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.size = size
        self.mtime = mtime
        self.permissions = permissions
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

    /// 单个请求 30 秒没回包。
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
            return "服务器 30 秒没有响应"
        case .protocolError(let reason):
            return "SFTP 协议错误：\(reason)"
        case .disconnected:
            return "连接已关闭"
        }
    }
}
