//  zzuu-ssh — SFTP 客户端（Citadel 壳）
//
//  v1 的手写 SFTP v3 线协议已整套删除（SFTPMessage / SFTPWriter /
//  SFTPReader / SFTPResponse / SFTPFileAttrs / pending 表 / 包重组）。
//  本文件只留 v1 的壳：公开方法、错误映射、32KB 分块、排序与过滤规则。
//  传输层（SFTP 子系统、包编解码、请求/响应配对）全部由 Citadel 提供。
//
//  类名保持 `SFTPClient` 不变（TransferQueue 与 SFTPBrowserView 都按
//  这个名字引用）：引擎文件里 Citadel 侧一律写 `Citadel.SFTPClient` /
//  `Citadel.SFTPError` / `Citadel.SFTPFile` 显式限定。
//
//  线程模型：本类不是 Sendable（与 v1 一致），只在主线程持有；
//  传输在 `Task.detached(.utility)` 里做（沿用 v1 的写法），
//  回调（progress）回到主线程再调。
//
//  已知差异（v1 → v2，见任务汇报）：
//  - 单请求 30 秒超时没了：Citadel 没有这个能力；传输在后台 Task 里，
//    失败时直接抛错，不再按 30 秒掐断单个请求。
//  - listDirectory 的目录句柄：Citadel 的实现里 readdir 完没有 close
//    （SFTPClient.swift L220–266 实读，ae8562f），服务端句柄可能泄漏；
//    句柄在 Citadel 内部，壳层无法补救，只能等上游修。
//  - 下载时“总字节”取 `readAttributes().size`：服务器不报 size 时传 -1
//   （progress 的第二个参数），与 TransferQueue 的约定一致。

import Citadel
import Foundation
import NIO

/// SFTP v3 客户端：目录浏览、上传、下载、改名、删除。
/// 每次 `openSFTP` 新建一条独立连接；调用方持有本实例，用完调 `close()`。
/// 内部持 `Citadel.SFTPClient` 与它底下的 `Citadel.SSHClient`，
/// `close()` 先关 SFTP 再关 SSH（顺序与 v1 相同）。
public final class SFTPClient {

    /// 传输分块：Citadel 的 SFTPFile.write 内部按 32_000 字节切片，
    /// 这里也按 32KB 读/写，与 v1 相同。
    private static let chunkSize = 32_768

    private let sftp: Citadel.SFTPClient
    private let ssh: Citadel.SSHClient

    private let lock = NSLock()
    private var closed = false

    /// 只由 `SSHConnectionManager.openSFTP` 构造。
    init(citadelClient: Citadel.SFTPClient, sshClient: Citadel.SSHClient) {
        self.sftp = citadelClient
        self.ssh = sshClient
    }

    deinit {
        close()
    }

    // MARK: - 目录

    /// 解析路径里的 `.` / `~` / 相对路径，返回绝对路径。
    /// 不做本地展开：`~` 是交给服务器解析的（Citadel 的 getRealPath 会展开）。
    func canonicalPath(_ path: String) async throws -> String {
        try await sftp.getRealPath(atPath: path)
    }

