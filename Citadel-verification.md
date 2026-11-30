# Citadel 迁移核实笔记（zzuu-ssh v2 → Citadel）

- 核实日期：2026-11-30（北京时间）
- 核实对象：`https://github.com/orlandos-nl/Citadel`，main HEAD **`ae8562f895de06ccb86fdb1cbb65fd99c8976e12`**（仓库页显示 Current commit 与之一致），release **0.12.1**（任务给定；本次未在仓库页上逐项比对 0.12.1 tag 与 ae8562f 是否同一提交——**待 v3 CI 核对**）。
- 核实方式：`browser.open` 读 GitHub 页面文本（README、Package.swift、Package.resolved、Sources 下列文件，均在 ae8562f 上实读）；没有克隆、没有下载、本机没有 Swift 工具链，**所有“能否编译”的结论都只能写“待 v3 CI 编译核对”，没有一条是编译验证过的**。
- 实读过的上游文件（ae8562f，除注明外）：
  - `Package.swift`、`Package.resolved`、`README.md`
  - `Sources/Citadel/Client.swift`（SSHClient、SSHAlgorithms）
  - `Sources/Citadel/ClientSession.swift`（SSHClientSettings、SSHClientSession、SSHHostKeyValidator、ClientHandshakeHandler）
  - `Sources/Citadel/SSHAuthenticationMethod.swift`
  - `Sources/Citadel/SSHConnectionPoolSettings.swift`（SSHReconnectMode）
  - `Sources/Citadel/Exec/Client/ExecClient.swift`（executeCommand maxResponseSize 版）
  - `Sources/Citadel/TTY/Client/TTY.swift`（executeCommand / executeCommandStream / executeCommandPair / withPTY / withTTY / withExec、TTYOutput、TTYStdinWriter）
  - `Sources/Citadel/SFTP/Client/SFTPClient.swift`（Citadel SFTPClient、openSFTP/withSFTP）
  - `Sources/Citadel/SFTP/Client/SFTPFile.swift`（SFTPFile）
  - `Sources/Citadel/DirectTCPIP/Client/DirectTCPIP+Client.swift`
  - `Sources/Citadel/Errors.swift`
  - `Sources/Citadel/SSHCert.swift`（OpenSSH 私钥解析）
  - `Sources/Citadel/ByteBufferHelpers.swift`（注：此文件是经 DeepWiki 外链打开的，指向的是旧提交 d292854，不是 ae8562f；只用来看 SFTPFileAttributes 字段形状，**字段名以 v3 CI 为准**）
- 未能读到的上游文件（原因见各节）：
  - `Sources/Citadel/SFTP/SFTPMessage.swift`（SFTPMessage.Name / SFTPFileAttributes / SFTPRequest 的精确定义）：一次打开返回上游 503，未重试；以下关于 Name/Attributes 字段的说法来自 DeepWiki 二手资料 + ByteBufferHelpers 的读写代码，**待 v3 CI 核对**。
  - `Sources/Citadel/RSA.swift`：在 ae8562f 上 404——该路径不存在；RSA 相关代码实际在 `SSHCert.swift` 里（见 §5），不要再按 `RSA.swift` 这个路径找。
  - ECDSA 的 `OpenSSHPrivateKey` 遵循处：如果存在，不在 `SSHCert.swift` 里；全网搜索未找到 P256/P384/P521 的 `init(ssh…)` 入口（见 §5）。
  - 0.12.1 的 changelog：搜索返回的全是无关项目（同名游戏/其他库），未核实到 0.12.1 相对 0.12.0 改了什么。
- v1 对照读过的文件（只读，未改）：`~/workspace/ssh-client/zzuu-ssh/SSH/` 下的 `SSHConnectionManager.swift`、`SSHShellSession.swift`、`SFTPClient.swift`、`TerminalDataSource.swift`、`OpenSSHKeyParser.swift`、`SFTPModels.swift`，以及 `~/workspace/ssh-client/zzuu-ssh.xcodeproj/project.pbxproj` 的 SPM 段。
  - 注意：`zzuu-ssh/` 根目录下还有一份同名文件（`SSHConnectionManager.swift`、`SFTPClient.swift` 等），与 `SSH/` 子目录下的内容逐字节相同（`diff -q` 无差异）。迁移工人动手前必须先确认 Xcode target 到底引的是哪一份，两份都要改还是一份是死文件——本次只核实 Citadel，不管这个。

---

## 1. SPM 依赖清单（Package.swift，ae8562f 实读）

`Package.swift`（swift-tools 5.9）：

```swift
platforms: [.macOS(.v14), .iOS(.v17)]
products: [.library(name: "Citadel", targets: ["Citadel"])]
dependencies: [
    // .package(path: "/Users/joannisorlandos/git/joannis/swift-nio-ssh"),  // 注释掉的本地路径，无害
    .package(url: "https://github.com/Wellz26/swift-nio-ssh.git", "0.3.4" ..< "0.4.0"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
    .package(url: "https://github.com/apple/swift-log.git", from: "1.0.0"),
    .package(url: "https://github.com/attaswift/BigInt.git", from: "5.2.0"),
    .package(url: "https://github.com/apple/swift-crypto.git", from: "3.12.3"),
    .package(url: "https://github.com/mtynior/ColorizeSwift.git", from: "1.5.0"),
]
```

Citadel target依赖：`CCitadelBcrypt`（自带 C target）+ `NIOSSH`（出自 swift-nio-ssh）+ `NIO`（swift-nio）+ `Crypto` / `_CryptoExtras`（swift-crypto）+ `BigInt` + `Logging`（swift-log）。`ColorizeSwift` 只挂在 `CitadelServerExample` 可执行 target 上，不会进 App 链接，但 SPM 解图时会把它拉下来。

结论：

- **swift-nio-ssh fork = `https://github.com/Wellz26/swift-nio-ssh.git`，要求 `0.3.4 ..< 0.4.0`**。不是 Apple 版。
- **还拉 apple/swift-nio（≥2.81.0）和 apple/swift-crypto（≥3.12.3）**，另加 swift-log、BigInt（传递依赖，v1 不用直接 import）。
- **最低 iOS = 17**（`.iOS(.v17)`），与 v1 的最低 iOS 17 完全一致，无冲突。macOS 14 与 v1 无关。
- swift-tools-version 5.9，Xcode 15+ 即可。

⚠️ **Package.swift 与 Package.resolved 不一致（已实测，需警惕）**：ae8562f 的 `Package.resolved` 里 swift-nio-ssh 钉的是 **`https://github.com/Joannis/swift-nio-ssh.git` 0.3.4**（revision `b93961a…`），不是 Wellz26；其余钉点：swift-nio 2.84.0、swift-crypto 3.12.3、BigInt 5.3.0、swift-log 1.5.4、swift-asn1 1.4.0、swift-atomics 1.3.0、swift-collections 1.2.0、swift-system 1.5.0、ColorizeSwift 1.6.0。SPM 里依赖包自己的 `Package.resolved` 对上层 App 不生效，最终以 App 侧解图为准，但这说明上游自己的 CI 测的是 Joannis fork 0.3.4，而 Package.swift 声明的是 Wellz26 fork——**两个 fork 是否同一份代码、行为是否一致，本次未核实；v3 CI 必须打开 App 的 `Package.resolved` 确认实际落下来的是哪个仓库、哪个版本**（见检查清单第 1 条）。
- 补充：第三方资料（MFCommander 的致谢页）提到 Wellz26 fork 已到 0.3.6 且补了 Apple 的 CVE-2026-43798 ECDSA 签名校验修复；Citadel 的范围 `0.3.4..<0.4.0` 允许解到 0.3.6，但 0.3.4 本身有没有这个修复**本次未核实**，CI 解图时看实际版本，低于 0.3.6 要当安全项评估。

