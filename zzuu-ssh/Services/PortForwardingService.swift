//  zzuu-ssh — 本地端口转发（SSH 本地转发，Local Forwarding）
//
//  形态：一条转发 = 本地监听一个端口 + 一条 SSH 连接 + 每条本地连接
//  对应一条 Citadel `createDirectTCPIPChannel` 到远端 host:port。
//  只做本地转发（-L）；反向转发（-R）Citadel 的 createRemotePortForward
//  未在源码中核实到，不做。
//
//  架构：
//  - `NWListener`（只绑 127.0.0.1）收本地连接；
//  - 每条本地连接：`SSHConnectionManager.citadelClient(forServerID:)` 建一条
//    SSH 连接（复用跳板链），再 `createDirectTCPIPChannel` 开一条通道；
//  - 双向桥 `ForwardConnection`：NWConnection.receive 递归收 → 写 NIO
//    Channel；NIO 侧 `ForwardToNWHandler.channelRead` → NWConnection.send。
//    任一端关/错，整条桥关。
//
//  线程模型：service 是 @MainActor（UI 状态）；桥与 handler 跑在
//  NIO event loop / NWConnection 的回调队列上，closed 标志用 NSLock 守。
//  规则持久化在 UserDefaults JSON（key 见下），独立于 ServerStore。

import Citadel
import Foundation
import Network
import NIO
import NIOSSH
import SwiftUI

/// 一条本地端口转发规则。
public struct PortForwardRule: Identifiable, Codable, Equatable {
    public var id: UUID
    /// 所属服务器（SSH 连接的目标；跳板链按这台服务器的链走）。
    public var serverID: UUID
    /// 显示名；为空时 UI 显示自动生成的 `127.0.0.1:本地 → 远端:端口`。
    public var name: String
    /// 本地监听端口（1–65535）。
    public var localPort: Int
    /// 远端地址（默认 localhost；相对 SSH 服务器解析）。
    public var remoteHost: String
    /// 远端端口（1–65535）。
    public var remotePort: Int
    /// 启用开关（新建规则默认开：建完即启动，失败时错误进 lastErrors）。
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        serverID: UUID,
        name: String = "",
        localPort: Int,
        remoteHost: String = "localhost",
        remotePort: Int,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.serverID = serverID
        self.name = name
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.isEnabled = isEnabled
    }

    /// 空名时的自动显示：`127.0.0.1:本地 → 远端:端口`。
    public var displayName: String {
        name.isEmpty ? "127.0.0.1:\(localPort) → \(remoteHost):\(remotePort)" : name
    }
}

// MARK: - 桥：一对 NWConnection + NIO Channel 的双向转发

/// 一条本地连接对应的桥：持 NWConnection 与 NIO Channel，任一端关/错
/// 就把两端都关掉。`@unchecked Sendable`：closed 标志在 NSLock 后面，
/// 其余字段只在桥建立后读。
private final class ForwardConnection: @unchecked Sendable {

    let nwConnection: NWConnection
    let channel: Channel
    /// (审计 H01) 桥关闭时回调一次：从 RunningForward 摘除本桥、
    /// 摘除并关掉它独占的那条 SSH 连接。以前桥关了只是两端断开，
    /// bridge 与 client 一直攒在 RunningForward 里到规则停止才清，
    /// 长开规则 + 频繁短连接会攒出一堆闲置 SSH 连接。
    private let onClose: ((ForwardConnection) -> Void)?
    private let lock = NSLock()
    private var closed = false

    init(
        nwConnection: NWConnection,
        channel: Channel,
        onClose: ((ForwardConnection) -> Void)? = nil
    ) {
        self.nwConnection = nwConnection
        self.channel = channel
        self.onClose = onClose
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    /// 关两端（幂等）：NWConnection.cancel + Channel.close，
    /// 再回调 onClose 摘除并关 SSH 连接（只回调一次）。
    func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        lock.unlock()
        nwConnection.cancel()
        channel.close(promise: nil)
        onClose?(self)
    }
}