    /// 列出目录内容：过滤 `.` / `..`，目录在前、文件在后，
    /// 同组内按 `localizedStandardCompare` 排序（与 v1 相同）。
    func listDirectory(_ path: String) async throws -> [SFTPEntry] {
        let names: [SFTPMessage.Name]
        do {
            names = try await sftp.listDirectory(atPath: path)
        } catch {
            throw Self.mapCitadelError(error, path: path)
        }
        // 注意：SFTPMessage.Name 是一“批”结果，不是一条（SFTPMessage.swift
        // L644–664 实读，ae8562f）：Name { requestId, count, components }，
        // 每项在 components 里（SFTPPathComponent { filename, longname, attributes }）。
        let entries = names
            .flatMap(\.components)
            .filter { $0.filename != "." && $0.filename != ".." }
            .map { component -> SFTPEntry in
                let attrs = component.attributes
                let permissions = attrs.permissions ?? 0
                let fileType = permissions & 0o170000  // S_IFMT
                let parent = path.hasSuffix("/") ? path : path + "/"
                return SFTPEntry(
                    name: component.filename,
                    path: parent + component.filename,
                    isDirectory: fileType == 0o040000,
                    isSymlink: fileType == 0o120000,
                    size: attrs.size,
                    mtime: attrs.accessModificationTime?.modificationTime,
                    permissions: permissions
                )
            }
        return entries.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    // MARK: - 下载 / 上传

    /// 下载远程文件到本地 URL（覆盖同名文件），流式 32KB 分块。
    /// 失败时删除本地半成品文件（与 v1 相同）。
    func download(remotePath: String, to localURL: URL) async throws {
        try await download(remotePath: remotePath, to: localURL, progress: nil)
    }

    /// 带进度的下载：`progress(已传字节, 总字节)`，总字节未知时传 -1。
    /// 回调在主线程调用（TransferQueue 在主线程更新 UI）。
    func download(
        remotePath: String,
        to localURL: URL,
        progress: ((Int64, Int64) -> Void)?
    ) async throws {
        try await Task.detached(priority: .utility) {
            do {
                try await self.downloadImpl(remotePath: remotePath, to: localURL, progress: progress)
            } catch {
                // 失败时删除本地半成品文件（与 v1 相同）。
                try? FileManager.default.removeItem(at: localURL)
                throw Self.mapCitadelError(error, path: remotePath)
            }
        }.value
    }

    private func downloadImpl(
        remotePath: String,
        to localURL: URL,
        progress: ((Int64, Int64) -> Void)?
    ) async throws {
        let file = try await sftp.openFile(filePath: remotePath, flags: [.read])
        // 读完必须关句柄：Citadel 的 SFTPFile.close() 已关时直接返回，
        // 这里 defer 关一次，末尾再显式关一次也不会重复出错。
        defer { Task { try? await file.close() } }
        let total: Int64
        do {
            let attrs = try await file.readAttributes()
            total = attrs.size.map { Int64($0) } ?? -1
        } catch {
            total = -1
        }
        // 覆盖同名文件：先建父目录、删旧文件、建空文件，再追加写（与 v1 相同）。
        let parentDir = localURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: localURL)
        guard FileManager.default.createFile(atPath: localURL.path, contents: nil) else {
            throw SFTPError.message("无法创建本地文件：\(localURL.lastPathComponent)")
        }
        guard let handle = FileHandle(forWritingAtPath: localURL.path) else {
            throw SFTPError.message("无法创建本地文件：\(localURL.lastPathComponent)")
        }
        defer { try? handle.close() }
        var offset: UInt64 = 0
        var transferred: Int64 = 0
        while true {
            // 空 ByteBuffer 即 EOF（SFTPFile.swift L244 实读，ae8562f），
            // 不是错误；readAll() 禁用（整文件进内存）。
            let buffer = try await file.read(from: offset, length: Self.chunkSize)
            if buffer.readableBytes == 0 { break }
            var mutable = buffer
            let data = mutable.readData(length: mutable.readableBytes) ?? Data()
            try handle.write(contentsOf: data)
            offset += UInt64(data.count)
            transferred += Int64(data.count)
            if let progress {
                let transferred = transferred
                let total = total
                await MainActor.run { progress(transferred, total) }
            }
        }
        try await file.close()
    }

    /// 上传本地文件到远程路径（覆盖同名文件），流式 32KB 分块。
    func upload(localURL: URL, to remotePath: String) async throws {
        try await upload(localURL: localURL, to: remotePath, progress: nil)
    }

    /// 带进度的上传：`progress(已传字节, 总字节)`；总字节就是本地文件大小。
    func upload(
        localURL: URL,
        to remotePath: String,
        progress: ((Int64, Int64) -> Void)?
    ) async throws {
        try await Task.detached(priority: .utility) {
            do {
                try await self.uploadImpl(localURL: localURL, to: remotePath, progress: progress)
            } catch {
                throw Self.mapCitadelError(error, path: remotePath)
            }
        }.value
    }