能否在 v3 CI 编译时验证：能。加包后看 App 的 `Package.resolved` + 编译通过即算验证。

---

## 2. 共存问题：能不能和 Apple 版 swift-nio-ssh 共存？

**结论：不能共存。迁移必须先删 Apple 版。**

- 两个包都提供同名模块 **`NIOSSH`**（Wellz26 fork 的 product 名也是 `NIOSSH`，package 名也是 `swift-nio-ssh`，见 Package.swift L62 `.product(name: "NIOSSH", package: "swift-nio-ssh")`）。SPM 同一个依赖图里不能有两个同名 package / 同名 product，Xcode 会直接报重复。
- 更进一步：fork 是老版本线（0.3.4，约 2023 年的 NIOSSH），Apple 版 v1 用的是 0.15.2——两者 API 未必完全相同。v1 里直接用的 NIOSSH 符号（`NIOSSHHandler`、`NIOSSHClientUserAuthenticationDelegate`、`NIOSSHClientServerAuthenticationDelegate`、`NIOSSHPrivateKey`、`NIOSSHPrivateKey(ed25519Key:/p256Key:/p384Key:/p521Key:)`、`SSHChannelRequestEvent.*`、`String(openSSHPublicKey:)` 等）迁移后只能以 fork 版为准；`OpenSSHKeyParser.swift` 里自己都留了备注说 `p256Key:`/`p384Key:`/`p521Key:` 是“与 ed25519 同构推断、未在上游源码逐项看到”，这次在 Citadel 的 `SSHAuthenticationMethod.swift` 里实看到 `.init(p256Key:)`/`.init(p384Key:)`/`.init(p521Key:)` 都在用（L94/108/122），可作旁证，但**仍以 v3 CI 编译为准**。

v1 工程现状（`zzuu-ssh.xcodeproj/project.pbxproj` 实读）：

| 包 | URL | 当前要求 |
|---|---|---|
| SwiftTerm | `https://github.com/migueldeicaza/SwiftTerm` | branch main（保留，不动） |
| swift-nio-ssh（Apple） | `https://github.com/apple/swift-nio-ssh` | upToNextMajor ≥ 0.15.2 |
| swift-nio | `https://github.com/apple/swift-nio` | upToNextMajor ≥ 2.81.0 |
| swift-crypto | `https://github.com/apple/swift-crypto` | upToNextMajor ≥ 3.0.0 |

直接依赖的产品：`SwiftTerm`、`NIOSSH`（Apple）、`NIO`、`NIOCore`、`NIOPosix`（均出自 swift-nio）、`Crypto`（出自 swift-crypto）。

**删 / 加清单（精确到 URL 与版本要求）**：

删：

- `https://github.com/apple/swift-nio-ssh`（≥0.15.2）——整个包引用删除；同时删掉 target 对 `NIOSSH` product 的直接依赖（改由 Citadel 传递提供；若迁移后仍有文件 `import NIOSSH`，Xcode 里 NIOSSH 将解析到 fork 的 product，不用在 target 里再挂一次——**以 CI 为准**）。

加：

- `https://github.com/orlandos-nl/Citadel.git`，建议 **exact 0.12.1**（任务定的 release；或 `upToNextMajorVersion ≥ 0.12.1`，即 <1.0.0——二选一，定下来写进工程备注；建议 exact，避免 main HEAD 漂移）。

保留但版本下限要抬：

- `https://github.com/apple/swift-nio`：保留（v1 的转发代码和 Citadel 都要 `NIO`/`NIOCore`/`SocketAddress`/`ByteBuffer`），要求从 ≥2.81.0 起不变即可（Citadel 要求 from 2.81.0，恰好对齐；CI 解图后大概率落在 2.84.0，即 Citadel 自己钉的版本）。
- `https://github.com/apple/swift-crypto`：保留（`OpenSSHKeyParser` 直接 `import Crypto`），**下限从 3.0.0 抬到 ≥3.12.3**（Citadel 的要求；v1 现有解析代码用到的 `Curve25519/P256/P384/P521` API 在 3.x 里稳定，预期不用改，CI 为准）。

不用 v1 直接加的（随 Citadel 传递进来）：`swift-log`、`BigInt`。

能否在 v3 CI 编译时验证：能。删 Apple 包、加 Citadel 0.12.1 后全量编译 + 看 App 的 `Package.resolved` 里 `swift-nio-ssh` 的 repositoryURL 到底是 Wellz26 还是 Joannis、版本是多少。

---

## 3. SSHClient：连接、认证、host key、shell/PTY、exec、环境变量

### 3.1 类型与线程模型

- `public final class SSHClient`（`Sources/Citadel/Client.swift` L122）。**不是 actor，也没有看到 `Sendable` 遵循**（文件通读未见）。`session` 是 `private(set) var`，重连时会原地替换；`isConnected`（读 `session.channel.isActive`）、`eventLoop`（`session.channel.eventLoop`）是公开的。`SFTPClient` 是 `Sendable` 的 final class，`SSHClientSession` 是 `Sendable` 的 final class（内部类），`SSHClientSettings` 是 `Sendable` struct。
- 含义：`SSHConnectionManager.shared` 单例里持有一个 Citadel `SSHClient` 时，**不能假设它线程安全**；v1 现在靠 NIO event loop + NSLock 的那套同步要重新设计（建议把 Citadel client 藏在一个 actor/串行队列后面，或每次 `connect` 都新建、不跨任务共享）。**待 v3 CI + 运行时核对**（编译器对非 Sendable 的跨任务传递会不会报错，看 Swift 6 模式设置）。

### 3.2 建连

`Sources/Citadel/ClientSession.swift` L143–172，`SSHClientSettings`：

```swift
public struct SSHClientSettings: Sendable {
    public var host: String
    public var port: Int                      // 默认 22
    public var authenticationMethod: @Sendable () -> SSHAuthenticationMethod   // 闭包，每次建连/重连都会重新调
    public var hostKeyValidator: SSHHostKeyValidator
    public var algorithms: SSHAlgorithms = SSHAlgorithms()
    public var protocolOptions: Set<SSHProtocolOption> = []
    public var group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton  // 默认是单例 group！
    public var connectTimeout: TimeAmount = .seconds(30)
    public init(host: String, port: Int = 22,
                authenticationMethod: @Sendable @escaping () -> SSHAuthenticationMethod,
                hostKeyValidator: SSHHostKeyValidator)
}
```

建连入口（`Client.swift`）：

```swift
public static func connect(to settings: SSHClientSettings) async throws -> SSHClient
public static func connect(host: String, port: Int = 22,
    authenticationMethod: SSHAuthenticationMethod,
    hostKeyValidator: SSHHostKeyValidator,
    reconnect: SSHReconnectMode,
    algorithms: SSHAlgorithms = SSHAlgorithms(),
    protocolOptions: Set<SSHProtocolOption> = [],
    group: MultiThreadedEventLoopGroup = .singleton,
    channelHandlers: [ChannelHandler] = [],
    connectTimeout: TimeAmount = .seconds(30)) async throws -> SSHClient
public static func connect(on channel: Channel, settings: SSHClientSettings) async throws -> SSHClient  // 已有 channel（jump 内部用）
public func close() async throws   // 注意：async throws；v1 的 close 是同步的
public func onDisconnect(perform onDisconnect: @escaping @Sendable () -> ())  // 断线回调
public var isConnected: Bool
public var eventLoop: EventLoop
```

注意点：

