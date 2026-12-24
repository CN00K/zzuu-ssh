//  zzuu-ssh — 终端容器：tab 条 + 多会话 TerminalPageView
//
//  关键约束：容器里的 TerminalPageView 全部常驻挂载（ZStack 里叠着，非活动页
//  只透明 + 禁点），切 tab 只换哪页可见，绝不卸载——TerminalPageView 的
//  onDisappear 会关数据源，卸载一页就等于断掉那个会话。
//  同理容器本身在 ContentView 里也是常驻挂载、滑出屏幕隐藏：回列表只是把
//  容器滑下去，会话继续跑；只有真正关 tab 才断连接。
//
//  全屏约定：终端功能工人在 AppSettings 里加 isTerminalFullscreen（Bool，
//  默认 false）；为 true 时藏 tab 条。容器本身是盖在 TabView 上的全屏覆盖层，
//  底栏本来就被盖住；下面那行 .toolbar(..., for: .tabBar) 是给以后万一容器
//  被嵌进某个 Tab 里准备的，现在是 no-op。
//  注意：isTerminalFullscreen 已由终端功能工人在 AppSettings 里加上（Bool，
//  默认 false），这里直接用。
import SwiftUI

struct TerminalContainerView: View {
    @Environment(TerminalSessionStore.self) private var sessionStore
    @Environment(AppSettings.self) private var settings
    @Environment(ServerStore.self) private var serverStore

    /// 正在重连的会话 id（占位页的按钮 + tab 条转圈共用）。
    @State private var connectingIDs: Set<UUID> = []
    @State private var reconnectError: String?

    // MARK: - v3 分屏状态（只加分屏模式，不动单会话的常驻挂载逻辑）
    //
    // 分屏不新建 TerminalPageView：两个窗格就是下面 ForEach 里常驻挂载的
    // 那两页，容器只改它们的布局（见 splitPaneWidth/Height/Offset）。
    // 进出分屏不卸载、不重建，会话不断开。

    /// 是否处于分屏模式。
    @State private var isSplitMode = false
    /// 分屏的两格会话 id（顺序 = 左右/上下顺序，正好两个）。
    @State private var splitSessionIDs: [UUID] = []
    /// 分屏比例：第一格占的宽（左右分）或高（上下分），0.25...0.75。
    @State private var splitRatio: CGFloat = 0.5
    /// 分屏方向：左右（默认）/ 上下。
    @State private var splitOrientation: SplitOrientation = .horizontal
    /// 窗格地图里聚焦的会话 id（放大时只放大它）。
    @State private var splitFocusedID: UUID?
    /// 聚焦格是否放大占满（另一格仍挂载，只是透明 + 禁点，不断开）。
    @State private var splitZoomed = false
    /// U6：第二格换成文件面板（SFTPMiniPanelView）而不是第二个终端。
    @State private var splitShowFilePanel = false
    /// 换一对分屏会话的表。
    @State private var showSplitPicker = false
    /// 会话不足两个时点的提示。
    @State private var showSplitNeedsTwoAlert = false

    // MARK: - v4 镜像输入状态（只加开关入口，不动分屏逻辑和常驻挂载）

    /// 镜像输入设置表是否打开。
    @State private var showMirrorSheet = false

