//  zzuu-ssh — 根视图：服务器 / 本地终端两个 Tab + 会话容器覆盖层 + 生物锁
//
//  会话容器（TerminalContainerView）常驻挂载在 TabView 上面，用位移 + 透明
//  显示/隐藏，绝不卸载——TerminalPageView 的 onDisappear 会关数据源，
//  卸载容器等于断掉全部会话；回列表只是把容器滑下去，会话继续在后台跑。
//  生物锁：开启且未解锁时整屏盖 LockView，解锁后才显示内容；冷启动恢复
//  只在解锁后跑一次（store 自己记 hasRestored 防重复）。
//  BiometricLock / LockView 由安全工人提供（Services/BiometricLock.swift，
//  已落地，接口与约定一致：shared / isEnabled / isUnlocked / LockView() 无参）。
import SwiftUI

struct ContentView: View {
    // 这里只搭 Tab 架子，不做任何启动重活，更不碰 ISHRuntime。
    // iSH 只在用户第一次进“本地终端”Tab 时由 LocalTerminalView 的 onAppear 启动，
    // 或在会话容器里点本地 tab 的“启动本地终端”时由 TerminalSessionStore 启动。
    @Environment(ServerStore.self) private var serverStore
    @Environment(TerminalSessionStore.self) private var sessionStore
    @Environment(BiometricLock.self) private var lock
    /// 第 3 轮审计 S-05：退到后台就重锁（lock() 以前零调用）。
    @Environment(\.scenePhase) private var scenePhase

    // v4 F13：小组件深链点进来时切回“服务器”Tab（详情页由列表页打开）。
    @State private var selectedTab = 0
    @State private var deepLink = DeepLinkStore.shared
    /// 外部打开私钥文件时弹的添加服务器页（带私钥数据进去走导入流程）。
    @State private var keyImportSheet: PendingPrivateKeyImport?

    var body: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                // (第 5 轮 H1) 告知列表是否当前 Tab：切走后停其状态轮询。
                ServerListView(isActiveTab: selectedTab == 0)
                    .tabItem {
                        Label("服务器", systemImage: "server.rack")
                    }
                    .tag(0)