- `connect(to:)` **不带 `reconnect` 参数**，重连模式默认 `.never`；要重连必须用 `connect(host:port:…reconnect:)` 那个重载。v1 现在每次 `connect`/`openSFTP`/`exec` 都是全新连接、无重连语义，映射到 `.never` 正好（见 §8）。
- `group` 默认是 `MultiThreadedEventLoopGroup.singleton`（全局共享单例），v1 现在是自己持有的 `MultiThreadedEventLoopGroup(numberOfThreads: 1)`。用默认单例即可，但要知道所有 Citadel 连接会共享它。
- 握手里有个 **`ClientHandshakeHandler(loginTimeout: .seconds(10))`**（`ClientSession.swift` L239–245）：认证要在 10 秒内完成，否则 `promise.fail(ChannelError.connectTimeout(loginTimeout))`。v1 的总超时是 30 秒。慢网络/慢认证服务器下 10 秒握手超时可能先炸——**待 CI/真机核对**（是否可配：未见可配入口）。

### 3.3 认证

`Sources/Citadel/SSHAuthenticationMethod.swift`（`public final class SSHAuthenticationMethod: NIOSSHClientUserAuthenticationDelegate`），工厂方法（每个只带**一种** offer）：

```swift
public static func passwordBased(username: String, password: String) -> SSHAuthenticationMethod
public static func rsa(username: String, privateKey: Insecure.RSA.PrivateKey) -> SSHAuthenticationMethod
public static func ed25519(username: String, privateKey: Curve25519.Signing.PrivateKey) -> SSHAuthenticationMethod
public static func p256(username: String, privateKey: P256.Signing.PrivateKey) -> SSHAuthenticationMethod
public static func p384(username: String, privateKey: P384.Signing.PrivateKey) -> SSHAuthenticationMethod
public static func p521(username: String, privateKey: P521.Signing.PrivateKey) -> SSHAuthenticationMethod
public static func custom(_ auth: NIOSSHClientUserAuthenticationDelegate) -> SSHAuthenticationMethod
```

关键缺口：**一个 `SSHAuthenticationMethod` 只装一种认证方式**（内部 `allImplementations` 只有一个元素；`nextAuthenticationType` 取出一个就没了，空了就 `fail(SSHClientError.allAuthenticationOptionsFailed)`）。v1 的 `SSHUserAuthDelegate` 是“有私钥先试公钥、再试密码，各只试一次”的**两段 fallback**，Citadel 的现成工厂**撑不住**这个行为。

- 保留 fallback 的唯一现成路子：`SSHAuthenticationMethod.custom(v1 的 SSHUserAuthDelegate)`——把 v1 的 delegate 原样包进去（它就是 `NIOSSHClientUserAuthenticationDelegate`）。`authenticationMethod` 是 `@Sendable () -> SSHAuthenticationMethod` 闭包，每次建连都会重新调，所以闭包里要每次都重新读钥匙串、重新解析私钥（或每次新建 delegate 实例；delegate 里 `triedPublicKey/triedPassword` 是有状态的，**绝不能跨连接复用同一个实例**）。
- 密钥类型：ed25519 / P-256 / P-384 / P-521 / RSA（fork 的 `Insecure.RSA.PrivateKey`）。RSA 是 Citadel/fork **新增**的能力（v1 明确拒绝 RSA）；迁移默认仍拒绝 RSA（行为不变），是否放开由用户另定，不要顺手放开。
- `NIOSSHPrivateKey` 的构造器在 fork 里存在：`.init(ed25519Key:)`、`.init(p256Key:)`、`.init(p384Key:)`、`.init(p521Key:)`、`.init(custom:)`（RSA 用），`SSHAuthenticationMethod` 内部就是这么拼的。v1 的 `OpenSSHKeyParser` 返回 `NIOSSHPrivateKey`，改包后类型名不变，**预期不用改返回类型**，CI 为准。

### 3.4 host key 验证（F18 必须保留）

`Sources/Citadel/ClientSession.swift` L391–450，`SSHHostKeyValidator`：

```swift
public struct SSHHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, Sendable {
    public func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>)
    public static func trustedKeys(_ keys: Set<NIOSSHPublicKey>) -> SSHHostKeyValidator
    public static func acceptAnything() -> SSHHostKeyValidator   // README 也只拿这个当例子；生产不要用
    public static func custom(_ validator: NIOSSHClientServerAuthenticationDelegate) -> SSHHostKeyValidator
}
```

- **F18 能保留**：`SSHHostKeyValidator.custom(v1 的 SSHHostKeyDelegate)`，v1 的 delegate（`validateHostKey(hostKey:validationCompletePromise:)`，内部比对 `String(openSSHPublicKey:)` + SHA256 指纹 + 已知 key 串）不用改逻辑，直接包进去。
- 但错误如何回到调用方，**本次未完全核实**：v1 的 delegate 在 mismatch/unknown 时 `validationCompletePromise.fail(SSHConnectionError.hostKeyMismatch/unknownHostKey)`；Citadel 的 `ClientHandshakeHandler.errorCaught` 会把错误 fail 到 `authenticated` promise 上，`connect(to:)` 理应原样抛出该错误。但 NIOSSH 握手层会不会把 delegate 的失败包一层再抛（错误类型变掉），**待 v3 CI/真机核对**。迁移工人必须保留 v1 的 `mapConnectionError` 那种“按 delegate 结论翻译错误”的兜底逻辑，先按错误类型/文案双重匹配，不要假设 `connect` 抛出的就是原错误。
- `trustedKeys(Set<NIOSSHPublicKey>)` 是另一条路：要求先把已知 host key 转成 `NIOSSHPublicKey`，v1 存的是 OpenSSH 一行字符串，转起来要多写解析，不如 `.custom()` 直接。结论：用 `.custom()`。

### 3.5 shell / PTY —— ⚠️ 本次核实的最大风险点之一

`Sources/Citadel/TTY/Client/TTY.swift`：

```swift
@available(macOS 15.0, *)
public struct TTYOutput: AsyncSequence { /* Element = ExecCommandOutput */ }

@available(macOS 15.0, *)
public func withPTY(
    _ request: SSHChannelRequestEvent.PseudoTerminalRequest,
    environment: [SSHChannelRequestEvent.EnvironmentRequest] = [],
    perform: (_ inbound: TTYOutput, _ outbound: TTYStdinWriter) async throws -> Void
) async throws

@available(macOS 15.0, *)
public func withTTY(
    environment: [SSHChannelRequestEvent.EnvironmentRequest] = [],
    perform: (_ inbound: TTYOutput, _ outbound: TTYStdinWriter) async throws -> Void
) async throws

public struct TTYStdinWriter {
    public func write(_ buffer: ByteBuffer) async throws
    public func changeSize(cols: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) async throws
}
```