    var body: some View {
        VStack(spacing: 0) {
            if isSplitMode {
                // 分屏时 tab 条换成分屏顶栏（窗格地图/交换/方向/文件面板/缩放/退出）。
                SplitTopBar(
                    titles: splitPair.map(\.title),
                    focusedIndex: splitFocusedIndex,
                    isZoomed: splitZoomed,
                    orientation: splitOrientation,
                    filePanelOn: splitShowFilePanel,
                    onSelectPane: { index in
                        splitFocusedID = splitPair[index].id
                        splitZoomed = false
                    },
                    onSwap: swapSplitPanes,
                    onToggleOrientation: {
                        splitOrientation = splitOrientation == .horizontal ? .vertical : .horizontal
                    },
                    onToggleFilePanel: { splitShowFilePanel.toggle() },
                    onToggleZoom: { splitZoomed.toggle() },
                    onChangeSessions: { showSplitPicker = true },
                    onExit: exitSplitMode
                )
            } else if !settings.isTerminalFullscreen {
                // 单会话：tab 条原样，只在旁边加一个“分屏”入口（不改 SessionTabBar）。
                HStack(spacing: 0) {
                    SessionTabBar(connectingIDs: connectingIDs) {
                        sessionStore.isContainerPresented = false
                    }
                    Button {
                        enterSplitMode()
                    } label: {
                        Label("分屏", systemImage: "rectangle.split.2x1")
                            .font(.subheadline)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.mistAccentOnDark)
                    .padding(.horizontal, 10)
                    .accessibilityLabel("分屏显示两个会话")
                    // v4 镜像输入入口（分屏顶栏不动，入口只放单会话顶栏；
                    // 镜像本身在 coordinator 层，分屏里打字同样会镜像）。
                    // 开着时标题带目标数（如“镜像(2)”），颜色变 amber，一眼看得出。
                    Button {
                        showMirrorSheet = true
                    } label: {
                        Label(mirrorButtonTitle, systemImage: "rectangle.on.rectangle")
                            .font(.subheadline)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(sessionStore.mirrorEnabled ? Color.mistWarningOnDark : Color.mistAccentOnDark)
                    .padding(.horizontal, 10)
                    .accessibilityLabel("镜像输入设置")
                }
                .background(Color.terminalBackground)
            }
            GeometryReader { geometry in
                ZStack {
                    if sessionStore.sessions.isEmpty {
                        emptyState
                    } else {
                        ForEach(sessionStore.sessions) { session in
                            Group {
                                if let dataSource = session.dataSource {
                                    TerminalPageView(
                                        dataSource: dataSource,
                                        title: session.title,
                                        isLocal: session.isLocal,
                                        server: session.server,
                                        onClose: { sessionStore.close(id: session.id) },
                                        onRestart: session.isLocal
                                            ? { Task { try? await sessionStore.reconnect(id: session.id) } }
                                            : nil,
                                        // v4 镜像输入：把 tab id 传进去，转发时排除自己。
                                        ownSessionID: session.id
                                    )
                                    // 集成修正：TerminalPageView 用自定义 EnvironmentKey
                                    // \.terminalSessionStore 读会话 store（类型注入读不到它），
                                    // 这里显式注入，U18/U19/U20 才能拿到 store；不注就是 nil，
                                    // 页内会降级成“尚未接入”提示。
                                    .environment(\.terminalSessionStore, sessionStore)
                                } else {
                                    disconnectedPlaceholder(session: session)
                                }
                            }
                            // 数据源换了就重建这一页（TerminalPageView 的 @State 只认
                            // init 时传进去的数据源，store 里换了数据源必须换 .id 才生效；
                            // 旧页卸载时 onDisappear 会关旧数据源，reconnect 里已关过，
                            // close 是幂等的）。
                            .id(pageID(for: session))
                            // 分屏时两格都可见（其余仍透明）；单会话时只活动页可见。
                            // 注意：这里只改透明/可点/尺寸/偏移，绝不卸载任何一页。
                            .opacity(splitOpacity(for: session))
                            .allowsHitTesting(splitHitTesting(for: session))
                            .disabled(!splitHitTesting(for: session))
                            .frame(
                                width: splitPaneWidth(for: session, containerSize: geometry.size),
                                height: splitPaneHeight(for: session, containerSize: geometry.size)
                            )
                            .offset(
                                x: splitOffsetX(for: session, containerSize: geometry.size),
                                y: splitOffsetY(for: session, containerSize: geometry.size)
                            )
                        }
                        // U6：文件面板模式下，第二格放轻量 SFTP 面板（不是第二个终端）。
                        // 放大时不显示面板（聚焦格已占满，没地方放第二格）。
                        if isSplitMode && splitShowFilePanel && !splitZoomed {
                            splitFilePanel(geometry: geometry)
                        }
                    }
                }
                .overlay(alignment: .center) {
                    // U21 可拖分隔条：放大时不显示（只有一格可见，没东西可分）。
                    if isSplitMode && !splitZoomed {
                        SplitDividerHandle(
                            orientation: splitOrientation,
                            ratio: $splitRatio,
                            containerSize: geometry.size
                        )
                    }
                }
            }
        }
        .background(Color.terminalBackground)
        .toolbar(settings.isTerminalFullscreen ? .hidden : .visible, for: .tabBar)
        .alert("重新连接失败", isPresented: Binding(
            get: { reconnectError != nil },
            set: { if !$0 { reconnectError = nil } }
        )) {
            Button("好", role: .cancel) { reconnectError = nil }
        } message: {
            Text(reconnectError ?? "")
        }
        .alert("会话不够", isPresented: $showSplitNeedsTwoAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text("分屏至少需要打开两个会话。")
        }
        .sheet(isPresented: $showSplitPicker) {
            SplitSessionPickerSheet(selectedIDs: $splitSessionIDs) {
                showSplitPicker = false
            }
        }
        // v4 镜像输入设置表。
        .sheet(isPresented: $showMirrorSheet) {
            MirrorInputSheet()
        }
        // 分屏中关掉一格会话（断开按钮/顶栏 ×），剩不到两格就自动回单会话。
        .onChange(of: sessionStore.sessions.count) { _, _ in
            if isSplitMode && splitPair.count < 2 {
                exitSplitMode()
            }
        }
    }

    // MARK: - v3 分屏：进入 / 退出 / 换格

    /// v4：镜像按钮标题：开着时带目标数（如“镜像(2)”）。
    private var mirrorButtonTitle: String {
        sessionStore.mirrorEnabled
            ? "镜像(\(sessionStore.mirrorTargets.count))"
            : "镜像"
    }

    /// 分屏的两格会话（按 splitSessionIDs 的顺序；已关的会话自动掉出）。
    private var splitPair: [TerminalSessionStore.TerminalSession] {
        splitSessionIDs.compactMap { id in
            sessionStore.sessions.first(where: { $0.id == id })
        }
    }

    /// 窗格地图里聚焦的格子序号（没聚焦过默认第一格）。
    private var splitFocusedIndex: Int {
        splitPair.firstIndex(where: { $0.id == splitFocusedID }) ?? 0
    }

    /// 进分屏：默认当前活动会话 + 第一个其他会话；会话不足两个先提示。
    private func enterSplitMode() {
        let candidates = sessionStore.sessions
        guard candidates.count >= 2 else {
            showSplitNeedsTwoAlert = true
            return
        }
        let first = candidates.first(where: { $0.id == sessionStore.activeSessionID })
            ?? candidates[0]
        let second = candidates.first(where: { $0.id != first.id }) ?? candidates[1]
        splitSessionIDs = [first.id, second.id]
        splitFocusedID = first.id
        splitRatio = 0.5
        splitZoomed = false
        splitShowFilePanel = false
        isSplitMode = true
    }

    /// 退出分屏回单会话：只改布局状态，不关任何会话（会话不断开）。
    private func exitSplitMode() {
        isSplitMode = false
        splitShowFilePanel = false
        splitZoomed = false
    }

    /// U21：互换两个窗格（聚焦跟着会话走，不变）。
    private func swapSplitPanes() {
        splitSessionIDs.reverse()
    }

    // MARK: - v3 分屏：布局（只改尺寸/偏移/透明，绝不卸载）

    private func isSplitPane(_ session: TerminalSessionStore.TerminalSession) -> Bool {
        isSplitMode && splitSessionIDs.contains(session.id)
    }

    private func splitOpacity(for session: TerminalSessionStore.TerminalSession) -> Double {
        if !isSplitMode {
            return session.id == sessionStore.activeSessionID ? 1 : 0
        }
        if splitZoomed {
            // 放大：只留聚焦格可见，另一格仍挂载（透明，不断开）。
            return session.id == splitFocusedID ? 1 : 0
        }
        if splitShowFilePanel {
            // 文件面板模式：第一格是终端，第二格是文件面板，第二个会话不可见。
            return session.id == splitPair.first?.id ? 1 : 0
        }
        return isSplitPane(session) ? 1 : 0
    }

    private func splitHitTesting(for session: TerminalSessionStore.TerminalSession) -> Bool {
        if !isSplitMode {
            return session.id == sessionStore.activeSessionID
        }
        if splitZoomed {
            return session.id == splitFocusedID
        }
        if splitShowFilePanel {
            return session.id == splitPair.first?.id
        }
        return isSplitPane(session)
    }

    /// 分屏时第一格占 splitRatio，第二格占剩下的；单会话时不约束（nil）。
    private func splitPaneWidth(
        for session: TerminalSessionStore.TerminalSession,
        containerSize: CGSize
    ) -> CGFloat? {
        guard isSplitMode, isSplitPane(session) else { return nil }
        if splitZoomed {
            return session.id == splitFocusedID ? containerSize.width : nil
        }
        if splitOrientation == .vertical {
            return containerSize.width
        }
        if splitShowFilePanel {
            return session.id == splitPair.first?.id
                ? containerSize.width * splitRatio : nil
        }
        let index = splitPair.firstIndex(where: { $0.id == session.id }) ?? 0
        return containerSize.width * (index == 0 ? splitRatio : 1 - splitRatio)
    }

    private func splitPaneHeight(
        for session: TerminalSessionStore.TerminalSession,
        containerSize: CGSize
    ) -> CGFloat? {
        guard isSplitMode, isSplitPane(session) else { return nil }
        if splitZoomed {
            return session.id == splitFocusedID ? containerSize.height : nil
        }
        if splitOrientation == .horizontal {
            return containerSize.height
        }
        if splitShowFilePanel {
            return session.id == splitPair.first?.id
                ? containerSize.height * splitRatio : nil
        }
        let index = splitPair.firstIndex(where: { $0.id == session.id }) ?? 0
        return containerSize.height * (index == 0 ? splitRatio : 1 - splitRatio)
    }

    /// ZStack 默认把子视图居中叠放：左右分时第一格中心在宽 * ratio / 2 处，
    /// 偏移 = 该中心 - 容器中心（宽 / 2），即 -宽 * (1 - ratio) / 2；
    /// 第二格反之 +宽 * ratio / 2。上下分同理用高算。
    private func splitOffsetX(
        for session: TerminalSessionStore.TerminalSession,
        containerSize: CGSize
    ) -> CGFloat {
        guard isSplitMode, isSplitPane(session), !splitZoomed,
              splitOrientation == .horizontal
        else { return 0 }
        if splitShowFilePanel {
            return session.id == splitPair.first?.id
                ? -containerSize.width * (1 - splitRatio) / 2 : 0
        }
        let index = splitPair.firstIndex(where: { $0.id == session.id }) ?? 0
        return index == 0
            ? -containerSize.width * (1 - splitRatio) / 2
            : containerSize.width * splitRatio / 2
    }

    private func splitOffsetY(
        for session: TerminalSessionStore.TerminalSession,
        containerSize: CGSize
    ) -> CGFloat {
        guard isSplitMode, isSplitPane(session), !splitZoomed,
              splitOrientation == .vertical
        else { return 0 }
        if splitShowFilePanel {
            return session.id == splitPair.first?.id
                ? -containerSize.height * (1 - splitRatio) / 2 : 0
        }
        let index = splitPair.firstIndex(where: { $0.id == session.id }) ?? 0
        return index == 0
            ? -containerSize.height * (1 - splitRatio) / 2
            : containerSize.height * splitRatio / 2
    }

    // MARK: - v3 分屏：U6 文件面板（第二格）

    /// 文件面板挂哪台服务器：优先当前活动会话（在分屏两格里时），否则第一格。
    /// 本地会话没有 server，返回 nil，面板区显示“没有 SFTP 面板”。
    private var splitFilePanelServer: Server? {
        let target = splitPair.first(where: { $0.id == sessionStore.activeSessionID })
            ?? splitPair.first
        return target?.server
    }

    /// 文件面板占第二格（左右分：右格；上下分：下格），与终端格共用 splitRatio。
    @ViewBuilder
    private func splitFilePanel(geometry: GeometryProxy) -> some View {
        let size = geometry.size
        let width: CGFloat = splitOrientation == .horizontal
            ? size.width * (1 - splitRatio) : size.width
        let height: CGFloat = splitOrientation == .horizontal
            ? size.height : size.height * (1 - splitRatio)
        let offsetX: CGFloat = splitOrientation == .horizontal
            ? size.width * splitRatio / 2 : 0
        let offsetY: CGFloat = splitOrientation == .horizontal
            ? 0 : size.height * splitRatio / 2
        Group {
            if let server = splitFilePanelServer {
                SFTPMiniPanelView(server: server)
                    // 服务器换了就重建面板（新开 SFTP 连接；旧连接在 onDisappear 里关）。
                    .id("split-file-panel-\(server.id.uuidString)")
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "folder")
                        .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.6))
                    Text("本地终端没有 SFTP 面板")
                        .font(.subheadline)
                        .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: width, height: height)
        .offset(x: offsetX, y: offsetY)
        .background(Color.terminalBackground)
    }

    // MARK: - 已断开占位页（恢复出来的 tab、重连失败的 tab）

    private func disconnectedPlaceholder(session: TerminalSessionStore.TerminalSession) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 36))
                .foregroundStyle(Color.mistWarningOnDark)
            Text(session.title)
                .font(.headline)
                .foregroundColor(Color.mistPaperWhiteOnDark)
            Text(session.isLocal ? "本地终端未启动" : "已断开")
                .font(.subheadline)
                .foregroundColor(Color.mistPaperWhiteOnDark.opacity(0.6))
            if connectingIDs.contains(session.id) {
                ProgressView()
                    .tint(Color.mistPaperWhiteOnDark)
                    // 第 5 轮 U-26：占位页转圈补 label。
                    .accessibilityLabel("正在重连")
            } else {
                Button(session.isLocal ? "启动本地终端" : "重新连接") {
                    reconnect(session: session)
                }
                .buttonStyle(.borderedProminent)
                .tint(.mistAccentOnDark)
                .foregroundStyle(Color(hex: 0x101613))  // 固定浅鼠尾草底配深墨字：深底上浅色模式也不能用深鼠尾草底+纸白字
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.terminalBackground)
    }

    private func reconnect(session: TerminalSessionStore.TerminalSession) {
        // 第 4 轮审计 C-17：守卫按 tab id（集合），不是全局单值。
        // 以前重连一个 tab 时另一个 tab 的重连按钮点了没反应。
        guard !connectingIDs.contains(session.id) else { return }
        connectingIDs.insert(session.id)
        Task {
            defer { connectingIDs.remove(session.id) }
            do {
                try await sessionStore.reconnect(id: session.id)
                if let server = session.server {
                    serverStore.touchConnected(server: server)
                }
            } catch {
                if let server = session.server {
                    serverStore.markUnreachable(server: server)
                }
                reconnectError = error.localizedDescription
            }
        }
    }

    // MARK: - 空状态（正常情况下到不了：关完最后一个 tab 时容器就滑下去了）

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "terminal")
                .font(.system(size: 36))
                .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.6))
            Text("没有打开的会话")
                .font(.headline)
                .foregroundColor(Color.mistPaperWhiteOnDark)
            Button("返回服务器列表") {
                sessionStore.isContainerPresented = false
            }
            .buttonStyle(.borderedProminent)
            .tint(.mistAccentOnDark)
            .foregroundStyle(Color(hex: 0x101613))  // 固定浅鼠尾草底配深墨字：深底上浅色模式也不能用深鼠尾草底+纸白字
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.terminalBackground)
    }

    // MARK: - 页 id：tab id + 数据源身份；数据源换了页才重建

    private func pageID(for session: TerminalSessionStore.TerminalSession) -> String {
        if let dataSource = session.dataSource {
            return "\(session.id.uuidString)-\(ObjectIdentifier(dataSource as AnyObject).hashValue)"
        }
        return "\(session.id.uuidString)-none"
    }
}

