//  zzuu-ssh — 小组件深链的状态中转（F13，v4）
//
//  onOpenURL（App 入口）只写 pendingServerID，不直接碰导航；
//  ServerListView 消费它（打开详情页），ContentView 看到它切回“服务器”Tab。
//  用 shared 单例，不走 environment——深链在 App 启动极早期就可能到达，
//  那时 environment 还没建好。
import Foundation

@Observable
final class DeepLinkStore {
    static let shared = DeepLinkStore()

    /// 小组件点“状态”进来的服务器 id；消费后置 nil。
    var pendingServerID: UUID?

    /// 小组件点“连接”进来的服务器 id；锁着时先暂存，解锁后才执行连接
    ///（第 3 轮审计 S-03：深链不能绕过生物锁直接连）。消费后置 nil。
    var pendingConnectServerID: UUID?

    /// (第 7 轮 M-03) 小组件“连接”失败时 App 入口暂存的错误文案；
    /// 列表页消费后置 nil，弹 errorMessage。不直接弹 alert：App 入口
    /// 没有视图层，错误只能经这里中转到列表页。
    var pendingConnectError: String?

    /// (第 7 轮 M-03) 小组件“连接”遇到未知主机时暂存的指纹确认请求；
    /// 列表页消费后置 nil，交给现有的 pendingHostKey 确认框（F18）。
    /// (第 8 轮 M-04) host / port 是失败当时拍的快照：小组件连接失败到
    /// 用户点“信任”的时间窗口里，服务器可能在另一入口被改了地址；
    /// 保存时必须用快照值，不能用消费时重查的当前值，否则会把 key
    /// 存到错主机上（旧主机下次仍弹未知主机，新主机被错误信任）。
    var pendingHostKeyRequest: (serverID: UUID, host: String, port: Int, fingerprint: String, keyString: String)?

    /// (第 7 轮 M-03) 小组件“连接”遇到主机指纹变化时暂存的警告请求；
    /// 列表页消费后置 nil，交给现有的 pendingMismatch 警告框（F18）。
    /// (第 8 轮 M-04) host / port 同上，是失败当时的快照。
    var pendingMismatchRequest: (serverID: UUID, host: String, port: Int, fingerprint: String, keyString: String)?

    private init() {}
}