/// NIO 侧入站 handler：通道收到数据 → 发给 NWConnection；
/// 通道关/错 → 关整条桥。
private final class ForwardToNWHandler: ChannelInboundHandler, @unchecked Sendable {

    typealias InboundIn = ByteBuffer

    private weak var bridge: ForwardConnection?

    init(bridge: ForwardConnection? = nil) {
        self.bridge = bridge
    }

    /// 桥建好后把自己挂到 handler 上（channel 建好时 bridge 才存在，
    /// 所以 initialize 里先挂一个占位，再补挂——见 startConnection 的注释）。
    func attach(_ bridge: ForwardConnection) {
        self.bridge = bridge
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard let bridge, !bridge.isClosed else {
            // 桥还没挂上/已关：数据无处可去，关通道别让它悬着。
            if bridge == nil { context.close(promise: nil) }
            return
        }
        var buffer = unwrapInboundIn(data)
        guard let bytes = buffer.readData(length: buffer.readableBytes), !bytes.isEmpty else { return }
        bridge.nwConnection.send(content: bytes, completion: .contentProcessed { [weak bridge] error in
            if error != nil { bridge?.close() }
        })
    }

    func channelInactive(context: ChannelHandlerContext) {
        bridge?.close()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        bridge?.close()
        context.fireErrorCaught(error)
    }
}

// MARK: - 服务

/// 端口转发服务：规则增删改查 + 启停，状态供 PortForwardingView 显示。
/// `@Observable @MainActor`，视图直接读；`shared` 供视图层调用。
@Observable
@MainActor
public final class PortForwardingService {

    public static let shared = PortForwardingService()

    /// UserDefaults key（与 Keychain 的 service 同前缀，别改）。
    private static let storageKey = "me.zzuu.zzuu-ssh.portForwardRules"

    /// 全部规则（持久化）。
    private(set) var rules: [PortForwardRule] = [] {
        didSet { persist() }
    }

    /// 正在运行的规则 id。
    private(set) var runningIDs: Set<UUID> = []

    /// 最近一次启动/运行失败的错误文案（按规则 id；成功启动后清除）。
    private(set) var lastErrors: [UUID: String] = [:]

