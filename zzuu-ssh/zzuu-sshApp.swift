//  zzuu-ssh — App 入口：建 ServerStore / AppSettings / TerminalSessionStore，
//  注入环境，根视图 ContentView；BiometricLock 用共享单例注入。
import SwiftUI
// (第 7 轮 L-06) Spotlight 跳转（CSSearchableItemActionType）要这个 import。
import CoreSpotlight

@main
struct zzuu_sshApp: App {
    // 启动路径只做最轻的事：建几个 store、显示列表。
    // 这里绝不碰 ISHRuntime（不 boot、不 ensureWorkspace、不预热）：
    // iSH 只在用户第一次进“本地终端”Tab 时由视图层启动，
    // 或在会话容器里点本地 tab 的“启动本地终端”时启动。
    // 冷启动恢复也不在这里做：ContentView 在生物锁解开后才触发一次 restore。
    // 注意：BiometricLock 由安全工人提供（Services/BiometricLock.swift，
    // 已落地，接口与约定一致：BiometricLock.shared）；v3 CI 编译时核对。
    // 第 4 轮审计 C-01：这里只声明、不构造。ServerStore 只能建一次
    //（在 init 里），否则 @State 初始值先建一个、init 里又建一个，
    // 两个实例两套 ModelContext 管同一份库，后台告警还会读到被丢弃
    // 的那个。以前写的是 `@State private var serverStore = ServerStore()`。
    @State private var serverStore: ServerStore
    @State private var settings = AppSettings()
    @State private var sessionStore = TerminalSessionStore()
    @State private var biometricLock = BiometricLock.shared