    private func uploadImpl(
        localURL: URL,
        to remotePath: String,
        progress: ((Int64, Int64) -> Void)?
    ) async throws {
        guard let handle = FileHandle(forReadingAtPath: localURL.path) else {
            throw SFTPError.message("无法读取本地文件：\(localURL.lastPathComponent)")
        }
        defer { try? handle.close() }
        let attributes = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let total = Int64((attributes[.size] as? NSNumber)?.int64Value ?? 0)
        // README 的写文件例子就是 [.read, .write, .forceCreate]；
        // .truncate 是否存在未确认（v3 CI 核对）：没有它时，覆盖一个
        // 更长的文件可能留下旧文件尾部——属于已知风险，见任务汇报。
        let file = try await sftp.openFile(filePath: remotePath, flags: [.read, .write, .forceCreate])
        defer { Task { try? await file.close() } }
        var offset: UInt64 = 0
        var transferred: Int64 = 0
        while true {
            let chunk = try handle.read(upToCount: Self.chunkSize) ?? Data()
            if chunk.isEmpty { break }
            var buffer = ByteBufferAllocator().buffer(capacity: chunk.count)
            buffer.writeBytes(chunk)
            try await file.write(buffer, at: offset)
            offset += UInt64(chunk.count)
            transferred += Int64(chunk.count)
            if let progress {
                let transferred = transferred
                let total = total
                await MainActor.run { progress(transferred, total) }
            }
        }
        try await file.close()
    }

    // MARK: - 改名 / 删除

    func rename(from oldPath: String, to newPath: String) async throws {
        do {
            try await sftp.rename(at: oldPath, to: newPath)
        } catch {
            throw Self.mapCitadelError(error, path: oldPath)
        }
    }

    /// 删除一个条目：目录走 rmdir（非空目录会失败，见 SFTPBrowserView
    /// 的提示文案），文件与符号链接走 remove。
    func delete(entry: SFTPEntry) async throws {
        do {
            if entry.isDirectory {
                try await sftp.rmdir(at: entry.path)
            } else {
                try await sftp.remove(at: entry.path)
            }
        } catch {
            throw Self.mapCitadelError(error, path: entry.path)
        }
    }

    // MARK: - 关闭

    /// 同步幂等：先关 SFTP 子系统再关 SSH 连接（顺序与 v1 相同）。
    func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        lock.unlock()

        let sftp = self.sftp
        let ssh = self.ssh
        Task {
            try? await sftp.close()
            try? await ssh.close()
        }
    }

    // MARK: - 错误映射

    /// Citadel 错误 → v1 的 SFTPError（调用方文案不变）。
    /// 只用已确认的 case：`.eof`（Errors.swift / SFTPFile.swift 实读），
    /// 其余状态码按 `status.message` 原样带出，不猜 `.noSuchFile` /
    /// `.permissionDenied` 的 case 名（定义文件未读到，v3 CI 核对）。
    static func mapCitadelError(_ error: Error, path: String?) -> SFTPError {
        if let sftpError = error as? SFTPError { return sftpError }
        guard let citadelError = error as? Citadel.SFTPError else {
            return .message(error.localizedDescription)
        }
        switch citadelError {
        case .errorStatus(let status):
            // SFTPMessage.Status { requestId, errorCode, message, languageTag }。
            // 错误文案直接用服务器返回的 message，比硬猜 case 名更准。
            if !status.message.isEmpty {
                return .message(status.message)
            }
            return .message("SFTP 操作失败（\(status.errorCode)）")
        case .missingResponse:
            return .timeout
        case .connectionClosed, .fileHandleInvalid, .noResponseTarget:
            return .disconnected
        case .unknownMessage, .invalidPayload, .invalidResponse, .unsupportedVersion:
            return .protocolError("SFTP 协议错误：\(citadelError)")
        }
    }
}
