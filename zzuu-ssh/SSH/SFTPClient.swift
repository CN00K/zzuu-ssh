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
//  传输直接跑在调用方的 Task 里（不包 Task.detached——detached 会切断
//  调用方的取消信号，取消后底层仍会跑完；第 2 轮审计 #6），循环里每块
//  查一次取消，取消时抛 CancellationError（原样抛，不映射成普通错误）。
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
        do {
            return try await sftp.getRealPath(atPath: path)
        } catch {
            throw Self.mapCitadelError(error, path: path)
        }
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
            .compactMap { component -> SFTPEntry? in
                // (第 14 轮 M01) 文件名清洗成单组件：恶意/被入侵的服务器可能在
                // 名字里塞 `/` 或 `..`（如 `../../../Library/Preferences/xxx.plist`），
                // 下游 6 处本地拼路径点（下载、分享、编辑器、预览、移到 Documents、
                // 拖出）全无清洗，会往沙箱内任意位置写文件——最锋利的是覆盖偏好
                // 设置 plist 关掉生物锁、打开 OSC 52 开关。只清洗本地显示/拼路径
                // 用的 name，远端 path 仍用原名（服务器侧自己解析，不关本地事）；
                // 洗出来是空串或 `.`/`..` 的条目直接丢弃。清洗后两个不同远端名
                // 可能撞成同一本地名（如 `a/b` 与 `b`）：下载走每任务 UUID 子目录
                //（R2 #7）不覆盖，移到 Documents 时同名加后缀兜底。
                let safeName = URL(fileURLWithPath: component.filename).lastPathComponent
                guard !safeName.isEmpty, safeName != ".", safeName != ".." else { return nil }
                let attrs = component.attributes
                let permissions = attrs.permissions ?? 0
                let fileType = permissions & 0o170000  // S_IFMT
                let parent = path.hasSuffix("/") ? path : path + "/"
                let (owner, group) = Self.ownerGroup(
                    longname: component.longname,
                    uid: attrs.uidgid?.userId,
                    gid: attrs.uidgid?.groupId
                )
                return SFTPEntry(
                    name: safeName,
                    path: parent + component.filename,
                    isDirectory: fileType == 0o040000,
                    isSymlink: fileType == 0o120000,
                    size: attrs.size,
                    mtime: attrs.accessModificationTime?.modificationTime,
                    permissions: permissions,
                    owner: owner,
                    group: group
                )
            }
        return entries.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    // MARK: - 下载 / 上传

    /// 从 NAME 包的 longname（ls -l 格式）取所有者/群组名；解析不到时退数字
    /// uid/gid（0 认作 root）；都没有时返回 nil，行上不显示。
    /// OpenSSH 格式：权限 链接数 所有者 群组 大小 月 日 时间/年 名字…
    private static func ownerGroup(longname: String, uid: UInt32?, gid: UInt32?) -> (String?, String?) {
        let fields = longname.split(separator: " ", omittingEmptySubsequences: true)
        if fields.count >= 4, let first = fields.first, first.count == 10,
           let typeChar = first.first, "-dlbcps".contains(typeChar) {
            return (String(fields[2]), String(fields[3]))
        }
        let owner = uid.map { $0 == 0 ? "root" : "\($0)" }
        let group = gid.map { $0 == 0 ? "root" : "\($0)" }
        return (owner, group)
    }

    /// 下载远程文件到本地 URL（覆盖同名文件），流式 32KB 分块。
    /// 失败时删除本地半成品文件（与 v1 相同）。
    func download(remotePath: String, to localURL: URL) async throws {
        try await download(remotePath: remotePath, to: localURL, progress: nil)
    }

    /// (第 12 轮 R12-N02) 删掉 localURL 所在的父目录——仅当它是临时目录下
    /// 的子目录且已空时（队列下载的独占 UUID 子目录；半成品文件刚删完，
    /// 目录是空的）。父目录就是临时目录本身时（如分享/编辑器的直下文件）
    /// 不动；非空时也不动，不误删别的文件。
    private static func removeEmptyParentDirIfNeeded(for localURL: URL) {
        let tmp = FileManager.default.temporaryDirectory
        let parent = localURL.deletingLastPathComponent()
        guard parent != tmp,
              (try? FileManager.default.contentsOfDirectory(atPath: parent.path))?.isEmpty == true
        else { return }
        try? FileManager.default.removeItem(at: parent)
    }

    /// 带进度的下载：`progress(已传字节, 总字节)`，总字节未知时传 -1。
    /// 回调在主线程调用（TransferQueue 在主线程更新 UI）。
    /// 取消：直接跑 impl（不包 Task.detached，否则取消信号传不进去，
    /// 第 2 轮审计 #6）；CancellationError 原样抛，不映射。
    func download(
        remotePath: String,
        to localURL: URL,
        progress: ((Int64, Int64) -> Void)?
    ) async throws {
        do {
            try await self.downloadImpl(remotePath: remotePath, to: localURL, progress: progress)
        } catch let error as CancellationError {
            // 取消：删本地半成品（与失败一致），原样抛 CancellationError，
            // 让调用方（TransferQueue）能认出这是取消、不是失败。
            try? FileManager.default.removeItem(at: localURL)
            Self.removeEmptyParentDirIfNeeded(for: localURL)
            throw error
        } catch {
            // 失败时删除本地半成品文件（与 v1 相同）。
            try? FileManager.default.removeItem(at: localURL)
            Self.removeEmptyParentDirIfNeeded(for: localURL)
            throw Self.mapCitadelError(error, path: remotePath)
        }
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
            // (第 8 轮 L-05) UInt64 → Int64 直接转会 trap：服务端谎报/异常报出
            // 大于 Int64.max 的大小时崩溃，且不在任何 do/catch 的保护内。
            total = attrs.size.map { Int64(clamping: $0) } ?? -1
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
            // 取消点：调用方取消时在这里停下、抛 CancellationError，
            // 不再继续读下一块（第 2 轮审计 #6）。
            try Task.checkCancellation()
            // 空 ByteBuffer 即 EOF（SFTPFile.swift L244 实读，ae8562f），
            // 不是错误；readAll() 禁用（整文件进内存）。
            let buffer = try await file.read(from: offset, length: UInt32(Self.chunkSize))
            if buffer.readableBytes == 0 { break }
            var mutable = buffer
            let data = mutable.readData(length: mutable.readableBytes) ?? Data()
            try handle.write(contentsOf: data)
            offset += UInt64(clamping: data.count)
            transferred += Int64(clamping: data.count)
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
    /// 取消：直接跑 impl（不包 Task.detached，否则取消信号传不进去，
    /// 第 2 轮审计 #6）；CancellationError 原样抛，不映射。
    /// (第 8 轮 M-05) 上传先写同目录的临时文件，传完改名覆盖目标：
    /// 以前 open 时直接 [.truncate] 目标，传一半中断（挂起/杀掉/断网）
    /// 就把远端原文件毁成 0 字节或删掉；现在失败只删临时文件，原文件
    /// 全程不动。临时文件与目标同目录（rename 跨目录不一定支持，同目录
    /// 改名才是原子的）。失败清理在 uploadImpl 里。
    func upload(
        localURL: URL,
        to remotePath: String,
        progress: ((Int64, Int64) -> Void)?
    ) async throws {
        do {
            try await self.uploadImpl(localURL: localURL, to: remotePath, progress: progress)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw Self.mapCitadelError(error, path: remotePath)
        }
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
        // 本地是文件夹时直接拦：FileHandle 能打开目录、读时才报错，文案还看不懂。
        guard (attributes[.type] as? FileAttributeType) != .typeDirectory else {
            throw SFTPError.message("不能上传文件夹：\(localURL.lastPathComponent)（请逐个上传里面的文件）")
        }
        let total = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        // (审计 M1) 覆盖已有文件时保留原权限：上传走临时文件 + rename，
        // 新文件权限是服务端默认（如 644），原文件若是 600/755 脚本会被改掉。
        // 先读原属性记下权限位，rename 成功后 setPermissions 恢复。
        // 目标不存在时 getAttributes 抛错，记 nil（新建文件用默认权限）。
        // 目标是文件夹时直接拦：rename 覆盖不了目录，fallback 的删旧更不能碰它。
        var originalPermissions: UInt32?
        if let existing = try? await sftp.getAttributes(at: remotePath),
           let permissions = existing.permissions {
            if permissions & 0o170000 == 0o040000 {
                throw SFTPError.message("目标已存在同名文件夹，不能覆盖：\(remotePath)")
            }
            originalPermissions = permissions & 0o7777
        }
        // (第 8 轮 M-05) 上传目标是临时文件，不是最终路径：[.write, .create,
        // .truncate] 截的是临时文件，全程不碰原文件；传完再 rename 覆盖。
        // 临时文件与目标同目录（rename 跨目录不一定支持，同目录改名才原子）。
        let tempPath = remotePath + ".zzuu-part-\(UUID().uuidString)"
        let file = try await sftp.openFile(filePath: tempPath, flags: [.write, .create, .truncate])
        defer { Task { try? await file.close() } }
        do {
            var offset: UInt64 = 0
            var transferred: Int64 = 0
            while true {
                // 取消点：调用方取消时在这里停下、抛 CancellationError，
                // 不再继续写下一块（第 2 轮审计 #6）。
                try Task.checkCancellation()
                let chunk = try handle.read(upToCount: Self.chunkSize) ?? Data()
                if chunk.isEmpty { break }
                var buffer = ByteBufferAllocator().buffer(capacity: chunk.count)
                buffer.writeBytes(chunk)
                try await file.write(buffer, at: offset)
                offset += UInt64(clamping: chunk.count)
                transferred += Int64(clamping: chunk.count)
                if let progress {
                    let transferred = transferred
                    let total = total
                    await MainActor.run { progress(transferred, total) }
                }
            }
            try await file.close()
        } catch {
            // 写一半失败（或取消）：半成品只是临时文件，尽力删掉，别留
            // 一个损坏的文件；原文件全程没动过，绝不能删（第 2 轮审计 #5
            // 的“失败删半成品”，删的对象从原路径改成临时路径——若还删原
            // 路径，修出新 bug）。
            // 清理用 detached：取消时当前 Task 已带取消信号，直接 await
            // 可能立刻抛 CancellationError 而删不掉；detached 不继承取消信号。
            await Task.detached { try? await self.sftp.remove(at: tempPath) }.value
            throw error
        }
        // 传完改名覆盖目标。OpenSSH 等主流服务端 rename 直接覆盖；少数
        // 服务端要求目标不存在才改名，失败时走“删旧 + 改名”的 fallback。
        // 注意：fallback 里删旧在前、改名在后，改名再失败时原文件已删——
        // 只在“直接改名失败”的服务端上才走到这里（与以前“还没传就先
        // truncate 原文件”相比，窗口已大幅缩小）；改名失败本身抛错，临时
        // 文件尽力清理。
        do {
            try await sftp.rename(at: tempPath, to: remotePath)
        } catch {
            do {
                try await sftp.remove(at: remotePath)
                try await sftp.rename(at: tempPath, to: remotePath)
            } catch {
                await Task.detached { try? await self.sftp.remove(at: tempPath) }.value
                throw Self.mapCitadelError(error, path: remotePath)
            }
        }
        // (审计 M1) rename 已覆盖目标，恢复原权限。恢复失败时内容其实已
        // 上传成功——明确报“已上传但恢复权限失败”，不装作整笔失败、
        // 也不静默把 600 变成默认权限。重试上传是幂等的。
        if let originalPermissions {
            do {
                try await setPermissions(at: remotePath, to: originalPermissions)
            } catch {
                throw SFTPError.message(
                    "文件已上传，但恢复原权限（\(SFTPEntry.octalString(for: originalPermissions))）失败：\(error.localizedDescription)"
                )
            }
        }
    }

    // MARK: - 改名 / 删除

    func rename(from oldPath: String, to newPath: String) async throws {
        // 同路径 rename 无事可做（部分服务端还会报错），直接当成功。
        guard oldPath != newPath else { return }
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

    // MARK: - 权限

    /// 改权限（chmod）：只改 permissions 位（低 12 位），其余属性不动。
    /// 注意：Citadel 的 SFTPFileAttributes 没有 init(permissions:)，
    /// 只能先构造空属性再给 permissions 赋值（实读 0.12.1 源码）；
    /// 只赋 permissions 时 SETSTAT 只带权限标志，不动大小与时间。
    func setPermissions(at path: String, to permissions: UInt32) async throws {
        do {
            var attributes = SFTPFileAttributes()
            attributes.permissions = permissions & 0o7777
            try await sftp.setAttributes(at: path, to: attributes)
        } catch {
            throw Self.mapCitadelError(error, path: path)
        }
    }

    // MARK: - 新建

    /// 新建文件夹：单层 mkdir，父目录就是当前目录。
    func createDirectory(at path: String) async throws {
        do {
            try await sftp.createDirectory(atPath: path)
        } catch {
            throw Self.mapCitadelError(error, path: path)
        }
    }

    /// 新建空文件：以写方式打开后立即关闭，不写任何字节；不用 .truncate，
    /// 万一目标已存在也不会清空原文件（重名由界面先拦）。
    func createFile(at path: String) async throws {
        do {
            let file = try await sftp.openFile(filePath: path, flags: [.write, .create])
            try await file.close()
        } catch {
            throw Self.mapCitadelError(error, path: path)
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

    /// Citadel 错误 → v1 的 SFTPError（中文文案）：STATUS 码按 v3 规范
    /// 映射（1 EOF / 2 无此文件 / 3 权限不足 / 4 失败 / 5 坏包 /
    /// 6 无连接 / 7 连接丢失 / 8 不支持），见函数内注释。
    static func mapCitadelError(_ error: Error, path: String?) -> SFTPError {
        if let sftpError = error as? SFTPError { return sftpError }
        guard let citadelError = error as? Citadel.SFTPError else {
            return .message(error.localizedDescription)
        }
        switch citadelError {
        case .errorStatus(let status):
            // (审计 M02) 按 SFTP v3 STATUS 码映射中文，不再把服务器的英文
            // message 原样抛给 UI。errorCode 的具体类型（枚举/整数）本机
            // 无 Citadel 源码可核，用描述串归一化匹配，两种形态都认：
            // 整数描述是 "2"，枚举描述是 "noSuchFile" 这类 case 名。
            let code = String(describing: status.errorCode)
                .lowercased()
                .filter { $0.isLetter || $0.isNumber }
            let serverMessage = status.message.trimmingCharacters(in: .whitespacesAndNewlines)
            switch code {
            case "1", "eof":
                return .eof
            case "2", "nosuchfile":
                return path.map { .notFound($0) } ?? .message("没有这个文件或目录")
            case "3", "permissiondenied":
                return path.map { .permissionDenied($0) } ?? .message("权限不足")
            case "5", "badmessage":
                return .protocolError("服务器返回了无法识别的响应")
            case "6", "noconnection", "7", "connectionlost":
                return .disconnected
            case "8", "opunsupported":
                return .message("服务器不支持这个操作")
            default:
                // 4 FAILURE 与未知码：服务器 message 是唯一线索，带上它；
                // 没有 message 时至少把码报出来，不只说“操作失败”。
                if !serverMessage.isEmpty {
                    return .message("操作失败：\(serverMessage)")
                }
                return .message("SFTP 操作失败（状态码 \(status.errorCode)）")
            }
        case .missingResponse:
            return .timeout
        case .connectionClosed, .fileHandleInvalid, .noResponseTarget:
            return .disconnected
        case .unknownMessage, .invalidPayload, .invalidResponse, .unsupportedVersion:
            return .protocolError("SFTP 协议错误：\(citadelError)")
        }
    }
}