    init() {
        // v4 状态告警：注册后台刷新任务。闭包只捕获局部 store（ServerStore
        // 是 class），不捕获 self，避开 App 结构体初始化期的 self 捕获问题；
        // _serverStore 用同一个实例初始化，保证前后台读到的是同一份服务器列表。
        // v3 CI 编译时核对：BGTaskScheduler.register 的调用位置与闭包签名。
        // (第 8 轮 M-08) 后台启动时跳过 Spotlight 索引与 CloudKit 首次拉取
        //（ServerStore init 的 isBackgroundLaunch 分支），别挤占 25 秒后台
        // 预算；回到前台第一次 .active 时由 ContentView 调
        // resumeDeferredStartupWork() 补跑。
        // 需真机验证：BGTask 拉起时 App.init 跑到的那一刻，applicationState
        // 是否已是 .background——若读到的是 .inactive，本分支会误判成前台
        // 启动、照常做全量工作（行为与今天相同，不更差，只是不省预算）。
        let store = ServerStore(isBackgroundLaunch: UIApplication.shared.applicationState == .background)
        _serverStore = State(initialValue: store)
        StatusAlertService.registerBackgroundTask(serversProvider: { store.servers })
        // (第 7 轮 H-02) 注册 ≠ 排程：以前只 register 不 submit，用户不进
        // 设置页拨开关就永远排不上第一次任务。这里启动时排一次；
        // scheduleBackgroundRefresh 内部已有 guard anyMetricEnabled，
        // 开关全关时不排，安全。
        StatusAlertService.shared.scheduleBackgroundRefresh()
        // (第 7 轮 M-07) 通知点按路由：delegate 必须在启动早期设置，
        // 后台启动的 App 也要能接住点通知的动作。
        StatusAlertService.setupNotificationDelegate()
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
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    // (第 7 轮 L-06) Spotlight 点按：解析出的 id 走
                    // DeepLinkStore.pendingServerID 同款路径，消费时过同一把
                    // 锁校验（第 3 轮 S-03），不要在新入口里漏掉。
                    if let id = SpotlightIndexer.handleUserActivity(activity) {
                        DeepLinkStore.shared.pendingServerID = id
                    }
                }
                .onOpenURL { url in
                    // 外部文件「用 zzuu-ssh 打开」（Info.plist 已声明
                    // CFBundleDocumentTypes）：读成 Data 交 DeepLinkStore，
                    // ContentView 弹添加服务器页走私钥导入流程，不静默存。
                    // 锁着时只暂存，解锁后才弹（同深链 S-03 口径）。
                    if url.isFileURL {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        // (第 7/10 轮 M08) 以前 try? 吞错 + 读完才查大小：
                        // 打不开 / 超限都静默无反馈，用户以为 App 没反应；
                        // 且超大文件先整读进内存才发现超限。改：先查大小
                        // 再读，失败经 DeepLinkStore 中转错误文案到列表页
                        // 弹框（App 入口没有视图层）。
                        let fileName = url.lastPathComponent
                        do {
                            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                            if values.isRegularFile == false {
                                DeepLinkStore.shared.reportFileOpenError(
                                    "无法导入「\(fileName)」：这不是一个普通文件。")
                                return
                            }
                            if let fileSize = values.fileSize, fileSize > 1_048_576 {
                                DeepLinkStore.shared.reportFileOpenError(
                                    "无法导入「\(fileName)」：文件过大（超过 1 MB），私钥文件通常只有几 KB，请确认选对了文件。")
                                return
                            }
                            let data = try Data(contentsOf: url)
                            // 大小查不到时（fileSize 为 nil）读后仍兜底核一遍。
                            guard data.count <= 1_048_576 else {
                                DeepLinkStore.shared.reportFileOpenError(
                                    "无法导入「\(fileName)」：文件过大（超过 1 MB），私钥文件通常只有几 KB，请确认选对了文件。")
                                return
                            }
                            guard !data.isEmpty else {
                                DeepLinkStore.shared.reportFileOpenError(
                                    "无法导入「\(fileName)」：文件是空的。")
                                return
                            }
                            DeepLinkStore.shared.pendingPrivateKeyImport =
                                PendingPrivateKeyImport(data: data, fileName: fileName)
                        } catch {
                            DeepLinkStore.shared.reportFileOpenError(
                                "无法打开「\(fileName)」：\(error.localizedDescription)")
                        }
                        return
                    }
                    guard let link = WidgetDeepLink.parse(url),
                          let server = serverStore.servers.first(where: { $0.id == link.serverID })
                    else { return }
                    // 第 3 轮审计 S-03：深链不能绕过生物锁。锁着时只暂存，
                    // 不执行；解锁后由 ContentView 消费暂存的连接请求。
                    if biometricLock.isEnabled && !biometricLock.isUnlocked {
                        switch link {
                        case .openServer:
                            DeepLinkStore.shared.pendingServerID = server.id
                        case .connectServer:
                            DeepLinkStore.shared.pendingConnectServerID = server.id
                        }
                        return
                    }
                    switch link {
                    case .openServer:
                        DeepLinkStore.shared.pendingServerID = server.id
                    case .connectServer:
                        // (第 7 轮 M-03) 以前 try? 吞错后仍无条件弹容器：
                        // 失败时容器里是空的，且未知主机时用户永远看不到
                        // 指纹确认框（F18）。只在成功时弹容器；失败时把错
                        // 误/指纹请求经 DeepLinkStore 中转到列表页处理。
                        Task {
                            do {
                                try await sessionStore.open(server: server)
                                sessionStore.isContainerPresented = true
                            } catch let error as SSHConnectionError {
                                switch error {
                                case .unknownHostKey(let fingerprint, let keyString):
                                    // (第 8 轮 M-04) host/port 一并写进中转：
                                    // 失败当时的快照，消费与保存都用它。
                                    DeepLinkStore.shared.pendingHostKeyRequest = HostKeyRequest(serverID: server.id, host: server.host, port: server.port, fingerprint: fingerprint, keyString: keyString)
                                case .hostKeyMismatch(let fingerprint, let keyString):
                                    DeepLinkStore.shared.pendingMismatchRequest = HostKeyRequest(serverID: server.id, host: server.host, port: server.port, fingerprint: fingerprint, keyString: keyString)
                                default:
                                    DeepLinkStore.shared.pendingConnectError = error.localizedDescription
                                }
                            } catch {
                                DeepLinkStore.shared.pendingConnectError = error.localizedDescription
                            }
                        }
                    }
                }
        }
    }
}