- `withPTY` 内部就是：发 `PseudoTerminalRequest` → 发 `ShellRequest`（见 `_executeCommandStream(mode: .pty(request))`，L453–463），和 v1 的 `start()` 顺序一致；term/尺寸/terminalModes 都由调用方在 `PseudoTerminalRequest` 里给（v1 是 `xterm-256color` 80x24、terminalModes 默认空——照搬即可）。
- **可用性标注问题**：`withPTY` / `withTTY` / `TTYOutput` 只标了 `@available(macOS 15.0, *)`，**没有写 iOS 可用性**。Swift 里只标 macOS 的 API 在 iOS target 上通常是不可用的（编译报错 "is unavailable"）。但 Citadel 的 Package.swift 明明把 iOS 17 列为支持平台，且 README 的 withPTY 例子就是这么写的——两者拧巴。**这是 v3 CI 的第一号门禁：先写一个最小调用 `client.withPTY(...)` 在 iOS 17 target 上编译，不过就整个迁移路线要重议**（备选：`_executeCommandStream` 是 internal、用不了；只能退回直接用 fork 的 NIOSSH 写 shell，那就失去了迁 Citadel 的意义）。不要猜，CI 见分晓。
- **闭包式会话，不是长驻对象**：`withPTY` 的 `perform` 闭包返回后它就 `channel.close()`（L502–514，成功失败都关）。v1 的 `SSHShellSession` 是长驻对象（`send`/`resize`/`close` 随时调、`output: AsyncStream<Data>`、`onExit`）。映射办法是存在的，但要多写一层壳：
  - 在 `perform` 里启动一个子 Task：遍历 `inbound`（`TTYOutput`，元素是 `ExecCommandOutput.stdout/.stderr` 的 `ByteBuffer`）逐批 yield 到 `AsyncStream<Data>`；同时挂起等一个“关闭信号”（`CheckedContinuation` / `AsyncStream` 终结），收到 `close()` 再让 `perform` 返回；
  - `send(Data)` → `TTYStdinWriter.write(ByteBuffer)`（async throws，要在 Task 里调）；
  - `resize(cols:rows:)` → `TTYStdinWriter.changeSize(cols:rows:pixelWidth:0:pixelHeight:0)`（对应 v1 的 `WindowChangeRequest`）；
  - `onExit`：`withPTY` 不返回 exit code。shell 退出时 `_executeCommandStream` 的 `.exit(status)` 先记下、随后 `.eof` 让流以 `CommandFailed(exitCode:)` 终结（非 0）或正常终结（0）。所以 exit code 只能从 `perform` 里捕获到的 `CommandFailed` 里抠，非 0 → 该 code，正常结束 → 0 或 nil。`TerminalDataSource.onExit` 的 `Int?` 语义要在这里对齐，**以 CI/真机实测为准**。
  - 另注意 `TTYOutput` 的迭代是单次的（`AsyncStream` 语义同理），和 v1 `output` 单次迭代的约定一致。

### 3.6 exec

有两个 `executeCommand` 重载（都在 `SSHClient` 的 extension 里，分属两个文件——调用时靠参数标签区分，CI 要确认无歧义）：

`Sources/Citadel/Exec/Client/ExecClient.swift` L130：

```swift
public func executeCommand(_ command: String, maxResponseSize: Int = .max) async throws -> ByteBuffer
// 非 0 退出 → 抛 SSHClient.CommandFailed(exitCode:)；有 stderr 输出 → handlerRemoved 时抛 TTYSTDError(message:)
// 通道创建 15 秒超时 → CitadelError.channelCreationFailed
```

`Sources/Citadel/TTY/Client/TTY.swift` L291–297、L354–360、L720：

```swift
public func executeCommand(_ command: String, mergeStreams: Bool = false, inShell: Bool = false) async throws -> ByteBuffer
public func executeCommandStream(_ command: String,
    environment: [SSHChannelRequestEvent.EnvironmentRequest] = [],
    inShell: Bool = false) async throws -> AsyncThrowingStream<ExecCommandOutput, Error>
public func executeCommandPair(_ command: String, inShell: Bool = false) async throws -> ExecCommandStream
// ExecCommandStream { stdout: AsyncThrowingStream<ByteBuffer, Error>, stderr: AsyncThrowingStream<ByteBuffer, Error> }
// ExecCommandOutput { case stdout(ByteBuffer), case stderr(ByteBuffer) }
// public struct CommandFailed: Error { public let exitCode: Int }（TTY.swift L249）
```

- v1 `exec(server:command:onOutput:) -> (output: String, exitCode: Int)` 的语义是：**非 0 不抛错、exitCode 正常返回；stdout/stderr 按到达顺序合并成一个字符串；`onOutput` 每批都回调；600 秒超时**。Citadel 两个缓冲版 `executeCommand` 都**撑不住**：它们把全部输出攒进一个 `ByteBuffer`（大输出占内存）、非 0 就抛 `CommandFailed`（拿不到“输出 + 退出码”同时返回）。
- 正确的映射：用 **`executeCommandStream`**：流按到达顺序产出 `.stdout/.stderr`，正好还原 v1 的合并顺序与 `onOutput` 回调；结束时捕获 `CommandFailed` 取 exitCode（0 则正常结束）。600 秒超时 Citadel 没有现成参数，壳里自己加（`withThrowingTaskGroup` + 超时任务关通道/取消；注意 `executeCommandStream` 内部 15 秒通道创建超时仍在）。
- `executeCommandStream` 的流在非 0 时以抛错终结，**输出内容在抛错前已全部产出**，壳里要先攒输出、再从 error 里取 code，不要丢掉抛错前的 chunk。

### 3.7 环境变量（LANG=C.UTF-8）

- `executeCommandStream` / `withPTY` / `withTTY` / `withExec` 都有 `environment: [SSHChannelRequestEvent.EnvironmentRequest]` 参数（TTY.swift L356、L488、L556、L638）。`_executeCommandStream` 里是 `for env in environment { try await channel.triggerUserOutboundEvent(env) }`（L447–451），在 PTY/Shell 请求之前按顺序发。
- ⚠️ **和 v1 的行为差一点**：v1 的 `start()` 里发 LANG 是 `do/catch` 包住的——服务器拒收（AcceptEnv 未开）就忽略、继续开 shell。Citadel 的 `_executeCommandStream` 里 env 是 `try await`，**拒收会直接抛错，`withPTY` 整个失败、shell 开不出来**。所以迁移时**不能无脑把 LANG 塞进 `withPTY(environment:)`**，要么先确认目标服务器都接受（做不到，用户服务器各异），要么不走这个参数、改在 shell 启动后用别的方式设（例如 shell 里 `export LANG=C.UTF-8` 会改的是 shell 自己的环境、不是 SSH 通道环境，效果不完全等价——中文键盘那条要真机验）。这是个**待决策点**，见 §8/检查清单。

能否在 v3 CI 编译时验证：连接/认证/host key/PTY 可用性可以；LANG 拒收行为与 exit code 语义要真机（对一台 AcceptEnv 关闭的服务器）验证，CI 编译验不了。

---

## 4. SFTP

### 4.1 类型与名字冲突

- `public final class SFTPClient: Sendable`（`Sources/Citadel/SFTP/Client/SFTPClient.swift` L30），`public final class SFTPFile`（`SFTPFile.swift` L20）。**v1 自己的类也叫 `SFTPClient`**（`~/workspace/ssh-client/zzuu-ssh/SSH/SFTPClient.swift`），同一个 App target 里 `import Citadel` 后两个 `SFTPClient` 直接撞名。**迁移必须给 v1 的 SFTP 包装类改名**（例如 `ZzuuSFTPClient`；任务说的是方法签名不变，没说类名不变——类名不改编译不过）。调用方（`SSHConnectionManager.openSFTP` 返回类型、各 View）要跟着改。
- `close()`：Citadel 的是 `public func close() async throws`（L64–68，只关 channel）；v1 的 `close()` 是同步非抛出的。壳的 `close()` 要在内部起 Task 调 `try? await`，或把关闭做成 async——但任务要求 `close` 签名不变（同步），所以只能内部消化错误。

### 4.2 openSFTP

`SFTPClient.swift` L779–851（`SSHClient` 的 extension）：

```swift
public func openSFTP(logger: Logger = .init(label: "nl.orlandos.citadel.sftp")) async throws -> SFTPClient
public func withSFTP<ReturnType>(logger: Logger = ..., _ closure: @escaping @Sendable (SFTPClient) async throws -> ReturnType) async throws -> ReturnType
// withSFTP：闭包返回后自动 close；openSFTP：手动 close
```

- 开子系统 `sftp` + INIT/VERSION 握手，要求服务端版本 ≥ v3（`guard serverVersion.version >= .v3 else throw SFTPError.unsupportedVersion`），与 v1 的 v3 握手一致。
- 通道创建/子系统 15 秒超时（`SFTPError.missingResponse`）；v1 是每个请求 30 秒超时。**Citadel 的 `sendRequest` 内部未见单请求超时**（通读 `sendRequest` L123–138 无超时逻辑），v1 的 30 秒请求超时要壳里自己加，或接受无超时——记为差异。

### 4.3 listDirectory / 下载 / 上传 / 进度

