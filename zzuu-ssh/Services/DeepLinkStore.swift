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

    private init() {}
}