    /// 运行中的实例：规则 id → 监听器 + 它的 SSH 连接们。
    /// 每条本地连接一条 SSH 连接（复用跳板链），连接列表记在这里，
    /// 停规则时逐条关。
    private var running: [UUID: RunningForward] = [:]

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([PortForwardRule].self, from: data) {
            rules = decoded
        }
    }

    // MARK: 规则增删改

    /// 新建规则：默认启用，建完即启动（失败时错误进 lastErrors，不弹框）。
    func addRule(_ rule: PortForwardRule) {
        rules.append(rule)
        if rule.isEnabled {
            start(rule: rule)
        }
    }

    func updateRule(_ rule: PortForwardRule) {
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        let wasRunning = runningIDs.contains(rule.id)
        rules[index] = rule
        if wasRunning {
            stop(ruleID: rule.id)
            if rule.isEnabled { start(rule: rule) }
        } else if rule.isEnabled {
            start(rule: rule)
        }
    }

    func deleteRule(id: UUID) {
        stop(ruleID: id)
        rules.removeAll { $0.id == id }
        lastErrors.removeValue(forKey: id)
    }

    /// 开关：开即启动，关即停止。
    func toggle(_ rule: PortForwardRule) {
        var updated = rule
        updated.isEnabled.toggle()
        updateRule(updated)
    }

    // MARK: 启停

    /// 启动一条规则：建 NWListener 绑 127.0.0.1:localPort。
    /// 监听失败（端口被占等）时错误进 lastErrors，不抛错（UI 只显示状态）。
    func start(rule: PortForwardRule) {
        guard running[rule.id] == nil else { return }
        guard (1...65_535).contains(rule.localPort),
              let port = NWEndpoint.Port(rawValue: UInt16(rule.localPort)) else {
            lastErrors[rule.id] = "本地端口无效：\(rule.localPort)"
            return
        }
        guard (1...65_535).contains(rule.remotePort),
              !rule.remoteHost.trimmingCharacters(in: .whitespaces).isEmpty else {
            lastErrors[rule.id] = "远端地址或端口无效：\(rule.remoteHost):\(rule.remotePort)"
            return
        }
        // 只绑回环：requiredLocalEndpoint 把监听地址钉在 127.0.0.1，
        // 不对外暴露本机端口。v3 CI / 真机核对：该约束在 NWListener 上
        // 是否确实只绑回环（若无效，须换别的只绑回环写法），见任务汇报。
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            lastErrors[rule.id] = "监听 \(rule.localPort) 失败：\(error.localizedDescription)"
            return
        }
        let forward = RunningForward(rule: rule, listener: listener)
        running[rule.id] = forward
        runningIDs.insert(rule.id)
        lastErrors.removeValue(forKey: rule.id)
        listener.stateUpdateHandler = { [weak self, weak forward] state in
            guard let self, let forward else { return }
            Task { @MainActor in
                // (审计 H02) 只处理“当前这一代”监听器的状态：stop 后立刻
                // 重启同一规则时，旧监听器的 cancelled/failed 迟到，
                // 不能把新一代的 running 标记清掉或把新一代停掉。
                guard self.running[rule.id] === forward else { return }
                switch state {
                case .failed(let error):
                    self.lastErrors[rule.id] = "监听失败：\(error.localizedDescription)"
                    self.stop(ruleID: rule.id)
                case .cancelled:
                    // (审计 H02) 监听器被取消（非 stop 路径）也要清干净：
                    // 摘掉 running、关名下桥与连接，不只清 runningIDs
                    // 留一个“不在运行表里却还占着连接”的僵尸。
                    self.running.removeValue(forKey: rule.id)
                    self.runningIDs.remove(rule.id)
                    forward.closeAll()
                default:
                    break
                }
            }
        }
        listener.newConnectionHandler = { [weak self, weak forward] connection in
            guard let self, let forward else { return }
            Task { @MainActor in
                self.startConnection(forward: forward, nwConnection: connection)
            }
        }
        listener.start(queue: .global(qos: .utility))
    }

    /// 停止一条规则：停监听 + 关它名下所有 SSH 连接与通道。
    func stop(ruleID: UUID) {
        guard let forward = running.removeValue(forKey: ruleID) else {
            runningIDs.remove(ruleID)
            return
        }
        forward.listener.cancel()
        forward.closeAll()
        runningIDs.remove(ruleID)
    }

    /// 全部停止（App 退出 / 设置页离开时用）。
    func stopAll() {
        // (第 15 轮 N03) 遍历前先快照 keys：stop 里调 removeValue 改字典，
        // 边遍历边改会跳过条目或触发迭代检查（与 R12-N03 的 prune 同款）。
        for id in Array(running.keys) {
            stop(ruleID: id)
        }
    }

    // MARK: 一条本地连接

    /// 本地来了新连接：建 SSH 连接（复用跳板链）+ 开 direct-tcpip 通道，
    /// 再把两端桥起来。失败时只关这条本地连接，不影响监听器与其他连接。
    private func startConnection(forward: RunningForward, nwConnection: NWConnection) {
        // (审计 H02) 规则已停就别再为这条本地连接建 SSH 连接。
        guard !forward.isClosed else {
            nwConnection.cancel()
            return
        }
        let rule = forward.rule
        nwConnection.stateUpdateHandler = { [weak nwConnection] state in
            if case .failed = state { nwConnection?.cancel() }
        }
        nwConnection.start(queue: .global(qos: .utility))
        Task.detached(priority: .utility) { [weak forward] in
            guard let forward else {
                nwConnection.cancel()
                return
            }
            // 第 4 轮审计 C-08：bridge 在 initialize 闭包里建（见下），
            // 声明在 do 外，失败时 catch 里能关掉它。
            var bridge: ForwardConnection?
            // (第 8 轮 L-12) 刚建的 SSH 连接也记下来：createDirectTCPIPChannel
            // 失败时 catch 里要关掉它（见下），否则它滞留在 forward.clients
            // 里、等规则停止才关。
            var pendingClient: Citadel.SSHClient?
            do {
                // (第 15 轮 N05) 改走 citadelClient(forServerID:)：loadServer 与
                // 拍快照在同一线程内完成，不跨线程读 @Model（见 SSHConnectionManager）。
                let client = try await SSHConnectionManager.shared.citadelClient(forServerID: rule.serverID)
                pendingClient = client
                // (审计 H02) 建连期间规则可能已被 stop：在途连接要守卫，
                // 已关就立刻关掉刚建的 SSH 连接，不登记、不开通道。
                guard forward.addClient(client) else {
                    nwConnection.cancel()
                    Task { try? await client.close() }
                    return
                }
                let handler = ForwardToNWHandler()
                // DirectTCPIP 的用法照 jump(to:) 内部的写法
                //（Client.swift L221–244 实读，ae8562f）：
                // targetHost/targetPort 为目标机，originatorAddress 为
                // 本地发起端（jump 里写死 fe80::1:22，这里写真实的本地端）。
                // 第 4 轮审计 C-08：bridge 在 initialize 闭包里建、立刻 attach。
                // initialize 在通道激活前同步跑，channelRead 再早也拿得到
                // bridge，不会丢首包；以前是 createDirectTCPIPChannel 返回后
                // 才 attach，激活后、attach 前到达的首包会被
                // `guard let bridge else { return }` 丢掉。attach 在 initialize
                // 里跑（event loop 线程），与 channelRead 同线程，跨线程无锁
                // 读写的竞态也消失。需 CI 编译验证（initialize 闭包捕获可变
                // bridge 变量的 Sendable 标注）。
                let channel = try await client.createDirectTCPIPChannel(using: SSHChannelType.DirectTCPIP(
                    targetHost: rule.remoteHost,
                    targetPort: rule.remotePort,
                    originatorAddress: try SocketAddress(ipAddress: "127.0.0.1", port: rule.localPort)
                )) { channel in
                    // initialize：通道已装 DataToBufferCodec（Citadel 内部），
                    // handler 直接读写 ByteBuffer。
                    // 已核实（Citadel 0.12.1）：initialize 闭包是
                    // (Channel) -> EventLoopFuture<Void>，同步加 handler、
                    // 返回已完成的 future 即可。
                    // (审计 H01) onClose：桥关时从 forward 摘除本桥、
                    // 摘除并关掉这条桥独占的 SSH 连接，不等规则停止。
                    let b = ForwardConnection(nwConnection: nwConnection, channel: channel) { [weak forward] bridge in
                        forward?.removeBridge(bridge)
                        forward?.removeClient(client)
                        Task { try? await client.close() }
                    }
                    bridge = b
                    handler.attach(b)
                    return channel.pipeline.addHandler(handler)
                }
                guard let createdBridge = bridge else {
                    // 通道建好了但 initialize 没跑（不应发生）：关掉，防泄漏。
                    nwConnection.cancel()
                    throw SSHConnectionError.connectionFailed("端口转发通道初始化失败。")
                }
                // (审计 H02) 开通道期间规则被 stop：addBridge 拒绝登记，
                // 关桥（onClose 会摘除并关 SSH 连接），不留孤儿桥。
                guard forward.addBridge(createdBridge) else {
                    createdBridge.close()
                    nwConnection.cancel()
                    return
                }
                // NW → SSH：递归收，收到就写通道；收失败/关就关桥。
                Self.pumpNWToSSH(bridge: createdBridge)
            } catch {
                // initialize 里建好的 bridge（若有）一并关掉。
                bridge?.close()
                // (第 8 轮 L-12) 通道没建起来时，刚建的 SSH 连接也要关掉并
                // 从 forward.clients 里摘掉，否则滞留到规则停止才关；高频
                // 失败（目标端口持续拒绝）时会攒出一堆闲置 SSH 连接。
                // bridge 已建好时不走这里：上面 bridge.close() 的 onClose
                // 已摘除并关掉 client（审计 H01）。
                if bridge == nil, let failedClient = pendingClient {
                    forward.removeClient(failedClient)
                    Task { try? await failedClient.close() }
                }
                await MainActor.run {
                    // 只记最近一次错误：监听器本身还活着，下一条连接仍可试。
                    // 规则已停/已重启新一代时不写，免得停掉的规则还挂着错、
                    // 或旧一代的错盖到新一代头上。
                    if self.running[rule.id] === forward {
                        self.lastErrors[rule.id] = "转发失败：\(error.localizedDescription)"
                    }
                }
                nwConnection.cancel()
            }
        }
    }

    /// NWConnection → NIO Channel 的递归接收泵。
    private nonisolated static func pumpNWToSSH(bridge: ForwardConnection) {
        bridge.nwConnection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            // 桥已关就不再往已关的通道写、也不再递归收。
            guard !bridge.isClosed else { return }
            if let data, !data.isEmpty {
                var buffer = ByteBufferAllocator().buffer(capacity: data.count)
                buffer.writeBytes(data)
                bridge.channel.writeAndFlush(buffer, promise: nil)
            }
            if isComplete || error != nil {
                bridge.close()
                return
            }
            pumpNWToSSH(bridge: bridge)
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(rules) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}