```swift
// SFTPClient.swift
public func listDirectory(atPath path: String) async throws -> [SFTPMessage.Name]
public func getRealPath(atPath path: String) async throws -> String
public func getAttributes(at filePath: String) async throws -> SFTPFileAttributes
public func setAttributes(at filePath: String, to attributes: SFTPFileAttributes) async throws
public func openFile(filePath: String, flags: SFTPOpenFileFlags, attributes: SFTPFileAttributes = .none) async throws -> SFTPFile
public func withFile<R>(filePath: String, flags: SFTPOpenFileFlags, attributes: SFTPFileAttributes = .none,
    _ closure: @escaping @Sendable (SFTPFile) async throws -> R) async throws -> R
public func createDirectory(atPath path: String, attributes: SFTPFileAttributes = .none) async throws
public func remove(at filePath: String) async throws
public func rmdir(at filePath: String) async throws
public func rename(at oldPath: String, to newPath: String, flags: UInt32 = 0) async throws

// SFTPFile.swift
public func read(from offset: UInt64 = 0, length: UInt32 = .max) async throws -> ByteBuffer  // EOF 时返回空 buffer
public func readAll() async throws -> ByteBuffer        // ⚠️ 整文件进内存，勿用于下载
public func write(_ data: ByteBuffer, at offset: UInt64 = 0) async throws  // 内部按 32_000 字节切片
public func readAttributes() async throws -> SFTPFileAttributes
public func setAttributes(to attributes: SFTPFileAttributes) async throws
public func close() async throws
```

- **listDirectory**：先循环调 realpath 把路径规范化（L230–244），再 opendir + 循环 readdir；返回 `[SFTPMessage.Name]`，每项含 `filename` / `longname` / `attributes`（DeepWiki 二手资料；`SFTPMessage.swift` 本次没读到原文，**字段名以 CI 为准**）。与 v1 的差异有三处，壳里要处理：
  1. 它**不过滤 `.` / `..`**（v1 过滤），壳里过滤；
  2. 它**不排序**（v1 是目录在前 + `localizedStandardCompare`），壳里保持 v1 的排序；
  3. 通读 listDirectory 全程**没看到 close 目录句柄**（open 之后只循环 readdir、return names）——疑似句柄泄漏，**待 CI/源码复核**（本次读到的 L220–266 里确实没有 close；也可能是 readdir 到 EOF 后服务端自动回收，但不要假设）。
- **下载/上传都没有现成的高层 API，也没有进度回调**。必须壳里自己用 `openFile` + 循环实现：
  - 下载：`openFile(filePath:flags: .read)` → 循环 `read(from: offset, length: 32768)`（读到空 buffer 即 EOF）→ 逐块写本地文件 → 每块调 progress 回调。**不要用 `readAll()`**：它先读 attributes 取 size 再整文件攒进一个 `ByteBuffer`（SFTPFile.swift L292–326），大文件直接吃光内存；且它单次 `read` 的 length 能到 `UInt32.max`，服务端未必接受。
  - 上传：`openFile(filePath:flags: [.write, .create, .truncate])` → 循环读本地文件 32KB → `write(_:at:)`（内部已按 32_000 切片，SFTPFile.swift L388–390）→ 每块调 progress。flag 名（`.create` / `.truncate` / `.forceCreate` 等）本次只在 README 例子（`[.read, .write, .forceCreate]`）和 DeepWiki 的表里见到，`SFTPOpenFileFlags` 的精确 case 名**待 v3 CI 核对**。
  - 结论：带 progress 的 download/upload 变体**可以实现**，但进度回调是壳里自己数的字节数，不是 Citadel 给的。
- **isDirectory / symlink 判断**：`SFTPFileAttributes` 的字段（按 `ByteBufferHelpers.swift` 的读写代码）：`size: UInt64?`、`uidgid`、`permissions: UInt32?`、`accessModificationTime`（`.accessTime` / `.modificationTime`，`Date`）、`extended: [(String, String)]`。**没有现成的 `isDirectory` / `isSymlink` 属性**（至少在读到的代码里没有）。壳里沿用 v1 的做法：取 `permissions` 的 S_IFMT 位（`0o040000` 目录、`0o120000` symlink）判断；`size`→`SFTPEntry.size`，`accessModificationTime.modificationTime`→`mtime`。字段名以 CI 为准。
- **lstat / readlink / symlink**：在读到的 `SFTPClient` 公开方法里**没有**（只有 `getAttributes`，且它发的是 STAT——跟随符号链接，不是 lstat；`rename`/`remove`/`rmdir`/`getRealPath`/`setAttributes` 都有）。`sendRequest(_:)` 是 internal，App 侧调不到。v1 目前也不用 lstat/readlink（`isSymlink` 只从列表 ATTRS 里取），所以**不影响 v1 现有功能**；将来若要“解析 symlink 目标”或“建 symlink”，得另想办法（或给上游提 API），记为能力缺口。
- **SFTP 错误类型**：`SFTPError`（Errors.swift L31–34）：`unknownMessage`、`invalidPayload(type:)`、`invalidResponse`、`noResponseTarget`、`connectionClosed`、`missingResponse`、`fileHandleInvalid`、`errorStatus(SFTPMessage.Status)`、`unsupportedVersion(SFTPProtocolVersion)`。v1 的 `SFTPError` 是中文映射（notFound/permissionDenied/timeout 等），壳里要把 `errorStatus` 的 status code 重新映射回 v1 的语义（STATUS 2→notFound、3→permissionDenied、1→eof 等），不能直接透传。
- **版本**：Citadel 只谈 SFTP v3（`SFTPMessage.initialize(.init(version: .v3))`），与 v1 一致。

能否在 v3 CI 编译时验证：方法签名、flag 名、Name/Attributes 字段名可以；“listDirectory 是否关句柄”“无请求超时”要读源码/运行时看，CI 编译验不了。

---

## 5. 密钥解析：OpenSSH 私钥文件

`Sources/Citadel/SSHCert.swift`（ae8562f 实读，L83–205）+ README “Helpers” 节：

```swift
// ed25519（OpenSSH 格式，支持加密私钥——decryptionKey 参数走 bcrypt 解密）
extension Curve25519.Signing.PrivateKey: OpenSSHPrivateKey {
    public init(sshEd25519 data: Data, decryptionKey: Data? = nil) throws
    public init(sshEd25519 key: String, decryptionKey: Data? = nil) throws
}
// RSA（OpenSSH 格式，同样支持 decryptionKey）
extension Insecure.RSA.PrivateKey: OpenSSHPrivateKey {
    public convenience init(sshRsa data: Data, decryptionKey: Data? = nil) throws
    public convenience init(sshRsa key: String, decryptionKey: Data? = nil) throws
}
```

- **Citadel 有 OpenSSH 私钥解析入口，但只覆盖 ed25519 和 RSA 两种**（至少在 `SSHCert.swift` 这个文件里只看到这两种遵循）。底层是泛型 `OpenSSH.PrivateKey<T>`（`OpenSSH.KeyType` 有 `.sshED25519` / `.sshRSA`），支持 `cipher/kdf` 加密（`InvalidOpenSSHKey.UnsupportedFeature` 里有 `unsupportedKDF` / `unsupportedCipher`；`CCitadelBcrypt` 就是干这个的）。
- **ECDSA 私钥文件能不能解析？本次未核实到。** 在 `SSHCert.swift` 里没有 `P256/P384/P521.Signing.PrivateKey` 对 `OpenSSHPrivateKey` 的遵循；全网搜索 `"P256.Signing.PrivateKey" "OpenSSHPrivateKey"` 也没找到。可能遵循在另一个没读到的文件里，也可能根本没有。**结论写死：不要假设 Citadel 能解析 ECDSA 的 OpenSSH 文件。**
- 对 v1 `OpenSSHKeyParser` 的结论：**继续用，不要删**，理由：
  1. 它覆盖 ed25519 + ECDSA P-256/384/521 的 openssh-key-v1，以及 PKCS#8 PEM（ed25519 + NIST 曲线）——PKCS#8 这条 Citadel 根本没有对应入口；
  2. 它返回 `NIOSSHPrivateKey`，改包后类型名不变（fork 里同样有 `NIOSSHPrivateKey(ed25519Key:/p256Key:/p384Key:/p521Key:)`，`SSHAuthenticationMethod` 内部就在用），预期改动极小；
  3. 唯一要改的是：它 `import Crypto` / `import NIOSSH`——包换成 fork 后照样有这两个模块（swift-crypto 下限抬到 3.12.3，见 §2）。
