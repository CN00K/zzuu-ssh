//  zzuu-ssh — App 入口：建 ServerStore / AppSettings / TerminalSessionStore，
//  注入环境，根视图 ContentView；BiometricLock 用共享单例注入。
import SwiftUI

@main
struct zzuu_sshApp: App {
    // 启动路径只做最轻的事：建几个 store、显示列表。
    // 这里绝不碰 ISHRuntime（不 boot、不 ensureWorkspace、不预热）：
    // iSH 只在用户第一次进“本地终端”Tab 时由视图层启动，
    // 或在会话容器里点本地 tab 的“启动本地终端”时启动。
    // 冷启动恢复也不在这里做：ContentView 在生物锁解开后才触发一次 restore。
    // 注意：BiometricLock 由安全工人提供（Services/BiometricLock.swift，
    // 已落地，接口与约定一致：BiometricLock.shared）；v3 CI 编译时核对。
    @State private var serverStore = ServerStore()
    @State private var settings = AppSettings()
    @State private var sessionStore = TerminalSessionStore()
    @State private var biometricLock = BiometricLock.shared

    init() {
        // v4 状态告警：注册后台刷新任务。闭包只捕获局部 store（ServerStore
        // 是 class），不捕获 self，避开 App 结构体初始化期的 self 捕获问题；
        // _serverStore 用同一个实例初始化，保证前后台读到的是同一份服务器列表。
        // v3 CI 编译时核对：BGTaskScheduler.register 的调用位置与闭包签名。
        let store = ServerStore()
        _serverStore = State(initialValue: store)
        StatusAlertService.registerBackgroundTask(serversProvider: { store.servers })
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(serverStore)
                .environment(settings)
                .environment(sessionStore)
                .environment(biometricLock)
                .preferredColorScheme(settings.colorScheme)
                // v4 F13：小组件深链（见 WidgetServerCache.swift 末尾注释）。
                // openServer 经 DeepLinkStore 中转由列表页开详情页；
                // connectServer 直接连上并打开会话。
                .onOpenURL { url in
                    guard let link = WidgetDeepLink.parse(url),
                          let server = serverStore.servers.first(where: { $0.id == link.serverID })
                    else { return }
                    switch link {
                    case .openServer:
                        DeepLinkStore.shared.pendingServerID = server.id
                    case .connectServer:
                        Task {
                            try? await sessionStore.open(server: server)
                            sessionStore.isContainerPresented = true
                        }
                    }
                }
        }
    }
}
