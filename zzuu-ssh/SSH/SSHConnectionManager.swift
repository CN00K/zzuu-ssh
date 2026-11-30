//  zzuu-ssh — SSH 连接管理（单例）：建连、认证、host key 校验、开 shell / SFTP / 一次性 exec
//
//  v2 Citadel 迁移：Apple swift-nio-ssh 的手写栈已删，全部走 Citadel。
//  本文件只留 v1 的壳：中文错误、凭据读取、delegate、跳板链、错误映射。
//  传输层（TCP 握手、通道、PTY、SFTP 子系统）全部由 Citadel 提供。
//
//  线程模型：manager 本身不持有任何连接（无状态，每次调用新建独立连接，
//  与 v1 一致，v4 批量命令直接并发调 exec 即可）。
//  Citadel 的 SSHClient 不是 actor、也未见 Sendable：共享实例的线程安全由
//  “每次新建、不跨任务共享”解决——client 只活在返回的会话 / SFTP 客户端里，
//  manager 不缓存、不复用。
//
//  认证闭包注意（Citadel ClientSession.swift / Client.swift 实读，ae8562f）：
//  `SSHClientSettings.authenticationMethod` 是 `@Sendable () -> SSHAuthenticationMethod`
//  闭包，Citadel 在一次 connect 里会调它不止一次（建会话时调一次组配置，
//  SSHClient 初始化时又调一次存下来备重连）；重连模式固定 .never，所以
//  存下来的那份永远不会再被调用。壳里每次调用都包同一个 delegate 实例
//  （SSHUserAuthDelegate / SSHHostKeyDelegate 都是有状态的：tried 标记与
//  outcome 都记在 delegate 上；每次 connect 都新建一对 delegate，绝不跨
//  连接复用）。两个 delegate 都是 @unchecked Sendable（全部可变状态都在
//  NSLock 后面），可以安全地被 @Sendable 闭包捕获。
//
//  门禁结论（2026-11-30，见任务汇报）：withPTY 在 iOS 17 上可调。
//  TTY.swift（ae8562f）里 withPTY / withTTY / TTYOutput 只标了
//  `@available(macOS 15.0, *)`；按 Swift 官方文档（The Swift Programming
//  Language，Attributes 章）`*` 表示“该声明在其余所有平台上都可用”，
//  即 macOS 15.0+、iOS 等其余平台按部署目标可用——不是“仅 macOS 可用”。
//  最终以 v3 CI 在 iOS 17 target 上编译通过为准。

import Citadel
import CryptoKit
import Foundation
import Logging
import NIOSSH
import SwiftData

// MARK: - 错误（中文）

public enum SSHConnectionError: Error, LocalizedError {
    /// 钥匙串里既没有密码也没有私钥。
    case noCredentials
    /// 私钥解析失败 / 不支持（RSA、加密私钥、SEC1 等），附原因。
    case unsupportedKey(String)
    /// host key 与存过的不同：疑似中间人，拒绝连接。
    /// 带新 key 原文，调用方在用户确认后可直接存下（一步更新，不用先删再重连）。
    case hostKeyMismatch(fingerprint: String, keyString: String)
    /// 从未见过这个 host key：调用方弹确认框，用户确认后存下再重试。
    case unknownHostKey(fingerprint: String, keyString: String)
    /// 密码与私钥都试过，服务器仍不接受。
    case authenticationFailed
    /// TCP / 握手失败，附原因。
    case connectionFailed(String)
    /// 通道出了问题（创建失败、已关闭等）。
    case channelFailed(String)
    /// 服务器拒绝了通道请求（PTY / shell / 子系统等）。
    case requestFailed(String)
    /// 等待服务器回复超时。
    case timeout

    public var errorDescription: String? {
        switch self {
        case .noCredentials:
            return "没有可用的登录凭据：请先在服务器设置里填写密码或导入私钥"
        case .unsupportedKey(let reason):
            return reason
        case .hostKeyMismatch(let fingerprint, _):
            return "服务器身份变了（host key 指纹 \(fingerprint) 与上次不同），已拒绝连接，请确认不是中间人攻击"
        case .unknownHostKey(let fingerprint, _):
            return "首次连接该服务器（host key 指纹 \(fingerprint)），请确认后继续"
        case .authenticationFailed:
            return "认证失败：密码或私钥不正确"
        case .connectionFailed(let reason):
            return "连接失败：\(reason)"
        case .channelFailed(let reason):
            return "通道异常：\(reason)"
        case .requestFailed(let reason):
            return "请求失败：\(reason)"
        case .timeout:
            return "等待服务器响应超时"
        }
    }
}