- 可选的能力增益（不做也行，别顺手做）：Citadel 的解析支持**加密私钥**（传 `decryptionKey`，bcrypt-pbkdf + aes256-ctr 解密），v1 现在明确拒绝加密私钥（让用户先 `ssh-keygen -p` 去口令）。要不要接加密私钥是产品决策，迁移本身不包含；若接，ed25519/RSA 可直接用 Citadel 的，ECDSA 仍得靠 v1 解析器（或等核实）。
- RSA 的另一面：v1 拒绝 RSA 是因为 Apple NIOSSH 不支持 RSA；fork 支持 RSA（`Insecure.RSA.PrivateKey` + `SSHAuthenticationMethod.rsa` + `SSHAlgorithms.all` 里都带 RSA）。迁移后 RSA 在技术上通了，但 v1 的拒绝逻辑（`OpenSSHKeyError.rsaNotSupported`）建议保留原样，除非用户另定。

能否在 v3 CI 编译时验证：能。把一段 ed25519 / ECDSA P-256 / RSA 的 openssh-key-v1 样例分别喂给 Citadel 的 `init(sshEd25519:)` / `init(sshRsa:)` 和 v1 解析器，看谁编得过、谁跑得通；ECDSA 重点看有没有 `P256.Signing.PrivateKey(ssh…)` 之类的入口存在。

---

## 6. jump（跳板机）

`Sources/Citadel/Client.swift` L221–244：

```swift
public func jump(to settings: SSHClientSettings) async throws -> SSHClient
```

- 用法（README “Jump Hosts” 节与源码一致）：先 `SSHClient.connect(to: 跳板机 settings)` 得到 `jumpHostClient`，再 `jumpHostClient.jump(to: 目标机 settings)` 得到目标机 client；**多层跳板就链式调用**（`client.jump(to: s2).jump(to: s3)`，每跳都是独立的 `SSHClientSettings`，各跳的认证方式、hostKeyValidator 各自带）。
- 内部实现：对目标机建一条 `DirectTCPIP` 通道（`targetHost: settings.host, targetPort: settings.port`，originator 写死 `SocketAddress(ipAddress: "fe80::1", port: 22)`），再在这条通道上跑 `SSHClientSession.addHandlers` + 握手认证，返回新的 `SSHClient`。认证是目标机自己的（密码/私钥按目标机 settings 来），跳板机的认证在第一步已经做完。
- 注意：`jump` 内部用的是 `self` 的 `settings` 吗？不是——它用的是调用方 client 的 `createDirectTCPIPChannel`，但新 client 的 `algorithms`/`protocolOptions` 取自 `settings`（目标机那份）。hostKeyValidator 同样取目标机 settings 里的。**每跳的 F18 校验都要单独配**（跳板机和目标机的已知 key 分别校验），壳里建 settings 时别共用同一个 validator 实例状态（`SSHHostKeyValidator.custom` 包的 delegate 是有状态的——v1 的 delegate 记 outcome，**每跳/每次连接都要新建 delegate 实例**，不能复用）。
- 目标机 host 由跳板机解析（DNS 在跳板机侧），这是标准行为。

能否在 v3 CI 编译时验证：签名可以；多跳真实转发要真机/真服务器验证，CI 编译验不了。

---

## 7. createDirectTCPIPChannel（端口转发）

`Sources/Citadel/DirectTCPIP/Client/DirectTCPIP+Client.swift` L53–80（`SSHClient` 的 extension）：

```swift
public func createDirectTCPIPChannel(
    using settings: SSHChannelType.DirectTCPIP,
    initialize: @escaping (Channel) -> EventLoopFuture<Void>
) async throws -> Channel
// SSHChannelType.DirectTCPIP(targetHost: String, targetPort: Int, originatorAddress: SocketAddress)
```

- 用法（README “TCP-IP Forwarding” 节）：`targetHost/targetPort` 是 SSH 服务器视角的目标（例如远端内网的 `localhost:27017`），`originatorAddress` 是“表面上的本地地址”（只传给服务器看，一般填个本地地址即可）；`initialize` 闭包里给返回的 channel 加 pipeline handler；返回的 `Channel` 上已预装 `DataToBufferCodec`（内部类）：入站 `SSHChannelData` → `ByteBuffer`，出站 `ByteBuffer` → `SSHChannelData`，所以**在 `initialize` 里挂的 handler 直接读写 `ByteBuffer`**，不用再碰 `SSHChannelData`。
- ⚠️ **本地端口监听 Citadel 不提供**。`createDirectTCPIPChannel` 只负责“SSH 侧的一条通道”，**本机 `0.0.0.0:本地端口` 的监听 socket、接受连接、每条本地连接对应建一条 DirectTCPIP 通道、两端字节互拷，全是迁移工人自己要写的**（NIO `ServerBootstrap` + 自写 glue handler；Citadel 内部有个 `NIOGlueHandler`，是 internal 的，App 侧用不了）。v4 的端口转发工作量里，这部分是大头，不要只算一个 API 调用。
- 反向转发（remote port forwarding）：DocSearch 的索引里提到过 `createRemotePortForward`，但本次**没有在源码里读到它**，不写进结论；如 v4 需要反向转发，另行核实。
- `jump` 就是用它实现的（见 §6），可作参考实现。

能否在 v3 CI 编译时验证：签名可以；真实转发要真机/真服务器验证。

---

## 8. 其他迁移必须知道的

- **断线重连**：有现成支持，但语义要小心。`SSHReconnectMode`（`SSHConnectionPoolSettings.swift` L34–56）：`.never` / `.once` / `.always`；只在 `connect(host:port:…reconnect:)` 重载里设置，`connect(to: settings)` 没有这个参数（默认 `.never`）。实现在 `Client.swift` L362–419：channel 关闭时 `onClose()` → 按模式 `recreateSession(host:port:)`（用保存的 `authenticationMethod()` 闭包重新认证、同一份 hostKeyValidator）。**注意两点**：
  1. 重连只重建底层的 `session`（TCP + SSH 握手），**已打开的 shell/SFTP/DirectTCPIP 通道不会跟着回来**——`SSHShellSession`/`SFTPClient` 还是指向旧的死 channel。v1 现在根本没有重连（每次调用都是新连接），所以迁移映射到 `.never` 是最安全的；如果以后要开 `.always`，壳层必须在 `onDisconnect` 里把上层会话全部标记失效并让 UI 重连，不能静默以为还活着。
  2. `.always` 是无限重试（`tryAgain()` 递归，无退避、无上限），开它之前要想清楚。