/// 一条运行中的转发：监听器 + 它名下所有 SSH 连接与桥。
private final class RunningForward {

    let rule: PortForwardRule
    let listener: NWListener

    private let lock = NSLock()
    private var clients: [Citadel.SSHClient] = []
    private var bridges: [ForwardConnection] = []
    /// (审计 H02) 已停止标志：stop/closeAll 后在途连接登记时被拒绝，
    /// 调用方据此关掉刚建的连接/桥，不留孤儿。
    private var closed = false

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    init(rule: PortForwardRule, listener: NWListener) {
        self.rule = rule
        self.listener = listener
    }

    /// 登记 SSH 连接；已停止时返回 false，调用方负责关掉它。
    func addClient(_ client: Citadel.SSHClient) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        clients.append(client)
        return true
    }

    /// 建通道失败时摘掉刚建的 SSH 连接（第 8 轮 L-12），别等规则停止才关。
    /// 调用方摘掉后自己关 client；bridge 已建好时不要调（通道已接管连接）。
    func removeClient(_ client: Citadel.SSHClient) {
        lock.lock()
        defer { lock.unlock() }
        // Citadel.SSHClient 是 class：按对象身份摘。需 CI 编译验证
        //（若 SSHClient 不是 class，`===` 编不过，改按索引摘）。
        clients.removeAll { $0 === client }
    }

    /// 登记桥；已停止时返回 false，调用方负责关掉它。
    func addBridge(_ bridge: ForwardConnection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        bridges.append(bridge)
        return true
    }

    /// (审计 H01) 桥关闭时摘除它（按对象身份），不攒到规则停止。
    func removeBridge(_ bridge: ForwardConnection) {
        lock.lock()
        defer { lock.unlock() }
        bridges.removeAll { $0 === bridge }
    }

    /// 关名下所有桥与 SSH 连接（停规则时调）。
    func closeAll() {
        lock.lock()
        // 先置 closed：在途连接随后登记会被拒绝并自关（审计 H02）。
        closed = true
        let bridges = self.bridges
        let clients = self.clients
        self.bridges.removeAll()
        self.clients.removeAll()
        lock.unlock()
        for bridge in bridges { bridge.close() }
        for client in clients {
            Task { try? await client.close() }
        }
    }
}