// MARK: - host key 指纹（OpenSSH SHA256 指纹，不依赖 NIOSSH 的内部 API）

/// 指纹直接取自 OpenSSH 一行 key（"算法 base64 [注释]"）里的 base64 blob：
/// 那正是线格式的公钥字节，对它做 SHA256 再 base64（去尾部 `=`），
/// 与 `ssh-keygen -l -f` 显示的 `SHA256:...` 完全一致。
/// 特意不用 `ByteBuffer.writeSSHHostKey`：该符号的存在没有核实到，
/// 而这里的做法只依赖已核实的 `String(openSSHPublicKey:)`。
enum SSHHostKeyFingerprint {

    static func fingerprint(ofOpenSSHKeyLine line: String) -> String? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return nil }
        let digest = SHA256.hash(data: blob)
        let base64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:" + base64
    }

    /// 只比较“算法 + base64”两段，忽略注释：同一把 key 换了注释仍算同一把。
    static func sameKey(_ a: String, _ b: String) -> Bool {
        let pa = a.split(separator: " ", omittingEmptySubsequences: true)
        let pb = b.split(separator: " ", omittingEmptySubsequences: true)
        guard pa.count >= 2, pb.count >= 2 else { return a == b }
        return pa[0] == pb[0] && pa[1] == pb[1]
    }
}

// MARK: - 认证 delegate：有私钥先试公钥、再试密码，各只试一次

/// 直接包进 `SSHAuthenticationMethod.custom(...)`：Citadel 的现成工厂
///（passwordBased / ed25519 / p256 …）每个只装一种 offer，撑不住 v1
///“私钥先试、密码后试”的两段 fallback，只能走 .custom。
/// 可变状态全在 NSLock 后面，@unchecked Sendable 可被 @Sendable 认证闭包捕获。
final class SSHUserAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {

    private let username: String
    private let password: String?
    private let privateKey: NIOSSHPrivateKey?

    private let lock = NSLock()
    private var triedPublicKey = false
    private var triedPassword = false
    private var _exhausted = false

    /// 两种方法都试过、已无计可施（manager 据此报“认证失败”而非笼统的连接失败）。
    var exhausted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _exhausted
    }

    init(username: String, password: String?, privateKey: NIOSSHPrivateKey?) {
        self.username = username
        self.password = password
        self.privateKey = privateKey
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        lock.lock()
        defer { lock.unlock() }

        if let privateKey, !triedPublicKey, availableMethods.contains(.publicKey) {
            triedPublicKey = true
            nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(
                username: username,
                serviceName: "",
                offer: .privateKey(.init(privateKey: privateKey))))
            return
        }
        if let password, !triedPassword, availableMethods.contains(.password) {
            triedPassword = true
            nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(
                username: username,
                serviceName: "",
                offer: .password(.init(password: password))))
            return
        }
        _exhausted = true
        nextChallengePromise.succeed(nil)
    }
}

// MARK: - host key delegate：只校验、不弹 UI，结论记下来给 manager 抛错

/// 直接包进 `SSHHostKeyValidator.custom(...)`（F18 保留）。
/// 可变状态全在 NSLock 后面，@unchecked Sendable。
final class SSHHostKeyDelegate: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {

    enum Outcome {
        case notEvaluated
        case trusted
        case mismatch(fingerprint: String, keyString: String)
        case unknown(fingerprint: String, keyString: String)
    }

    private let knownKey: String?  // HostKeyStore 里存的 "算法 base64" 原文

    private let lock = NSLock()
    private var _outcome: Outcome = .notEvaluated

    var outcome: Outcome {
        lock.lock()
        defer { lock.unlock() }
        return _outcome
    }

    init(knownKey: String?) {
        self.knownKey = knownKey
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        // 已核实：NIOSSH 提供 String(openSSHPublicKey:)（另见 veloworkspaces 的实战文章）。
        // v3 CI 第一批核对：fork（Wellz26/Joannis 0.3.x）里该符号是否存在。
        let presented = String(openSSHPublicKey: hostKey)
        let fingerprint = SSHHostKeyFingerprint.fingerprint(ofOpenSSHKeyLine: presented) ?? "无法计算"
        if let known = knownKey {
            if SSHHostKeyFingerprint.sameKey(presented, known) {
                setOutcome(.trusted)
                validationCompletePromise.succeed(())
            } else {
                setOutcome(.mismatch(fingerprint: fingerprint, keyString: presented))
                validationCompletePromise.fail(SSHConnectionError.hostKeyMismatch(fingerprint: fingerprint, keyString: presented))
            }
        } else {
            setOutcome(.unknown(fingerprint: fingerprint, keyString: presented))
            validationCompletePromise.fail(SSHConnectionError.unknownHostKey(fingerprint: fingerprint, keyString: presented))
        }
    }