- **v1 现在用的能力，Citadel 没有的（或形态变了的）**：
  1. **“私钥先试、密码后试”的两段认证**：没有现成 API（见 §3.3），必须用 `SSHAuthenticationMethod.custom(v1 delegate)` 保留。
  2. **逐请求 30 秒超时**：exec 有 600 秒总超时、SFTP 每个请求 30 秒超时；Citadel 只有建连 30 秒、握手 10 秒、通道创建 15 秒这几档，SFTP 请求无超时、exec 无总超时。壳里自己加。
  3. **SFTP 的 lstat / readlink / 建 symlink**：无公开 API（见 §4.3）。v1 现有功能不用，影响为零；v3/v4 若要加，先核实。
  4. **SFTP 列表里的 `.`/`..` 过滤、目录优先排序、关闭目录句柄**：Citadel 的 `listDirectory` 不做前两项，第三项疑似不做（见 §4.3）。壳里补。
  5. **整文件下载/上传 + 进度**：没有现成 API，壳里用 `read`/`write` 循环实现（见 §4.3），不要用 `readAll()`。
  6. **同步 `close()`**：Citadel 的 `SSHClient.close()` / `SFTPClient.close()` 都是 `async throws`；v1 的 `SSHShellSession.close()` / `SFTPClient.close()` 是同步幂等的。壳里要在同步 `close()` 内起 Task 消化，`deinit` 里调也一样。
  7. **中文备注里说的 `String(openSSHPublicKey:)`**：这是 NIOSSH 的 API，fork 里有没有、签名是否一致，本次没在 fork 源码里核（fork 不在本次核实范围——只核了 Citadel 本体）。`SSHHostKeyDelegate` 和 `SSHHostKeyFingerprint` 用到它，**v3 CI 第一批核对**。
  8. **RSA**：Citadel/fork 有，v1 拒绝——是能力增益，不是缺口；默认不动。
  9. **加密私钥解析**：Citadel 有（ed25519/RSA），v1 拒绝——同上，默认不动。
- **错误体系要重映射**：Citadel 的错误是 `SSHClientError`（`allAuthenticationOptionsFailed` 等）、`CitadelError`（`channelCreationFailed`、`commandOutputTooLarge` 等）、`SSHClient.CommandFailed(exitCode:)`、`SFTPError`、`InvalidHostKey`、`TTYSTDError`（Errors.swift 全文 42 行已读）。v1 的中文错误（`SSHConnectionError` / `SFTPError`）要壳里逐项翻译，**不要把 Citadel 的错误原文直接抛给 UI**。特别注意：`InvalidHostKey` 是个空 struct 错误（`public struct InvalidHostKey: Error, Equatable {}`），只在 `.trustedKeys` 校验失败时出现；用 `.custom()` 路线时不会遇到它。
- **包体积/启动**：Citadel 本体 + CCitadelBcrypt + BigInt + swift-log 都是新增链接内容；v1 原来没有 BigInt/swift-log。量级不大，但 IPA 体积变化以构建实测为准，本次不估数。
- **许可证**：Citadel 是 MIT（仓库页），与 v1 的 GPLv3 分发不冲突（MIT 可进 GPLv3 项目），但要在合规清单里记一笔：App 的 LICENSE/NOTICE 里加上 Citadel 及 Wellz26/Joannis fork 的 MIT/Apache-2.0 声明。fork 的许可证是 Apache-2.0（NIOSSH 原协议）。

---

## 9. v1 不变接口对照：Citadel 能不能撑住

硬性要求：`TerminalDataSource` 协议不变；`SSHConnectionManager.shared.connect(server:) / openSFTP(server:) / exec` 签名不变；`SFTPClient` 的 `listDirectory/download/upload/rename/delete/canonicalPath/close` 签名不变（另加带 progress 回调的 download/upload 变体）。

| v1 接口 | Citadel 对应物 | 结论 |
|---|---|---|
| `TerminalDataSource`（title / output: AsyncStream<Data> / onExit / send / resize / close） | 无对应协议；`withPTY` 是闭包式（`TTYOutput` + `TTYStdinWriter`） | ⚠️ **协议本身不用改**（它是 v1 自己的协议，iSH 也实现它），但 `SSHShellSession` 的实现要整个重写为“`withPTY` 外面包一层长驻壳”（见 §3.5）。**前置条件：`withPTY` 在 iOS 17 上可用（@available 疑云，CI 第一门禁）** |
| `connect(server:) -> SSHShellSession` | `SSHClient.connect(to: SSHClientSettings)` + `withPTY(PseudoTerminalRequest(term: "xterm-256color", 80x24))` | 能，但壳层要解决：闭包转长驻、LANG 环境变量拒收问题（§3.7）、exit code 提取（§3.5） |
| `openSFTP(server:) -> SFTPClient` | `SSHClient.openSFTP() -> Citadel.SFTPClient` | 能，但 v1 的 `SFTPClient` 类必须改名（撞名，§4.1）；`close()` 同步化要壳里处理 |
| `exec(server:command:onOutput:) -> (output: String, exitCode: Int)` | `executeCommandStream` | 能，但必须用流式版（缓冲版非 0 抛错、整输出进内存）；600 秒超时壳里加；`onOutput` 按流的到达顺序回调 |
| `SFTPClient.listDirectory(_:) -> [SFTPEntry]` | `listDirectory(atPath:) -> [SFTPMessage.Name]` | 能，壳里过滤 `.`/`..`、排序、从 attributes 换算 `SFTPEntry`（§4.3） |
| `SFTPClient.download(remotePath:to:) / upload(localURL:to:)` | `openFile` + `SFTPFile.read(from:length:)` / `write(_:at:)` 循环 | 能，流式 32KB 分块；**不要用 `readAll()`**；progress 回调壳里按累计字节数调 |
| `SFTPClient.rename(from:to:)` | `rename(at:to:flags: = 0)` | 能 |
| `SFTPClient.delete(entry:)` | `remove(at:)`（文件）/ `rmdir(at:)`（目录，按 `entry.isDirectory` 分支） | 能 |
| `SFTPClient.canonicalPath(_:)` | `getRealPath(atPath:) -> String` | 能 |
| `SFTPClient.close()`（同步、幂等） | `close() async throws` | ⚠️ 签名可保持同步，但内部要起 Task 调 async close 并消化错误；语义上“关 SFTP 子通道 + 关 SSH 连接”要壳里保证（Citadel 的 close 只关 SFTP channel，SSHClient 还要另行 `close()`——v1 现在是两个一起关） |
| F18 主机密钥变更警告 | `SSHHostKeyValidator.custom(v1 delegate)` | 能，错误回传路径待 CI 核对（§3.4） |
| 私钥先试、密码后试 | `SSHAuthenticationMethod.custom(v1 delegate)` | 能（现成工厂撑不住，见 §3.3） |
| `OpenSSHKeyParser`（ed25519/ECDSA/PKCS#8） | Citadel 只有 ed25519/RSA 的 OpenSSH 解析；ECDSA 未核实到 | **保留 v1 解析器**（§5） |
| 跳板机（v4） | `jump(to:)`，可链式 | 能 |
| 端口转发（v4） | `createDirectTCPIPChannel` | ⚠️ 只有 SSH 侧通道；本地监听 + 双向 glue 全是壳里自己写的（§7） |

### 撑不住 / 要壳里补的地方（汇总）

1. `withPTY`/`withTTY`/`TTYOutput` 的 `@available(macOS 15.0, *)`——iOS 17 上能不能调，**CI 第一门禁**，不过则迁移路线作废。
2. `SSHClient` 不是 actor 且未见 `Sendable`——共享实例的线程安全要壳里解决。
3. 两段认证、600 秒/30 秒超时、SFTP 请求超时——壳里自己实现。
4. LANG 环境变量：Citadel 的 env 参数拒收即整单失败，v1 是忽略继续——要另想办法或接受行为变化（真机验）。
5. `SFTPClient` 类名撞名——v1 的类必须改名。
6. `listDirectory` 的 `.`/`..`、排序、目录句柄关闭——壳里补/核实。
7. 本地端口监听 + glue——v4 全是新代码。
8. 错误全部要重映射回 v1 的中文错误体系。
9. `Package.resolved` 与 `Package.swift` 的 fork 来源不一致（Joannis vs Wellz26）——CI 必须确认实际落包。

