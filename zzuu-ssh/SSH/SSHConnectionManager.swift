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
import NIOCore
import Logging
import NIOSSH
import SwiftData

/// 服务器连接快照：只读值类型，Sendable（第 4 轮审计 C-06）。
/// Server 是 @Model，归 @MainActor 的 ModelContext 管，不能在后台线程读；
/// 引擎入口先在 MainActor 上把它拍成快照，往下只传快照，不传 @Model。
/// 只有建连需要的字段；显示用的 name 也带上（connect() 的会话标题用）。
private struct ServerSnapshot: Sendable {
    let id: UUID
    let name: String
    let host: String
    let port: Int
    let username: String
    let authMethod: AuthMethod

    /// 必须在 MainActor 上调（读 @Model 的字段）。
    init(_ server: Server) {
        self.id = server.id
        self.name = server.name
        self.host = server.host
        self.port = server.port
        self.username = server.username
        self.authMethod = server.authMethod
    }
}

// MARK: - 错误（中文）

public enum SSHConnectionError: Error, LocalizedError {
    /// 钥匙串里既没有密码也没有私钥。
    case noCredentials
    /// 设备重启后尚未解锁：Keychain 拒绝读取，凭据明明存在却读不到
    ///（第 8 轮 L-01）。不要报成 noCredentials（“请先填写密码”），
    /// 用户会以为凭据丢了。
    case keychainLocked
    /// 私钥解析失败 / 不支持（RSA、加密私钥、SEC1 等），附原因。
    case unsupportedKey(String)
    /// host key 与存过的不同：疑似中间人，拒绝连接。
    /// 带新 key 原文，调用方在用户确认后可直接存下（一步更新，不用先删再重连）。
    case hostKeyMismatch(fingerprint: String, keyString: String)
    /// 从未见过这个 host key：调用方弹确认框，用户确认后存下再重试。
    case unknownHostKey(fingerprint: String, keyString: String)
    /// 认证没通过，附诊断细节（试了哪几种、服务器开放哪几种）。
    /// 只说“密码或私钥不正确”会误导：服务器只开放 keyboard-interactive、
    /// 或根本没开放密码/公钥时，凭据对不对都连不上，必须分清。
    case authenticationFailed(String)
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
        case .keychainLocked:
            return "设备重启后尚未解锁，凭据暂时读不到，解锁后重试"
        case .unsupportedKey(let reason):
            return reason
        case .hostKeyMismatch(let fingerprint, _):
            return "服务器身份变了（host key 指纹 \(fingerprint) 与上次不同），已拒绝连接，请确认不是中间人攻击"
        case .unknownHostKey(let fingerprint, _):
            return "首次连接该服务器（host key 指纹 \(fingerprint)），请确认后继续"
        case .authenticationFailed(let detail):
            return "认证失败：\(detail)"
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
    /// 服务器最近一次告知的可用认证方式（只记我们认得的两种）。
    /// keyboard-interactive 在现用 Citadel / Wellz26 swift-nio-ssh fork
    /// 里没有对应 API（上游 NIOSSH 只支持 password + publicKey，
    /// keyboard-interactive 只是未合并的 PR），availableMethods 里
    /// 也没有它的标志位可查——所以“两种都没开放”时只能如实提示
    /// 可能只开放了 keyboard-interactive，不能断言。
    private var serverOfferedPublicKey = false
    private var serverOfferedPassword = false
    private var sawAvailableMethods = false

