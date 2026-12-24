//  zzuu-ssh — 小组件深链的状态中转（F13，v4）
//
//  onOpenURL（App 入口）只写 pendingServerID，不直接碰导航；
//  ServerListView 消费它（打开详情页），ContentView 看到它切回“服务器”Tab。
//  用 shared 单例，不走 environment——深链在 App 启动极早期就可能到达，
//  那时 environment 还没建好。
import Foundation

/// (第 18 轮) 小组件“连接”的主机指纹请求：元组不能遵循 Equatable，
/// `.onChange(of:)` 要求值是 Equatable，所以用 struct 装。
/// host / port 是失败当时的快照（第 8 轮 M-04）。
struct HostKeyRequest: Equatable {
    let serverID: UUID
    let host: String
    let port: Int
    let fingerprint: String
    let keyString: String
}

/// 外部文件「用 zzuu-ssh 打开」带进来的私钥（2026-12-20）：
/// App 入口 onOpenURL 读成 Data 后暂存这里，ContentView 消费后
/// 弹添加服务器页走同一套导入流程（不静默存）。
struct PendingPrivateKeyImport: Equatable, Identifiable {
    let id = UUID()
    let data: Data
    let fileName: String
}

@Observable
final class DeepLinkStore {
    static let shared = DeepLinkStore()

    /// (第 7/10 轮 M07) 暂存有效期：深链 / 文件导入 / 错误与指纹请求
    /// 锁着时先暂存、解锁后消费；暂存超过 2 分钟视为过期，读时丢弃。
    /// 否则几小时前点的小组件“连接”、打开的私钥文件，会在某次解锁时
    /// 突然执行 / 弹出来，用户根本对不上是哪次操作。
    /// 实现：对外仍是同名 pending* 计算属性（消费方 ContentView /
    /// ServerListView 不用改），内部 backing + 写入时间戳；getter 发现
    /// 过期就清掉 backing 并返回 nil。写入 nil（消费后清位）同时清
    /// 时间戳。@Observable 对 backing 的读写照常追踪，onChange 仍触发。
    private static let pendingTTL: TimeInterval = 120

    private var pendingServerIDStorage: UUID?
    private var pendingServerIDAt: Date?
    private var pendingConnectServerIDStorage: UUID?
    private var pendingConnectServerIDAt: Date?
    private var pendingConnectErrorStorage: String?
    private var pendingConnectErrorAt: Date?
    private var pendingHostKeyRequestStorage: HostKeyRequest?
    private var pendingHostKeyRequestAt: Date?
    private var pendingMismatchRequestStorage: HostKeyRequest?
    private var pendingMismatchRequestAt: Date?
    private var pendingPrivateKeyImportStorage: PendingPrivateKeyImport?
    private var pendingPrivateKeyImportAt: Date?

    /// 读暂存：为空或已过期返回 nil；过期时顺手清掉 backing
    ///（私钥 Data 不留内存）。时间戳缺失（理论上不会）按过期处理。
    private func fresh<T>(_ value: T?, at: Date?, clear: () -> Void) -> T? {
        guard let value else { return nil }
        guard let at, Date().timeIntervalSince(at) <= Self.pendingTTL else {
            clear()
            return nil
        }
        return value
    }

    /// 小组件点“状态”进来的服务器 id；消费后置 nil。
    var pendingServerID: UUID? {
        get {
            fresh(pendingServerIDStorage, at: pendingServerIDAt) {
                pendingServerIDStorage = nil
                pendingServerIDAt = nil
            }
        }
        set {
            pendingServerIDStorage = newValue
            pendingServerIDAt = newValue == nil ? nil : Date()
        }
    }