                LocalTerminalView()
                    .tabItem {
                        Label("本地终端", systemImage: "terminal")
                    }
                    .tag(1)
            }
            .tint(.mistAccent)
            // 纸感底栏：纸面实色 + 发丝线，不用系统毛玻璃材质。
            .toolbarBackground(Color.cardBackground, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
            .onChange(of: deepLink.pendingServerID) { _, id in
                if id != nil { selectedTab = 0 }
            }

            TerminalContainerView()
                // 第 5 轮 U-19：隐藏偏移原来用 UIScreen.main.bounds.height，
                // 旋转不触发 body 重算，竖屏藏好后转横屏会露边；改成固定 2000
                //（远超任何 iPhone 屏幕高），opacity(0) 本来就兜底藏着。
                .offset(y: sessionStore.isContainerPresented ? 0 : 2000)
                .opacity(sessionStore.isContainerPresented ? 1 : 0)
                .allowsHitTesting(sessionStore.isContainerPresented)
                .disabled(!sessionStore.isContainerPresented)
                .animation(.easeInOut(duration: 0.25), value: sessionStore.isContainerPresented)

            if lock.isEnabled && !lock.isUnlocked {
                LockView()
            }
        }
        .task(id: lock.isUnlocked) {
            // (第 8 轮 M-08) 后台启动时跳过的 Spotlight 索引与 CloudKit 拉取，
            // 回到前台补跑；scenePhase 不是 .active 时不跑（BGTask 拉起时场景
            // 也可能挂载，那次不补）。前台正常启动时 init 里已做过，
            // resumeDeferredStartupWork 内部有幂等守卫，直接返回。
            if scenePhase == .active { serverStore.resumeDeferredStartupWork() }
            await restoreIfUnlocked()
        }
        // 第 3 轮审计 S-05：退到后台就重锁（立即锁，无宽限期）。
        // 后台任务（状态告警 BGTask、iCloud 同步）仍直接读 Keychain，
        // 只锁界面，不锁后台同步/状态检查（见 S-07 的说明）。
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                lock.lock()
            } else if phase == .active {
                // (第 8 轮 M-08) 后台启动时拦下的启动工作，回到前台时补跑
                //（与上面 .task 里的是同一触发点，两处都调、幂等守卫防重复）。
                serverStore.resumeDeferredStartupWork()
                // (第 7 轮 M-05) 后台启动时拦下的恢复，回到前台时补跑。
                Task { await restoreIfUnlocked() }
            }
        }
        // (第 7 轮 M-03) 小组件连接失败/指纹确认时也切回“服务器”Tab，
        // 否则列表页的弹框用户看不到（容器没弹出来，人还在别的 Tab）。
        .onChange(of: deepLink.pendingConnectError) { _, error in
            if error != nil { selectedTab = 0 }
        }
        .onChange(of: deepLink.pendingHostKeyRequest) { _, request in
            if request != nil { selectedTab = 0 }
        }
        .onChange(of: deepLink.pendingMismatchRequest) { _, request in
            if request != nil { selectedTab = 0 }
        }
        // 外部打开的私钥：切回服务器 Tab 并弹添加页；锁着时不弹，
        // 解锁后由下面 onChange(lock.isUnlocked) 补弹。
        .onChange(of: deepLink.pendingPrivateKeyImport) { _, pending in
            if pending != nil { selectedTab = 0; presentKeyImportIfUnlocked() }
        }
        .onChange(of: lock.isUnlocked) { _, _ in
            presentKeyImportIfUnlocked()
        }
        .sheet(item: $keyImportSheet) { pending in
            AddServerView(server: nil, initialKeyData: pending.data,
                          initialKeyFileName: pending.fileName)
        }
    }

    private func presentKeyImportIfUnlocked() {
        guard !lock.isEnabled || lock.isUnlocked,
              let pending = deepLink.pendingPrivateKeyImport else { return }
        deepLink.pendingPrivateKeyImport = nil
        keyImportSheet = pending
    }

    /// 冷启动恢复 + 消费暂存的深链连接请求（第 3 轮 S-03）。
    /// 锁没解开不恢复；解开后恢复一次（store 内 hasRestored 守着不重复跑）。
    /// 注意：isUnlocked 启动时恒为 false，开关关闭时也没人调 unlock()，
    /// 所以关掉锁时直接按“已解锁”算，否则恢复永远等不到解锁。
    /// (第 7 轮 M-05) 后台启动时不跑：BGTask 拉起 App 时场景也可能挂载，
    /// restore 末尾的自动重连会挤占 25 秒后台预算；只在 scenePhase == .active
    /// 时跑，后台启动的那次由 onChange(of: scenePhase) 回到前台时补跑。
    /// restore 内 hasRestored 守着，两路都调也不会重复跑。
    private func restoreIfUnlocked() async {
        guard lock.isUnlocked || !lock.isEnabled else { return }
        guard scenePhase == .active else { return }
        await sessionStore.restore(servers: serverStore.servers)
        // 第 3 轮审计 S-03：锁着时暂存的深链连接请求，解锁后在这里执行。
        if let connectID = deepLink.pendingConnectServerID {
            deepLink.pendingConnectServerID = nil
            if let server = serverStore.servers.first(where: { $0.id == connectID }) {
                // (第 7 轮 M-03) 同 zzuu-sshApp 的 onOpenURL：失败不弹空容器，
                // 错误/指纹请求经 DeepLinkStore 中转到列表页。
                do {
                    try await sessionStore.open(server: server)
                    sessionStore.isContainerPresented = true
                } catch let error as SSHConnectionError {
                    switch error {
                    case .unknownHostKey(let fingerprint, let keyString):
                        // (第 8 轮 M-04) host/port 一并写进中转（失败当时的快照）。
                        deepLink.pendingHostKeyRequest = HostKeyRequest(serverID: server.id, host: server.host, port: server.port, fingerprint: fingerprint, keyString: keyString)
                    case .hostKeyMismatch(let fingerprint, let keyString):
                        deepLink.pendingMismatchRequest = HostKeyRequest(serverID: server.id, host: server.host, port: server.port, fingerprint: fingerprint, keyString: keyString)
                    default:
                        deepLink.pendingConnectError = error.localizedDescription
                    }
                } catch {
                    deepLink.pendingConnectError = error.localizedDescription
                }
            }
        }
    }
}