// MARK: - v4 镜像输入：开关 + 选哪些会话参与
//
// 镜像输入设置表：总开关 + 目标会话多选 + 说明。
// 目标默认全选除当前活动外的全部已开会话；关掉即停，不留残留
//（状态只放内存，不持久化，下次启动默认关闭）。
// 注意：这是实时镜像（打字/粘贴同步发给多个会话），不是“批量命令”
//（同一条命令发到多台服务器）——批量命令是候选功能，待老大确认，
// 这里不实现、不混在一起。

private struct MirrorInputSheet: View {
    @Environment(TerminalSessionStore.self) private var sessionStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("镜像输入", isOn: Binding(
                        get: { sessionStore.mirrorEnabled },
                        set: { sessionStore.setMirrorEnabled($0) }
                    ))
                    Text("镜像开着时输入会发到所有选中的会话。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } footer: {
                    Text("实时同步打字与粘贴：当前会话收到的每个字节都会同时发给选中的会话。目标会话已断开时自动跳过，不报错。")
                }
                if sessionStore.mirrorEnabled {
                    Section("发给哪些会话") {
                        if sessionStore.mirrorCandidates.isEmpty {
                            Text("没有其他已开的会话：再开一个会话才能镜像。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(sessionStore.mirrorCandidates, id: \.id) { session in
                                Button {
                                    sessionStore.toggleMirrorTarget(id: session.id)
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(session.title)
                                                .foregroundStyle(Color.mistPrimaryText)
                                            Text(session.isLocal ? "本地 · iSH" : (session.server?.displayAddress ?? ""))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if sessionStore.mirrorTargetIDs.contains(session.id) {
                                            Image(systemName: "checkmark")
                                                .foregroundStyle(Color.mistAccent)
                                        }
                                    }
                                }
                            }
                            Button("全选") { sessionStore.selectAllMirrorTargets() }
                        }
                    }
                }
            }
            .navigationTitle("镜像输入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成", action: { dismiss() })
                }
            }
        }
    }
}
