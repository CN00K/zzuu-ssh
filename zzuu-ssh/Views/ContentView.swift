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

    // v4 F13：小组件深链点进来时切回“服务器”Tab（详情页由列表页打开）。
    @State private var selectedTab = 0
    @State private var deepLink = DeepLinkStore.shared

    var body: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                ServerListView()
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
            .onChange(of: deepLink.pendingServerID) { _, id in
                if id != nil { selectedTab = 0 }
            }

            TerminalContainerView()
                .offset(y: sessionStore.isContainerPresented ? 0 : UIScreen.main.bounds.height)
                .opacity(sessionStore.isContainerPresented ? 1 : 0)
                .allowsHitTesting(sessionStore.isContainerPresented)
                .disabled(!sessionStore.isContainerPresented)
                .animation(.easeInOut(duration: 0.25), value: sessionStore.isContainerPresented)

            if lock.isEnabled && !lock.isUnlocked {
                LockView()
            }
        }
        .task(id: lock.isUnlocked) {
            // 锁没解开不恢复；解开后恢复一次（store 内 hasRestored 守着不重复跑）。
            // 注意：isUnlocked 启动时恒为 false，开关关闭时也没人调 unlock()，
            // 所以关掉锁时直接按“已解锁”算，否则恢复永远等不到解锁。
            guard lock.isUnlocked || !lock.isEnabled else { return }
            await sessionStore.restore(servers: serverStore.servers)
        }
    }
}