---

## 10. 三个最大风险点

1. **`withPTY` 可能在 iOS 上根本调不了**（§3.5）。`withPTY`/`withTTY`/`TTYOutput` 只标 `@available(macOS 15.0, *)`，没有 iOS 可用性；Package.swift 又说支持 iOS 17。两者矛盾，文档和 README 都没解释。这是 interactive shell 的唯一现成入口——如果 CI 编译报 unavailable，迁移就失去最大意义（shell 得退回手写 NIOSSH），必须先验证再动手写别的。
2. **fork 是老版本线 + 来源不一致**（§1、§2）。Wellz26 fork 0.3.4 是 2023 年左右的 NIOSSH，而 v1 现在用的是 Apple 0.15.2；上游 `Package.resolved` 钉的却是 Joannis fork。老 fork 是否缺安全修复（例如 CVE-2026-43798 的 ECDSA 校验）、API 与 v1 现在用的 NIOSSH 是否有出入、`String(openSSHPublicKey:)` 等符号是否存在，都只能 CI 见分晓。**不要先删 Apple 包再发现编不过**——先在分支里加 Citadel、确认解图与编译，再删旧包。
3. **闭包式 shell + 异步 close + 重连语义的三处形态变化**（§3.5、§8）。`withPTY` 的 perform 闭包返回即关通道、`close()` 全是 async、重连只换 session 不换通道——这三处都和 v1“长驻会话对象”的假设拧着。壳写得不好会在真机上表现为：终端页退出才关不掉、切后台回来 shell 假活着、重连后旧会话还显示在线。建议迁移先做一个最小壳（connect + withPTY 跑通 + close 干净）真机验过，再动 SFTP/exec。

---

## 11. 迁移检查清单（给迁移工人，按顺序做）

### 门禁（不过就停下，先汇报）

- [ ] 1. 新分支里先加 Citadel **0.12.1（exact）**，**不删** Apple 包之前先看 Xcode 解图会不会报重复 product——预期会报（§2），报了再删 Apple swift-nio-ssh 包引用。删后看 App 的 `Package.resolved`：`swift-nio-ssh` 的 repositoryURL 是 Wellz26 还是 Joannis、版本是多少；swift-nio / swift-crypto 落在哪个版本（预期 2.84.0 / 3.12.3）。
- [ ] 2. iOS 17 target 上最小调用编译：`SSHClient.connect(to:)`、`client.withPTY(SSHChannelRequestEvent.PseudoTerminalRequest(...))`、`client.openSFTP()`、`client.executeCommandStream(...)`、`client.jump(to:)`、`client.createDirectTCPIPChannel(using:initialize:)`——**有一项报 unavailable/不存在就停下汇报**，不要绕。
- [ ] 3. `String(openSSHPublicKey:)`、`NIOSSHPrivateKey(ed25519Key:/p256Key:/p384Key:/p521Key:)`、`NIOSSHHandler` 等 v1 保留代码要用的符号在 fork 里是否存在——`OpenSSHKeyParser.swift` 全文件编译通过为准。
- [ ] 4. ECDSA 的 OpenSSH 文件：确认 Citadel 是否有 `P256/P384/P521` 的 `init(ssh…)` 入口；没有则 v1 解析器原样保留（预期结论）。

### 依赖与工程

- [ ] 5. 删 `apple/swift-nio-ssh`（≥0.15.2）包引用及 target 的 `NIOSSH` 直引；加 `orlandos-nl/Citadel` 0.12.1 exact；`apple/swift-nio` 保留（≥2.81.0）；`apple/swift-crypto` 下限抬到 ≥3.12.3；`SwiftTerm` 不动。
- [ ] 6. 全量编译 + 解决 `SFTPClient` 撞名（v1 的类改名，调用方同步改）；`import NIOSSH` 的文件确认解析到 fork。
- [ ] 7. LICENSE/NOTICE 加 Citadel（MIT）及 NIOSSH fork（Apache-2.0）声明。

### 连接与认证

- [ ] 8. `SSHClientSettings` 组装：host/port（Server 模型）、`authenticationMethod` 闭包每次新建 `SSHAuthenticationMethod.custom(新建的 SSHUserAuthDelegate)`（私钥先试、密码后试；delegate 不复用）、`hostKeyValidator: .custom(新建的 SSHHostKeyDelegate)`（F18 逻辑原样搬）、`connectTimeout` 30 秒；`reconnect: .never`（用 `connect(host:port:…reconnect:)` 重载或 `connect(to:)` 默认）。
- [ ] 9. host key 错误回传：真机/测试服务器上分别测“首次连接（unknown）”“key 变了（mismatch）”“密码错”“私钥错”，确认抛出的错误能还原成 v1 的 `unknownHostKey/hostKeyMismatch/authenticationFailed`，不是笼统的连接失败。
- [ ] 10. 10 秒握手超时（`ClientHandshakeHandler`）在弱网下是否误杀，实测后决定要不要在壳里重试。

### Shell

- [ ] 11. `SSHShellSession` 重写为 withPTY 壳：`perform` 内泵 `TTYOutput` → `AsyncStream<Data>`、等关闭信号；`send`→`writer.write`、`resize`→`writer.changeSize`、`close()` 同步幂等（内部 Task 关通道）；`onExit` 从 `CommandFailed(exitCode:)` 取码。
- [ ] 12. LANG=C.UTF-8：先在 AcceptEnv 关闭的服务器上测 `withPTY(environment: [LANG])` 是否整单失败；失败则改方案（不走 env 参数），并真机验中文键盘。
- [ ] 13. 终端页真机验：输入/输出分批、resize、EOF、退出码、后台切回、close 后不泄漏。

### exec

- [ ] 14. `exec` 用 `executeCommandStream` 重写：合并 stdout/stderr 到达顺序、`onOutput` 逐块回调、捕获 `CommandFailed` 取 exitCode、600 秒超时壳里加；不用两个缓冲版 `executeCommand`。

### SFTP

- [ ] 15. v1 `SFTPClient` 改名；`openSFTP` 壳：`SSHClient.openSFTP()` + `close()` 时同时关 SSHClient。
- [ ] 16. `listDirectory` 壳：过滤 `.`/`..`、目录优先 + `localizedStandardCompare` 排序、从 `SFTPMessage.Name.attributes` 换算 `SFTPEntry`（S_IFMT 位、size、mtime）；核实目录句柄是否关闭。
- [ ] 17. `download/upload` 用 `openFile` + 32KB 循环实现，**禁用 `readAll()`**；加 progress 回调变体（每块调一次，累计字节数）。
- [ ] 18. `rename/delete/canonicalPath` 对上 `rename(at:to:)` / `remove(at:)`+`rmdir(at:)` / `getRealPath(atPath:)`；`SFTPError` 从 `SFTPError.errorStatus` 的 status code 重新映射回中文错误。
- [ ] 19. `SFTPOpenFileFlags` 的精确 case 名（`.create` / `.truncate` / `.forceCreate` 等）以 CI 为准。

### 跳板机 / 端口转发（v4，先核 API、后实现）

- [ ] 20. `jump(to:)` 链式多跳实测：每跳独立 settings、每跳独立 hostKeyValidator 实例、F18 各跳分别校验。
- [ ] 21. 端口转发：本地 `ServerBootstrap` 监听 + 每连接建 `createDirectTCPIPChannel` + 自写双向 glue（Citadel 不提供监听和 glue）；`originatorAddress` 的填法按 README 例子。

### 收尾

- [ ] 22. 全量编译 + 真机回归：连接（密码/私钥/首次 key/变 key）、shell 中文、exec（含非 0 退出与大输出）、SFTP 列表/下载/上传/改名/删除/大文件。
- [ ] 23. 本笔记里标“待 v3 CI 核对”的项逐项划掉或更新结论，不要留着过夜。