    /// 两种方法都试过、已无计可施（manager 据此报“认证失败”而非笼统的连接失败）。
    var exhausted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _exhausted
    }

    /// 认证耗尽时的中文诊断：试了什么、服务器开放什么。
    /// (第 1 轮 #2) 先判“服务器没开放”再判“凭据被拒”：首次回调的
    /// availableMethods 是 .all（NIOSSH 还没拿到服务器回复时的占位），
    /// delegate 可能先按 .all 把私钥/密码 offer 出去，服务器随后回复
    /// 真实可用集（可能两种都没开放）才耗尽——这时报“凭据被拒”会
    /// 误导用户去改密码，真实原因是服务器根本没开放这两种认证。
    var failureDetail: String {
        lock.lock()
        defer { lock.unlock() }
        if sawAvailableMethods && !serverOfferedPublicKey && !serverOfferedPassword {
            return "服务器没有开放密码或公钥认证（可能只开放 keyboard-interactive，本软件暂不支持），凭据对不对都连不上"
        }
        // 手里有的凭据种类服务器一种都没开放（另一种没填）：同样是
        // “没开放”而不是“被拒”，先于 tried 判断。
        let keyUnusable = privateKey != nil && sawAvailableMethods && !serverOfferedPublicKey
        let passwordUnusable = password != nil && sawAvailableMethods && !serverOfferedPassword
        if keyUnusable && password == nil {
            return "服务器没有开放公钥认证，导入的私钥用不上"
        }
        if passwordUnusable && privateKey == nil {
            return "服务器没有开放密码认证（可能只开放 keyboard-interactive，本软件暂不支持）"
        }
        var tried: [String] = []
        if triedPublicKey { tried.append("私钥") }
        if triedPassword { tried.append("密码") }
        if !tried.isEmpty {
            return "\(tried.joined(separator: "和"))已被服务器拒绝，请核对用户名与凭据是否属于这台服务器"
        }
        if keyUnusable {
            return "服务器没有开放公钥认证，导入的私钥用不上"
        }
        if passwordUnusable {
            return "服务器没有开放密码认证（可能只开放 keyboard-interactive，本软件暂不支持）"
        }
        return "没有可尝试的认证方式"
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
        // 第 4 轮审计 C-16：锁内只做“选哪个方法、记 tried 标记”，
        // 把选好的 offer 取出来，解锁后再调 succeed。NSLock 不可重入，
        // NIOSSH 若同步回调用 nextAuthenticationType 会死锁；
        // 与 host key delegate 的写法对齐（锁内只记结论，锁外调 promise）。
        let offer: NIOSSHUserAuthenticationOffer?
        lock.lock()
        sawAvailableMethods = true
        // (第 1 轮 #2) 覆盖而不是 OR：首次回调 availableMethods 是
        // .all 占位，OR 会把“两种都开放”永久记下来，之后服务器回复
        // 真实可用集也改不回来，failureDetail 永远走不到“没开放”
        // 分支。以最后一次（服务器真实回复）为准覆盖。
        serverOfferedPublicKey = availableMethods.contains(.publicKey)
        serverOfferedPassword = availableMethods.contains(.password)
        if let privateKey, !triedPublicKey, availableMethods.contains(.publicKey) {
            triedPublicKey = true
            offer = NIOSSHUserAuthenticationOffer(
                username: username,
                serviceName: "",
                offer: .privateKey(.init(privateKey: privateKey)))
        } else if let password, !triedPassword, availableMethods.contains(.password) {
            triedPassword = true
            offer = NIOSSHUserAuthenticationOffer(
                username: username,
                serviceName: "",
                offer: .password(.init(password: password)))
        } else {
            _exhausted = true
            offer = nil
        }
        lock.unlock()
        nextChallengePromise.succeed(offer)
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
        // 第 3 轮审计 S-06：指纹算不出来就别给“信任”按钮——指纹是信任
        // 对话框里唯一能核对的标识，没它用户无法确认密钥。直接硬失败，
        // 不设 outcome（留 .notEvaluated，mapChainError 会跳过），视图层
        // 按普通连接失败处理，不弹信任框。正常服务器不应走到这里
        //（NIOSSH 给的密钥总能算出指纹）。
        guard let fingerprint = SSHHostKeyFingerprint.fingerprint(ofOpenSSHKeyLine: presented) else {
            validationCompletePromise.fail(SSHConnectionError.connectionFailed("无法验证主机密钥指纹。"))
            return
        }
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
    func connect(server: Server) async throws -> SSHShellSession {
        // 第 4 轮审计 C-06：先在 MainActor 上拍快照，往下只传快照。
        let snapshot = await MainActor.run { ServerSnapshot(server) }
        let client = try await connectCitadelClient(to: snapshot)
        let session = SSHShellSession(title: snapshot.name, client: client)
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
    func openSFTP(server: Server) async throws -> SFTPClient {
        // 第 4 轮审计 C-06：先在 MainActor 上拍快照，往下只传快照。
        let snapshot = await MainActor.run { ServerSnapshot(server) }
        let client = try await connectCitadelClient(to: snapshot)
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
    func exec(
        server: Server,
        command: String,
        onOutput: ((Data) -> Void)? = nil,
        // (第 7 轮 M-04) 超时做成参数，默认 600；后台告警路径传 10，
        // 前台轮询传 30（第 9 轮 M-04 / H-01；第 10 轮 N-03：旧注释写 20 已过期）。
        timeoutSeconds: Int64? = nil
    ) async throws -> (output: String, exitCode: Int) {
        // 第 4 轮审计 C-06：先在 MainActor 上拍快照，往下只传快照。
        let snapshot = await MainActor.run { ServerSnapshot(server) }
        // (第 8 轮 M-07) 超时夹到 1...3600 秒：负数 / 0 / 极大值直达
        // UInt64(...) * 1_000_000_000 会 trap（0 则是“立即超时”，
        // exec 恒失败且文案误导）。调用方目前只传 10（后台）/ 30（前台轮询）
        // / nil，夹取不改变任何现有调用的行为（第 10 轮 N-03：旧注释写 20 已过期）。
        let timeout = min(max(timeoutSeconds ?? Self.execTimeoutSeconds, 1), 3600)
        // (第 8 轮 H-01) 建连也要进同一场赛跑：以前 connect 在 TaskGroup
        // 之前跑，建连时间（每跳 TCP 30 秒 + 握手 10 秒，多跳累加）完全在
        // 超时之外，后台 20 秒超时在死服务器上是摆设，取消也穿不进去。
        // 建连与执行流在同一条子任务链上，不能拆成两个子任务——超时侧赢了
        // 但建连刚好成功时，client 会被关掉而执行流拿到已关的 client
        //（回归检查：H-01 修法 vs C-07 的复核点）。
        // client 只活在这条链里，链结束就关（成功 / 失败 / 取消都关），
        // 外层不再持有它；C-07 的“关 client 终结流”仍在链内做。
        // 需真机验证：Citadel 的 connect 是否响应 Task 取消——若不响应，
        // 超时后 TaskGroup 仍会等建连子任务跑完才退出（与今天的行为相同，
        // 不更差）；若响应，exec 在 timeout 秒内返回 .timeout。
        return try await withThrowingTaskGroup(of: (output: String, exitCode: Int).self) { group in
            group.addTask {
                try Task.checkCancellation()
                let client = try await self.connectCitadelClient(to: snapshot)
                do {
                    // 建连回来后（Citadel 若不响应取消，建连可能在取消后
                    // 仍返回一个 client）：先核对取消再跑流，别让已取消的
                    // 任务又开一条新流；这里抛错时 catch 里会关掉 client。
                    try Task.checkCancellation()
                    let result = try await Self.runExecStream(on: client, command: command, onOutput: onOutput)
                    try? await client.close()
                    return result
                } catch {
                    // 第 4 轮审计 C-07：超时后只 cancelAll 不够——
                    // TaskGroup 退出时会等被取消的子任务跑完，Citadel 流若不响应
                    // 取消，exec 会在超时后继续挂起。关 client 是终结流的可靠手段
                    //（与 SSHShellSession.pump 的做法一致），关完流会结束，
                    // group 才能退出。
                    try? await client.close()
                    throw error
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000_000)
                throw SSHConnectionError.timeout
            }
            do {
                guard let result = try await group.next() else {
                    throw SSHConnectionError.timeout
                }
                group.cancelAll()
                return result
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    // MARK: 供端口转发复用的内部接口（同模块内可见）

    /// 给 PortForwardingService 用：建一条带跳板链的 Citadel 连接，
    /// 调用方持有 client，用完自己 `try? await client.close()`。
    func citadelClient(for server: Server) async throws -> Citadel.SSHClient {
        // 第 4 轮审计 C-06：先在 MainActor 上拍快照，往下只传快照。
        let snapshot = await MainActor.run { ServerSnapshot(server) }
        return try await connectCitadelClient(to: snapshot)
    }

    /// 给 PortForwardingService 用：按 id 读服务器、同一线程内拍快照、再建连。
    /// (第 15 轮 N05) 与 citadelClient(for:) 不同：loadServer 与拍快照在同一
    /// 同步块里完成，不跨 await、不跨线程——Server 对象不出它被读出的线程
    ///（C-06 在 resolveChain 那路已是同款；以前是 startConnection 在
    /// Task.detached 里 loadServer，再进 citadelClient(for:) 到 MainActor 上
    /// 拍快照，对象跨了线程）。读不到时报“服务器已被删除”，与原来 startConnection
    /// 里的报错一字相同，catch 里关 pendingClient 的口径不变。
    func citadelClient(forServerID id: UUID) async throws -> Citadel.SSHClient {
        guard let server = Self.loadServer(id: id) else {
            throw SSHConnectionError.connectionFailed("服务器已被删除")
        }
        return try await connectCitadelClient(to: ServerSnapshot(server))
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
    /// (第 1 轮高 #1) 带上本跳身份（name/host/port）：跳板跳的 host key /
    /// 认证失败必须能报出是哪一跳，调用方只拿得到目标服务器的信息，
    /// 不带身份会把跳板机的密钥误存到目标服务器名下（见 mapChainError）。
    private struct HopSettings {
        let settings: SSHClientSettings
        let hostKeyDelegate: SSHHostKeyDelegate
        let authDelegate: SSHUserAuthDelegate
        let name: String
        let host: String
        let port: Int
    }

    private func makeSettings(for snapshot: ServerSnapshot) throws -> HopSettings {
        let (password, privateKey) = try credentials(for: snapshot)
        let authDelegate = SSHUserAuthDelegate(username: snapshot.username, password: password, privateKey: privateKey)
        let hostKeyDelegate = SSHHostKeyDelegate(
            knownKey: HostKeyStore.shared.knownKey(forHost: snapshot.host, port: snapshot.port))
        // authenticationMethod 闭包每次调用都包同一个 delegate（见文件头注释）。
        // v3 CI 核对：闭包被调多次时 delegate 状态是否如预期（重连 .never，不应再调）。
        var settings = SSHClientSettings(
            host: snapshot.host,
            port: snapshot.port,
            authenticationMethod: { SSHAuthenticationMethod.custom(authDelegate) },
            hostKeyValidator: .custom(hostKeyDelegate)
        )
        // 算法集必须用 .all，不能用默认 SSHAlgorithms()（2026-12-22
        // 真机两台连不上后核 Citadel 0.12.1 + Wellz26 fork 0.3.4 源码）：
        // 默认集只有 AES128/256-GCM 传输、ECDH/curve25519 密钥交换、
        // ed25519/ECDSA 主机密钥——没有 RSA 主机密钥、没有 DH、没有
        // CTR 加密。服务器若只开放 RSA 主机密钥 / DH group14 /
        // aes-ctr（不少 VPS 镜像与加固配置如此），握手协商无交集，
        // 服务器直接断开，报错只有 ClientHandshakeHandler.Disconnected，
        // 别的 SSH 工具却能连。RSA 私钥认证同样依赖 .all 注册 RSA
        // 公钥/签名算法，没注册时 RSA 钥匙 offer 出去服务器不认。
        // .all 在默认集上追加 AES128CTR、DH group14 (SHA1/SHA256)、
        // RSA（Citadel Client.swift SSHAlgorithms.all 实读）；追加项
        // 排在默认强算法之后，现代服务器仍先协商 GCM/curve25519，
        // 只在无交集时才落到兼容算法。注意 RSA 签名仍是 ssh-rsa
        // (SHA1)，现代 OpenSSH 默认拒收 SHA1 签名，RSA 私钥连新
        // 服务器可能仍被拒——那是库的限制，密码/ed25519 不受影响。
        settings.algorithms = .all
        return HopSettings(settings: settings, hostKeyDelegate: hostKeyDelegate, authDelegate: authDelegate,
                           name: snapshot.name, host: snapshot.host, port: snapshot.port)
    }

    /// 读凭据：密码登录只读密码；私钥登录解析私钥（失败直接报清楚），
    /// 再顺带读密码当第二手（私钥先试、密码后试）。
    private func credentials(for snapshot: ServerSnapshot) throws -> (password: String?, privateKey: NIOSSHPrivateKey?) {
        let password: String?
        var privateKey: NIOSSHPrivateKey?

        switch snapshot.authMethod {
        case .password:
            password = KeychainStore.shared.password(for: snapshot.id)
        case .privateKey:
            // 有私钥先试公钥：解析失败直接报清楚（导入时已规范化为未加密
            // OpenSSH PEM，含 RSA；旧 Keychain PEM 同样走全格式解析）。
            if let pem = KeychainStore.shared.privateKeyPEM(for: snapshot.id) {
                do {
                    privateKey = try OpenSSHKeyParser.parse(pem)
                } catch {
                    // (第 1 轮 #8) 全部解析错误都转 unsupportedKey：
                    // 只 catch OpenSSHKeyError 时，其它错误（NIOSSH
                    // 构造私钥抛的错等）会原样冒泡，调用方按连接失败
                    // 显示英文原始错误，用户不知道是钥匙的问题。
                    let reason = (error as? OpenSSHKeyError)?.localizedDescription
                        ?? "私钥解析失败：\(error.localizedDescription)"
                    throw SSHConnectionError.unsupportedKey(reason)
                }
            }
            // 公钥之后再试密码（钥匙串里有密码时才有这一手）。
            password = KeychainStore.shared.password(for: snapshot.id)
        }

        guard password != nil || privateKey != nil else {
            // (第 8 轮 L-01) 凭据读不到时先分清是“没填”还是“设备未解锁”：
            // 重启后首次解锁前 Keychain 拒绝读取，报“没填密码”会误导用户
            // 以为凭据丢了；后台路径上仍是静默跳过（fetchOnce 失败 → 不告警）。
            if KeychainStore.shared.isLocked(for: snapshot.id) {
                throw SSHConnectionError.keychainLocked
            }
            throw SSHConnectionError.noCredentials
        }
        return (password, privateKey)
    }

    /// 解析跳板链：id → Server；链里缺失的（服务器已被删）直接报错，
    /// 不跳过、不静默直连目标。
    private func resolveChain(_ chain: [UUID], target: ServerSnapshot) throws -> [ServerSnapshot] {
        // (第 12 轮 R12-N07) 链太长直接报错：每跳最坏 30 秒建连 + 10 秒握手，
        // 5 跳死链路能把 connect/openSFTP 挂起几分钟，且 openSFTP 不响应取消
        //（第 10 轮已注明）。上限 3 跳；connect/openSFTP 的总超时是另一回事，
        // 留待第 13 轮状态机专场定方案，不要顺手包 TaskGroup。
        guard chain.count <= 3 else {
            throw SSHConnectionError.connectionFailed("跳板链太长，最多支持 3 跳")
        }
        var hops: [ServerSnapshot] = []
        for hopID in chain {
            guard hopID != target.id else { continue }
            guard let hop = Self.loadServer(id: hopID) else {
                throw SSHConnectionError.connectionFailed("跳板机已被删除，请在跳板机设置里重新选择")
            }
            // 第 4 轮审计 C-06：跳板机是 loadServer 现建的独立 context
            // 读出来的，同步转快照（同一线程内读完，不跨 await），
            // 不带 Server 对象往下走。
            hops.append(ServerSnapshot(hop))
        }
        return hops
    }

    /// 建连：无跳板时直连；有跳板时先连第一跳，再逐跳 jump 到目标。
    /// 每跳的 connectTimeout 都是 Citadel 默认的 30 秒（settings 未改），
    /// 握手另有 Citadel 内置的 10 秒登录超时（ClientHandshakeHandler，
    /// ae8562f ClientSession.swift L239–245 实读）；v1 的“总 30 秒”语义
    /// 在多跳下不再是单次上限，见汇报。
    /// 失败时按各跳 delegate 的结论翻译错误（见 mapChainError）。
    private func connectCitadelClient(to snapshot: ServerSnapshot) async throws -> Citadel.SSHClient {
        // (第 8 轮 H-01) 调用方取消后别再开始一次注定作废的建连
        //（exec 的建连链里已有检查，这里是 connect / openSFTP / 端口转发
        // 共用的入口，补一道同样的一行检查）。
        try Task.checkCancellation()
        let chain = await JumpHostStore.shared.chain(for: snapshot.id)
        let hops = try resolveChain(chain, target: snapshot)
        let prepared = try (hops + [snapshot]).map(makeSettings(for:))
        // (第 13 轮 N01) client 提在 do 块外：中途某跳 jump 失败时 catch 里
        // 要关掉已连上的前一跳 client；放 do 块里 catch 够不到它，会漏一条
        // 连接（调用方拿不到它，manager 也不持有它）。关法与 openSFTP 的
        // 失败路径同款（detached 关，不阻塞抛错路径）。
        var client: Citadel.SSHClient?
        do {
            var connecting = try await Citadel.SSHClient.connect(to: prepared[0].settings)
            client = connecting
            for hop in prepared.dropFirst() {
                connecting = try await connecting.jump(to: hop.settings)
                // 每跳成功都更新：中途某跳失败时 catch 要关的是最新那个
                // live client，只在循环结束后赋值的话失败时读到的是 nil。
                client = connecting
            }
            return connecting
        } catch {
            if let client {
                Task { try? await client.close() }
            }
            throw mapChainError(error, prepared: prepared)
        }
    }

    /// host key 结论优先：握手失败时 Citadel/NIO 只给一个笼统的错误，
    /// 真正的原因（未知 / 变了 / 认证耗尽）记在 delegate 里，这里还原出来。
    /// 多跳时按跳的顺序查：先命中的 host key 结论先报。
    ///
    /// (第 1 轮高 #1) 跳板跳（非最后一跳）的 host key 结论不能走
    /// unknownHostKey / hostKeyMismatch 两个 case：调用方只认目标
    /// 服务器，会把跳板机的 key 存到目标 host:port 名下，下次直连
    /// 目标就误报“密钥变了”，且跳板机永远确认不下来、每次都卡。
    /// 错误 case 的关联值里还没有 host/port（加了会改调用方文件，
    /// 不在本轮范围），manager 侧先把跳板跳降级为带身份的
    /// connectionFailed：写明是哪台跳板机、指纹多少、请先直连它
    /// 确认；绝不弹会误存的信任框。目标跳（最后一跳）保持原 case，
    /// 调用方保存口径不变。待调用方能按错误里的 host/port 保存后，
    /// 再把跳板跳也恢复成可确认的 case。
    private func mapChainError(_ error: Error, prepared: [HopSettings]) -> Error {
        for (index, hop) in prepared.enumerated() {
            let isTarget = index == prepared.count - 1
            switch hop.hostKeyDelegate.outcome {
            case .mismatch(let fingerprint, let keyString):
                if isTarget {
                    return SSHConnectionError.hostKeyMismatch(fingerprint: fingerprint, keyString: keyString)
                }
                return SSHConnectionError.connectionFailed(
                    "跳板机「\(hop.name)」（\(hop.host):\(hop.port)）的 host key 已变化（新指纹 \(fingerprint)），已拒绝连接。请先直连该跳板机核对指纹，确认无误后再经它连接目标服务器")
            case .unknown(let fingerprint, let keyString):
                if isTarget {
                    return SSHConnectionError.unknownHostKey(fingerprint: fingerprint, keyString: keyString)
                }
                return SSHConnectionError.connectionFailed(
                    "跳板机「\(hop.name)」（\(hop.host):\(hop.port)）是首次连接，host key 指纹 \(fingerprint) 尚未确认。请先直连该跳板机确认指纹，再经它连接目标服务器")
            case .trusted, .notEvaluated:
                break
            }
        }
        if error is SSHConnectionError { return error }
        if let (index, hop) = prepared.enumerated().first(where: { $0.element.authDelegate.exhausted }) {
            return SSHConnectionError.authenticationFailed(
                authFailureDetail(hop: hop, isTarget: index == prepared.count - 1))
        }
        // Citadel 认证耗尽时抛 SSHClientError.allAuthenticationOptionsFailed
        //（Errors.swift ae8562f 实读，SSHClientError 未声明 Equatable，
        // 这里用 switch 不用 ==）；delegate 的 exhausted 是主判断，
        // 这里是 Citadel 错误原样透传上来的第二道。
        if let clientError = error as? SSHClientError {
            switch clientError {
            case .allAuthenticationOptionsFailed:
                // 优先报真正耗尽的那一跳（可能是跳板机），没有标记时
                // 才退回最后一跳（目标）的诊断，不再默认第一跳。
                if let (index, hop) = prepared.enumerated().first(where: { $0.element.authDelegate.exhausted }) {
                    return SSHConnectionError.authenticationFailed(
                        authFailureDetail(hop: hop, isTarget: index == prepared.count - 1))
                }
                let detail = prepared.last?.authDelegate.failureDetail ?? "密码或私钥不正确"
                return SSHConnectionError.authenticationFailed(detail)
            default:
                break
            }
        }
        return SSHConnectionError.connectionFailed(Self.describeTransportError(error, stage: .handshake))
    }

    /// 认证失败文案带跳身份：跳板跳失败时写明是哪台跳板机，
    /// 不让用户去改目标服务器的凭据。
    private func authFailureDetail(hop: HopSettings, isTarget: Bool) -> String {
        let detail = hop.authDelegate.failureDetail
        guard !isTarget else { return detail }
        return "跳板机「\(hop.name)」（\(hop.host):\(hop.port)）：\(detail)"
    }

    /// 传输错误发生的阶段：同一类底层错误（被断开 / 超时）在不同
    /// 阶段含义完全不同，文案必须分开（第 3 轮 M02）。
    enum TransportErrorStage {
        /// 建连 / 握手 / 认证阶段。
        case handshake
        /// 认证已通过、开 PTY/shell 通道阶段。
        case shellStart
        /// shell 已开、会话进行中被断。
        case established
    }

    /// 把 NIO/Citadel 的英文错误翻成能看懂的中文 + 原始描述。
    /// 只按错误文本分类（不依赖未核实的错误类型 API）：分不清就给
    /// 中文兜底 + 清理过的原始描述，至少真机截图能看出卡在哪一层，
    /// 不再只剩“已断开”或英文原文（第 10 轮 M03）。
    static func describeTransportError(_ error: Error, stage: TransportErrorStage = .handshake) -> String {
        let raw = cleanedRawDescription(error)
        let text = ("\(error) " + error.localizedDescription).lowercased()
        // Citadel 握手被断：ClientHandshakeHandler.Disconnected 是个
        // 空 struct 错误，localizedDescription 会带 "unknown context
        // at $地址" 这种无意义文本，绝不能原样甩给用户。
        if text.contains("clienthandshakehandler") || text.contains("disconnected") {
            switch stage {
            case .handshake:
                // 握手阶段被服务器断开的常见原因：算法无交集（已用
                // SSHAlgorithms.all 放宽）、服务器只开放
                // keyboard-interactive、连接被限流/封禁。
                return "握手阶段被服务器断开：可能是服务器算法/认证方式与本软件不兼容，或连接被服务器限流，稍后重试；其他工具能连时请把这句截图反馈"
            case .shellStart:
                return "shell 通道被服务器关闭（服务器可能禁止交互式 shell 或账号受限）"
            case .established:
                // (第 3 轮 M02) 会话中途断线不能用握手文案：算法/认证
                // 早已协商成功，问题是网络中断或服务器主动关闭。
                return "连接已被服务器断开（网络中断或服务器主动关闭），可重连"
            }
        }
        if text.contains("connecttimeout") || text.contains("timed out") || text.contains("timeout") {
            switch stage {
            case .handshake:
                // Citadel 握手+认证有写死的 10 秒上限（ClientSession.swift
                // ClientHandshakeHandler loginTimeout: .seconds(10)，无可配
                // 入口，0.12.1 源码实读）：慢服务器/高延迟会在这里超时，
                // 与 TCP 连接超时（30 秒）不是一回事，文案分开说。
                return "等待服务器响应超时（握手与认证须在 10 秒内完成，慢服务器或网络延迟高时会超时，可重试）"
            case .shellStart:
                return "等待服务器开启 shell 超时，可重试"
            case .established:
                return "等待服务器响应超时，连接可能已中断，可重连"
            }
        }
        if text.contains("connectionrefused") || text.contains("connection refused") {
            return "服务器拒绝连接，端口可能没开或防火墙拦截（原始错误：\(raw)）"
        }
        if text.contains("ioOnClosedChannel".lowercased()) || text.contains("alreadyclosed")
            || text.contains("channel closed") || text.contains("connection closed")
            || text.contains("connection reset") || text.contains("eof") {
            switch stage {
            case .handshake:
                return "连接被服务器关闭（原始错误：\(raw)）"
            case .shellStart:
                return "shell 通道被服务器关闭（原始错误：\(raw)）"
            case .established:
                return "连接被服务器关闭（网络中断或服务器主动关闭，原始错误：\(raw)）"
            }
        }
        if text.contains("no route") || text.contains("host unreachable")
            || text.contains("network unreachable") || text.contains("dns")
            || text.contains("nodename") || text.contains("name or service not known") {
            return "网络或域名解析不通（原始错误：\(raw)）"
        }
        // (第 10 轮 M03) 兜底也必须是中文：以前直接 return 英文原文，
        // 用户只看到一串看不懂的英文。原始描述保留在括号里供截图定位，
        // 但已过滤 unknown context 等无意义尾巴。
        switch stage {
        case .handshake:
            return "连接出现异常，服务器未给出具体原因（原始错误：\(raw)）"
        case .shellStart:
            return "shell 启动出现异常，服务器未给出具体原因（原始错误：\(raw)）"
        case .established:
            return "连接中断，服务器未给出具体原因（原始错误：\(raw)）"
        }
    }

    /// 清理原始错误描述（第 10 轮 M03）：去掉 "unknown context at
    /// $地址" 这类 Swift 运行时尾巴与首尾标点；清理后为空时给
    /// “未知错误”，不把空串或地址甩给用户。
    private static func cleanedRawDescription(_ error: Error) -> String {
        var raw = error.localizedDescription
        if let range = raw.range(of: "unknown context", options: .caseInsensitive) {
            raw = String(raw[..<range.lowerBound])
        }
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = raw.last, ".,;:".contains(last) {
            raw.removeLast()
            raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw.isEmpty ? "未知错误" : raw
    }

    /// shell 启动失败（PTY / shell 请求被拒等）：已是中文错误原样过，
    /// 其余按通道/请求失败翻译。host key 与认证错误不会走到这里
    ///（建连阶段已经抛过）。
    private func mapStartError(_ error: Error) -> Error {
        if error is SSHConnectionError { return error }
        // shell 启动失败单独标明阶段：认证已通过、卡在 PTY/shell 请求，
        // 与“认证失败”“网络不通”是三回事，文案不能混。
        return SSHConnectionError.requestFailed(
            "认证已通过，但 shell 启动失败（PTY/shell 请求被拒或通道被关）：\(Self.describeTransportError(error, stage: .shellStart))")
    }

    // MARK: exec（流式，不经过缓冲版 executeCommand）

    /// 流式 exec：executeCommandStream 按到达顺序产出 .stdout / .stderr，
    /// 正好还原 v1 的合并顺序与 onOutput 回调；结束时从 CommandFailed 里
    /// 取退出码（非 0 不抛错）。输出只攒在 Data 里逐块追加，不整块进内存
    /// 之外再攒一份——大输出时内存占用与输出本身相当，这是 v1 同款取舍。
    /// 600 秒总超时由 exec 的 TaskGroup 赛跑实现，这里不管。
    /// (第 8 轮 L-08) 累积输出上限 1MB：exec 是通用入口，服务端输出异常大
    ///（如进程数极多的 ps）时按输出本身占内存；超了只记截断、不再往 Data
    /// 里攒，但流继续消费（退出码仍要取），onOutput 实时回调也不受影响。
    private static let maxOutputBytes = 1_048_576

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
        var truncated = false
        do {
            for try await event in stream {
                switch event {
                case .stdout(var buffer):
                    let chunk = buffer.readData(length: buffer.readableBytes) ?? Data()
                    if !chunk.isEmpty {
                        if output.count < Self.maxOutputBytes {
                            let remaining = Self.maxOutputBytes - output.count
                            if chunk.count > remaining { truncated = true }
                            output.append(contentsOf: chunk.prefix(remaining))
                        } else {
                            truncated = true
                        }
                        onOutput?(chunk)
                    }
                case .stderr(var buffer):
                    let chunk = buffer.readData(length: buffer.readableBytes) ?? Data()
                    if !chunk.isEmpty {
                        if output.count < Self.maxOutputBytes {
                            let remaining = Self.maxOutputBytes - output.count
                            if chunk.count > remaining { truncated = true }
                            output.append(contentsOf: chunk.prefix(remaining))
                        } else {
                            truncated = true
                        }
                        onOutput?(chunk)
                    }
                }
            }
        } catch let failed as SSHClient.CommandFailed {
            // 非 0 退出：流以抛错终结，抛错前的 chunk 已全部产出，不丢。
            exitCode = failed.exitCode
        }
        if truncated {
            // 尾注只追加在返回串末尾：状态解析只认 __ZZUU__ 标记段，
            // 尾注不影响它；快捷安装的用户能看到输出被截断了。
            output.append(Data("\n…（输出过长，已截断，只保留前 1MB）".utf8))
        }
        return (String(decoding: output, as: UTF8.self), exitCode)
    }
}