    private func setOutcome(_ outcome: Outcome) {
        lock.lock()
        defer { lock.unlock() }
        _outcome = outcome
    }
}

// MARK: - 连接管理

/// 单例：无状态，`connect` / `openSFTP` / `exec` 每次都按单台服务器新建
/// 一条独立的 Citadel 连接，manager 不持有“当前会话”、不限制同时只能连一台；
/// 以后批量执行直接并发调 `exec` 即可，不需要改接口、不需要加批量执行的专用代码。
/// 所有网络收发都在 NIO event loop / 后台 Task 上，绝不在主线程。
///
/// 跳板机：connect 前按 JumpHostStore 的链逐跳 `jump(to:)`；每跳用自己的
/// settings（自己的凭据、自己的 host key delegate，F18 各跳分别校验）。
public final class SSHConnectionManager {

    public static let shared = SSHConnectionManager()

    /// exec 单条命令的最长等待（秒）：安装脚本可能跑几分钟，留足 10 分钟。
    /// Citadel 没有总超时参数，壳里用 TaskGroup 赛跑实现（见 exec）。
    private static let execTimeoutSeconds: Int64 = 600

    private init() {}

    // MARK: 公开接口（签名与 v1 完全一致）

    /// 连服务器并开一个交互式 shell 会话。调用方持有返回的会话，用完调 `close()`。
    public func connect(server: Server) async throws -> SSHShellSession {
        let client = try await connectCitadelClient(to: server)
        let session = SSHShellSession(title: server.name, client: client)
        do {
            try await session.start()
        } catch {
            session.close()
            throw mapStartError(error)
        }
        return session
    }

    /// 连服务器并开一个 SFTP 客户端（每次新建一条独立连接，与终端连接分开）。
    /// 调用方持有返回的客户端，用完调 `close()`。
    public func openSFTP(server: Server) async throws -> SFTPClient {
        let client = try await connectCitadelClient(to: server)
        do {
            // logger 显式传：openSFTP(logger:) 有该参数（L779 实读），
            // 是否带默认值未确认，显式传最稳。
            let sftp = try await client.openSFTP(logger: Logger(label: "me.zzuu.zzuu-ssh.sftp"))
            return SFTPClient(citadelClient: sftp, sshClient: client)
        } catch {
            Task { try? await client.close() }
            throw SFTPClient.mapCitadelError(error, path: nil)
        }
    }