    /// 小组件点“连接”进来的服务器 id；锁着时先暂存，解锁后才执行连接
    ///（第 3 轮审计 S-03：深链不能绕过生物锁直接连）。消费后置 nil。
    var pendingConnectServerID: UUID? {
        get {
            fresh(pendingConnectServerIDStorage, at: pendingConnectServerIDAt) {
                pendingConnectServerIDStorage = nil
                pendingConnectServerIDAt = nil
            }
        }
        set {
            pendingConnectServerIDStorage = newValue
            pendingConnectServerIDAt = newValue == nil ? nil : Date()
        }
    }

    /// (第 7 轮 M-03) 小组件“连接”失败时 App 入口暂存的错误文案；
    /// 列表页消费后置 nil，弹 errorMessage。不直接弹 alert：App 入口
    /// 没有视图层，错误只能经这里中转到列表页。
    /// (第 7/10 轮 M08) 外部文件打开失败也走这条通道（见
    /// reportFileOpenError）：列表页消费的是通用 errorMessage 弹框，
    /// 不新开没人消费的中转位，否则反馈永远显示不出来。
    var pendingConnectError: String? {
        get {
            fresh(pendingConnectErrorStorage, at: pendingConnectErrorAt) {
                pendingConnectErrorStorage = nil
                pendingConnectErrorAt = nil
            }
        }
        set {
            pendingConnectErrorStorage = newValue
            pendingConnectErrorAt = newValue == nil ? nil : Date()
        }
    }

    /// (第 7/10 轮 M08) 外部文件「用 zzuu-ssh 打开」失败时中转错误文案：
    /// App 入口没有视图层，写进 pendingConnectError，由列表页现有的
    /// errorMessage 弹框显示（锁着时暂存、解锁后弹，同 M07 时效）。
    func reportFileOpenError(_ message: String) {
        pendingConnectError = message
    }

    /// (第 7 轮 M-03) 小组件“连接”遇到未知主机时暂存的指纹确认请求；
    /// 列表页消费后置 nil，交给现有的 pendingHostKey 确认框（F18）。
    /// (第 8 轮 M-04) host / port 是失败当时拍的快照：小组件连接失败到
    /// 用户点“信任”的时间窗口里，服务器可能在另一入口被改了地址；
    /// 保存时必须用快照值，不能用消费时重查的当前值，否则会把 key
    /// 存到错主机上（旧主机下次仍弹未知主机，新主机被错误信任）。
    var pendingHostKeyRequest: HostKeyRequest? {
        get {
            fresh(pendingHostKeyRequestStorage, at: pendingHostKeyRequestAt) {
                pendingHostKeyRequestStorage = nil
                pendingHostKeyRequestAt = nil
            }
        }
        set {
            pendingHostKeyRequestStorage = newValue
            pendingHostKeyRequestAt = newValue == nil ? nil : Date()
        }
    }

    /// (第 7 轮 M-03) 小组件“连接”遇到主机指纹变化时暂存的警告请求；
    /// 列表页消费后置 nil，交给现有的 pendingMismatch 警告框（F18）。
    /// (第 8 轮 M-04) host / port 同上，是失败当时的快照。
    var pendingMismatchRequest: HostKeyRequest? {
        get {
            fresh(pendingMismatchRequestStorage, at: pendingMismatchRequestAt) {
                pendingMismatchRequestStorage = nil
                pendingMismatchRequestAt = nil
            }
        }
        set {
            pendingMismatchRequestStorage = newValue
            pendingMismatchRequestAt = newValue == nil ? nil : Date()
        }
    }

    /// 外部打开的私钥文件；锁着时先暂存，解锁后才弹添加页。消费后置 nil。
    var pendingPrivateKeyImport: PendingPrivateKeyImport? {
        get {
            fresh(pendingPrivateKeyImportStorage, at: pendingPrivateKeyImportAt) {
                pendingPrivateKeyImportStorage = nil
                pendingPrivateKeyImportAt = nil
            }
        }
        set {
            pendingPrivateKeyImportStorage = newValue
            pendingPrivateKeyImportAt = newValue == nil ? nil : Date()
        }
    }

    private init() {}
}