    /// 一次性执行一条命令：新开一条独立连接，流式收输出，等退出码后关连接并返回。
    ///
    /// - `command` 原样交给远端 shell：多条命令用 `;` / `&&` 连接、含管道的
    ///   复合命令都能跑（v3 环境检测复用本接口跑检测命令，不用加新接口）。
    /// - `onOutput`：实时输出回调，有一批数据（stdout / stderr 到达的批次）
    ///   就调一次；在后台 Task 上调用，UI 层收到后自己切回主线程。
    ///   传 nil 则只等最终结果。v3 快捷安装（Docker / Nginx 等，跑起来几分钟）
    ///   靠它边跑边显示进度，不用干等到最后。
    /// - 返回：完整输出（stdout 与 stderr 按到达顺序合在一起）与退出码。
    ///   非 0 不抛错，退出码正常返回（Citadel 的缓冲版 executeCommand 会抛
    ///   CommandFailed，这里刻意不用它，见 runExecStream）。
    /// - 无状态：每次调用都是全新连接，可多台服务器并发调（v4 批量命令直接用它）。
    public func exec(
        server: Server,
        command: String,
        onOutput: ((Data) -> Void)? = nil
    ) async throws -> (output: String, exitCode: Int) {
        let client = try await connectCitadelClient(to: server)
        defer { Task { try? await client.close() } }
        return try await withThrowingTaskGroup(of: (output: String, exitCode: Int).self) { group in
            group.addTask {
                try await Self.runExecStream(on: client, command: command, onOutput: onOutput)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(Self.execTimeoutSeconds) * 1_000_000_000)
                throw SSHConnectionError.timeout
            }
            guard let result = try await group.next() else {
                throw SSHConnectionError.timeout
            }
            group.cancelAll()
            return result
        }
    }

    // MARK: 供端口转发复用的内部接口（同模块内可见）

    /// 给 PortForwardingService 用：建一条带跳板链的 Citadel 连接，
    /// 调用方持有 client，用完自己 `try? await client.close()`。
    func citadelClient(for server: Server) async throws -> Citadel.SSHClient {
        try await connectCitadelClient(to: server)
    }

    /// 按 id 读一台服务器（跳板链解析、端口转发都用它）。
    /// 用独立的 ModelContainer 读同一份 SwiftData 库，不碰 ServerStore
    ///（ServerStore 是另一个工人的文件、且是 @MainActor）。
    /// 注意：如果主库曾因磁盘打不开退到内存库，这里读不到——此时跳板链会
    /// 报“跳板机已被删除”，属于已知边界，不静默造一条假服务器。
    static func loadServer(id: UUID) -> Server? {
        guard let container = Self.sharedContainer else { return nil }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<Server>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    /// 懒加载的共享容器：创建失败记 nil，后续查找直接返回 nil。
    private static let sharedContainer: ModelContainer? = {
        try? ModelContainer(for: Server.self)
    }()

    // MARK: 建连（Citadel + 跳板链）

    /// 一跳的 settings + 本次连接专用的两个 delegate（绝不跨连接复用）。
    private struct HopSettings {
        let settings: SSHClientSettings
        let hostKeyDelegate: SSHHostKeyDelegate
        let authDelegate: SSHUserAuthDelegate
    }

    private func makeSettings(for server: Server) throws -> HopSettings {
        let (password, privateKey) = try credentials(for: server)
        let authDelegate = SSHUserAuthDelegate(username: server.username, password: password, privateKey: privateKey)
        let hostKeyDelegate = SSHHostKeyDelegate(
            knownKey: HostKeyStore.shared.knownKey(forHost: server.host, port: server.port))
        // authenticationMethod 闭包每次调用都包同一个 delegate（见文件头注释）。
        // v3 CI 核对：闭包被调多次时 delegate 状态是否如预期（重连 .never，不应再调）。
        let settings = SSHClientSettings(
            host: server.host,
            port: server.port,
            authenticationMethod: { SSHAuthenticationMethod.custom(authDelegate) },
            hostKeyValidator: .custom(hostKeyDelegate)
        )
        return HopSettings(settings: settings, hostKeyDelegate: hostKeyDelegate, authDelegate: authDelegate)
    }

    /// 读凭据：密码登录只读密码；私钥登录解析私钥（失败直接报清楚），
    /// 再顺带读密码当第二手（私钥先试、密码后试）。
    private func credentials(for server: Server) throws -> (password: String?, privateKey: NIOSSHPrivateKey?) {
        let password: String?
        var privateKey: NIOSSHPrivateKey?

        switch server.authMethod {
        case .password:
            password = KeychainStore.shared.password(for: server.id)
        case .privateKey:
            // 有私钥先试公钥：解析失败直接报清楚（RSA / 加密私钥都在这里拦下）。
            if let pem = KeychainStore.shared.privateKeyPEM(for: server.id) {
                do {
                    privateKey = try OpenSSHKeyParser.parse(pem)
                } catch let error as OpenSSHKeyError {
                    throw SSHConnectionError.unsupportedKey(error.localizedDescription)
                }
            }
            // 公钥之后再试密码（钥匙串里有密码时才有这一手）。
            password = KeychainStore.shared.password(for: server.id)
        }

        guard password != nil || privateKey != nil else {
            throw SSHConnectionError.noCredentials
        }
        return (password, privateKey)
    }

    /// 解析跳板链：id → Server；链里缺失的（服务器已被删）直接报错，
    /// 不跳过、不静默直连目标。
    private func resolveChain(_ chain: [UUID], target: Server) throws -> [Server] {
        var hops: [Server] = []
        for hopID in chain {
            guard hopID != target.id else { continue }
            guard let hop = Self.loadServer(id: hopID) else {
                throw SSHConnectionError.connectionFailed("跳板机已被删除，请在跳板机设置里重新选择")
            }
            hops.append(hop)
        }
        return hops
    }

    /// 建连：无跳板时直连；有跳板时先连第一跳，再逐跳 jump 到目标。
    /// 每跳的 connectTimeout 都是 Citadel 默认的 30 秒（settings 未改），
    /// 握手另有 Citadel 内置的 10 秒登录超时（ClientHandshakeHandler，
    /// ae8562f ClientSession.swift L239–245 实读）；v1 的“总 30 秒”语义
    /// 在多跳下不再是单次上限，见汇报。
    /// 失败时按各跳 delegate 的结论翻译错误（见 mapChainError）。
    private func connectCitadelClient(to server: Server) async throws -> Citadel.SSHClient {
        let chain = await JumpHostStore.shared.chain(for: server.id)
        let hops = try resolveChain(chain, target: server)
        let prepared = try (hops + [server]).map(makeSettings(for:))
        do {
            var client = try await Citadel.SSHClient.connect(to: prepared[0].settings)
            for hop in prepared.dropFirst() {
                client = try await client.jump(to: hop.settings)
            }
            return client
        } catch {
            throw mapChainError(error, prepared: prepared)
        }
    }

    /// host key 结论优先：握手失败时 Citadel/NIO 只给一个笼统的错误，
    /// 真正的原因（未知 / 变了 / 认证耗尽）记在 delegate 里，这里还原出来。
    /// 多跳时按跳的顺序查：先命中的 host key 结论先报。
    private func mapChainError(_ error: Error, prepared: [HopSettings]) -> Error {
        for hop in prepared {
            switch hop.hostKeyDelegate.outcome {
            case .mismatch(let fingerprint, let keyString):
                return SSHConnectionError.hostKeyMismatch(fingerprint: fingerprint, keyString: keyString)
            case .unknown(let fingerprint, let keyString):
                return SSHConnectionError.unknownHostKey(fingerprint: fingerprint, keyString: keyString)
            case .trusted, .notEvaluated:
                break
            }
        }
        if error is SSHConnectionError { return error }
        if prepared.contains(where: { $0.authDelegate.exhausted }) {
            return SSHConnectionError.authenticationFailed
        }
        // Citadel 认证耗尽时抛 SSHClientError.allAuthenticationOptionsFailed
        //（Errors.swift ae8562f 实读，SSHClientError 未声明 Equatable，
        // 这里用 switch 不用 ==）；delegate 的 exhausted 是主判断，
        // 这里是 Citadel 错误原样透传上来的第二道。
        if let clientError = error as? SSHClientError {
            switch clientError {
            case .allAuthenticationOptionsFailed:
                return SSHConnectionError.authenticationFailed
            default:
                break
            }
        }
        return SSHConnectionError.connectionFailed(error.localizedDescription)
    }

    /// shell 启动失败（PTY / shell 请求被拒等）：已是中文错误原样过，
    /// 其余按通道/请求失败翻译。host key 与认证错误不会走到这里
    ///（建连阶段已经抛过）。
    private func mapStartError(_ error: Error) -> Error {
        if error is SSHConnectionError { return error }
        return SSHConnectionError.requestFailed(error.localizedDescription)
    }

    // MARK: exec（流式，不经过缓冲版 executeCommand）

    /// 流式 exec：executeCommandStream 按到达顺序产出 .stdout / .stderr，
    /// 正好还原 v1 的合并顺序与 onOutput 回调；结束时从 CommandFailed 里
    /// 取退出码（非 0 不抛错）。输出只攒在 Data 里逐块追加，不整块进内存
    /// 之外再攒一份——大输出时内存占用与输出本身相当，这是 v1 同款取舍。
    /// 600 秒总超时由 exec 的 TaskGroup 赛跑实现，这里不管。
    private static func runExecStream(
        on client: Citadel.SSHClient,
        command: String,
        onOutput: ((Data) -> Void)?
    ) async throws -> (output: String, exitCode: Int) {
        // inShell: true 显式传：exec 的命令要过远端 shell
        //（多条命令用 ; / && 连接、含管道的复合命令都靠它）；
        // inShell 的默认值未确认，不依赖它。
        let stream = try await client.executeCommandStream(command, environment: [], inShell: true)
        var output = Data()
        var exitCode = 0
        do {
            for try await event in stream {
                switch event {
                case .stdout(var buffer):
                    let chunk = buffer.readData(length: buffer.readableBytes) ?? Data()
                    if !chunk.isEmpty {
                        output.append(chunk)
                        onOutput?(chunk)
                    }
                case .stderr(var buffer):
                    let chunk = buffer.readData(length: buffer.readableBytes) ?? Data()
                    if !chunk.isEmpty {
                        output.append(chunk)
                        onOutput?(chunk)
                    }
                }
            }
        } catch let failed as SSHClient.CommandFailed {
            // 非 0 退出：流以抛错终结，抛错前的 chunk 已全部产出，不丢。
            exitCode = failed.exitCode
        }
        return (String(decoding: output, as: UTF8.self), exitCode)
    }
}
