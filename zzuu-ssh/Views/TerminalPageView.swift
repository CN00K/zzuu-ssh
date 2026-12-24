//  zzuu-ssh — 终端页（远程 SSH 与本地 iSH 共用）

import QuickLook
import SafariServices
import SwiftUI
import SwiftTerm
import UIKit

// MARK: - 会话仓库的环境 key（U18/U19/U20）
//
// TerminalSessionStore 由会话工人提供（@Observable，@MainActor，环境注入，
// 见任务契约：sessions / activeSessionID / open(server:) / openLocal() /
// close(id:) / activate(id:)）。这里用自定义 key 读，缺省 nil：
// 旧入口直接 present 本页时还没有容器注入，读不到就把会话相关按钮收起来、
// 下滑退回 onClose，不 crash。容器注入时请用
// `.environment(\.terminalSessionStore, store)`。
// 注意：本文件引用了 TerminalSessionStore / TerminalSession 两个类型，
// 它们在会话工人的 Services/TerminalSessionStore.swift 里，v3 CI 须等那个
// 文件落地后再一起编译。
private struct TerminalSessionStoreKey: EnvironmentKey {
    static var defaultValue: TerminalSessionStore? = nil
}

extension EnvironmentValues {
    var terminalSessionStore: TerminalSessionStore? {
        get { self[TerminalSessionStoreKey.self] }
        set { self[TerminalSessionStoreKey.self] = newValue }
    }
}

/// 终端页与 UIKit 协调器之间的桥：选区、弹窗请求、搜索。
/// @MainActor：TerminalView 的方法只能在主线程调。
@MainActor
@Observable
final class TerminalBridge {
    weak var terminalView: TerminalView?

    /// 选区文字（U3）：非空时终端页显示“复制 / 搜索”小条
    var selectionText: String?
    var showSnippetPicker = false
    var showAccessoryCustomizer = false
    var showServerPicker = false
    var showSessionSwitcher = false
    /// 下滑手势计数：终端页 onChange 后处理关闭
    var swipeDownCount = 0

    // MARK: - v3：录制 / 健康 / 无障碍（U29）

    /// VoiceOver 可读的终端近况：最近输出的末尾几行（截断，见 noteOutputChunk）。
    /// SwiftTerm 自带的无障碍有多少用多少，缺的由这里补：手指划过终端时
    /// 读这份文本；正在输入的命令在回车时播报（见 announceCommand(_:)）。
    var accessibleTerminalText = ""
    /// 输出播报节流：上次播报时间，2 秒内不重复播报。
    private var lastAnnouncement = Date.distantPast
    /// 正在输入的命令字节（send 里攒，回车时解码播报后清空；
    /// 用 Data 攒而不是 String，避免中文等多字节字符被逐字节拆坏）。
    private var currentInputBytes = Data()

    /// pump 里每批输出都调：更新无障碍文本；VoiceOver 开着且有换行时
    /// 节流播报最后一行（2 秒最多一次，不刷屏）。
    /// 第 5 轮审计 U-03：VoiceOver 没开时整条支路直接跳过——这份文本只在
    /// 读屏时有人读，输出洪峰时别让每批解码 + 拼串都上主线程挤 120Hz。
    func noteOutputChunk(_ data: Data) {
        guard UIAccessibility.isVoiceOverRunning else { return }
        guard !data.isEmpty else { return }
        let text = String(decoding: data, as: UTF8.self)
        guard !text.isEmpty else { return }
        // 只留末尾约 500 字：无障碍值太长读屏划起来很沉（第 5 轮 U-25，
        // 原 2000 字），播报只用当前行的文本，不受这里影响。
        accessibleTerminalText = String((accessibleTerminalText + text).suffix(500))
        guard UIAccessibility.isVoiceOverRunning,
              text.contains("\n"),
              Date().timeIntervalSince(lastAnnouncement) >= 2 else { return }
        let lastLine = text.split(separator: "\n", omittingEmptySubsequences: true)
            .last.map(String.init) ?? ""
        let trimmed = lastLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastAnnouncement = Date()
        UIAccessibility.post(
            notification: .announcement,
            argument: String(trimmed.prefix(200))
        )
    }

    /// 用户按键字节：攒当前行，回车时播报正在执行的命令。
    /// 密码等输入也会进这里——播报只在回车那一下把整行读出来，
    /// 终端本身回显星号/不回显时播报仍会读出原文：VoiceOver 用户
    /// 自己能听到自己刚输的内容，这是无障碍的本意；录制不走这里，
    /// 密码不会进录制文件（见 TerminalRecorder）。
    func noteInputBytes(_ data: ArraySlice<UInt8>) {
        guard UIAccessibility.isVoiceOverRunning else { return }
        for byte in data {
            if byte == 0x0D || byte == 0x0A {
                let command = String(decoding: currentInputBytes, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                currentInputBytes = Data()
                guard !command.isEmpty else { continue }
                UIAccessibility.post(
                    notification: .announcement,
                    argument: "正在执行：\(String(command.prefix(200)))"
                )
            } else if byte == 0x7F || byte == 0x08 {
                if !currentInputBytes.isEmpty { currentInputBytes.removeLast() }
            } else {
                currentInputBytes.append(byte)
            }
        }
    }

    struct SearchOutcome {
        var found: Bool
        /// 当前匹配序号（1-based，0 = 无当前匹配）
        var index: Int
        /// 匹配总数（上限 1000）
        var total: Int
        var capped: Bool
    }

    /// 搜索：原生 findNext，匹配行自动选区 + 滚动到可见。
    func searchNext(term: String, caseSensitive: Bool) -> SearchOutcome {
        search(term: term, caseSensitive: caseSensitive, forward: true)
    }

    func searchPrevious(term: String, caseSensitive: Bool) -> SearchOutcome {
        search(term: term, caseSensitive: caseSensitive, forward: false)
    }

    func clearSearch() {
        terminalView?.clearSearch()
    }

    private func search(term: String, caseSensitive: Bool, forward: Bool) -> SearchOutcome {
        guard let view = terminalView, !term.isEmpty else {
            return SearchOutcome(found: false, index: 0, total: 0, capped: false)
        }
        let options = SearchOptions(caseSensitive: caseSensitive)
        let found = forward
            ? view.findNext(term, options: options, scrollToResult: true)
            : view.findPrevious(term, options: options, scrollToResult: true)
        let summary = view.searchMatchSummary(term, options: options, limit: 1000)
        return SearchOutcome(
            found: found,
            index: summary.index,
            total: summary.total,
            capped: summary.total >= 1000
        )
    }
}

/// 远程与本地共用的终端页。
/// 远程：server 用于断线重连；本地：server 传 nil，用 onRestart 重启。
/// 输入立即发送（send 回调里直接调 dataSource.send，不做任何缓冲/合并/延迟，
/// 回显靠服务端 echo）；输出按帧合并（见 OutputCoalescer）。
struct TerminalPageView: View {
    private let isLocal: Bool
    private let server: Server?
    private let onClose: () -> Void
    private let onRestart: (() -> Void)?
    /// v4 镜像输入：本页对应的会话 tab id（容器传进来；独立打开的旧入口
    /// 不传，为 nil）。镜像转发用它排除自己，避免分屏时自己给自己再发一份。
    private let ownSessionID: UUID?

    /// (第 17 轮 M01) 页面离开时是否关数据源：默认 true（页面离开 = 会话结束，
    /// 容器里页重建时旧页 onDisappear 关旧数据源也靠它，R13-M02）。Tab 里的
    /// 本地终端页传 false——Tab 切走时视图消失、onDisappear 会跑，但会话没
    /// 结束（manager 由 LocalTerminalView 自己的生命周期管：停止走
    /// doStopSession、重启走 restartSession），切走就杀 bash 是错的。
    private let closeOnDisappear: Bool

    @Environment(AppSettings.self) private var settings
    @Environment(\.terminalSessionStore) private var sessionStore

    @State private var currentDataSource: any TerminalDataSource
    @State private var sessionID = UUID()
    @State private var liveTitle: String
    @State private var disconnected = false
    /// 断开原因（中文小字显示在横幅第二行）：认证失败 / shell 秒退 /
    /// 通道被关 / 网络中断等。以前横幅只有「已断开」三字，原因在
    /// SSHShellSession 的 pump 里被吞、onExit 只传退出码。
    @State private var disconnectReason: String?

    @State private var pendingHostKey: (fingerprint: String, keyString: String)?
    @State private var pendingMismatch: (oldFingerprint: String, newFingerprint: String, newKeyString: String)?
    @State private var reconnectError: String?
    /// 第 4 轮审计 C-17：旧入口重连的进行中标志。连点两次会建两条连接，
    /// 后一条覆盖前一条（前一条靠 deinit 关）。
    @State private var isReconnecting = false

    /// 与协调器共享的桥（选区、弹窗、搜索）
    @State private var bridge = TerminalBridge()
    @State private var snippetStore = SnippetStore()

    // MARK: - v3 终端状态（只加新状态，不动 v2 状态）

    /// F8 录制器（一个会话一份；UI 开关状态用 isRecording 镜像，见下）。
    @State private var recorder = TerminalRecorder()
    /// 录制开关的 UI 状态（recorder 本身不用 @Observable，后台线程调 record，
    /// 开关只由主线程的开始/停止翻）。
    @State private var isRecording = false
    /// 录制停止后刚写好的文件：提示一次去回放（不自动跳页）。
    @State private var justSavedRecording: URL?
    /// 主题选择器（U23/U24/U25）/ tmux（F20）/ 录制列表（F8）三个 sheet。
    @State private var showThemePicker = false
    @State private var showTmux = false
    @State private var showRecordings = false
    /// O7 连接健康监测（远程会话用，本地不用）。
    @State private var healthMonitor = ConnectionHealthMonitor()
    /// 前台/后台感知（第 9 轮 H-02）：切后台即停探测，回前台即启，
    /// 与轮询共用同一个 scenePhase 信号。
    @Environment(\.scenePhase) private var scenePhase
    /// U5 长按路径预览：选区里识别出的路径（sheet 用）。
    @State private var previewPath: String?
    @State private var previewURL: String?

    /// F6 搜索条状态
    @State private var showSearchBar = false
    @State private var searchQuery = ""
    @State private var searchCaseSensitive = false
    @State private var searchIndex = 0
    @State private var searchTotal = 0
    @State private var searchCapped = false
    /// 第 5 轮审计 U-09：搜索输入防抖任务（0.25 秒），每敲一字不同步搜。
    @State private var searchDebounceTask: Task<Void, Never>?

    /// U3 选区小条的“已复制”反馈
    @State private var selectionCopied = false

    init(
        dataSource: any TerminalDataSource,
        title: String,
        isLocal: Bool,
        server: Server?,
        onClose: @escaping () -> Void,
        onRestart: (() -> Void)? = nil,
        ownSessionID: UUID? = nil,
        closeOnDisappear: Bool = true
    ) {
        self.isLocal = isLocal
        self.server = server
        self.onClose = onClose
        self.onRestart = onRestart
        self.ownSessionID = ownSessionID
        self.closeOnDisappear = closeOnDisappear
        _currentDataSource = State(initialValue: dataSource)
        _liveTitle = State(initialValue: title)
    }

    var body: some View {
        @Bindable var settings = settings
        @Bindable var bridge = bridge
        ZStack(alignment: .bottomTrailing) {
            VStack(spacing: 0) {
                // U1 全屏：藏自己的顶栏（Tab 栏隐藏由会话容器读
                // settings.isTerminalFullscreen 做）。
                if !settings.isTerminalFullscreen {
                    topBar
                }
                // U10 按服务器配样式：生产环境顶栏挂红色警示条，
                // 测试环境顶栏用蓝色点标识（在 topBar 的标题旁）。
                // Server.styleName 字段由服务器状态工人加（已落地，
                // ""=默认、"production"=生产、"testing"=测试），本文件只做呈现。
                if server?.styleName == "production" {
                    productionBanner
                }
                // O7 连接健康提示：安静横条，不弹 alert、不刷屏，恢复后消失。
                if let healthText = healthBannerText {
                    healthBanner(text: healthText)
                }
                // v4 镜像输入提示：开着时输入会同时发到选中的会话，写明不藏着。
                if let store = sessionStore, store.mirrorEnabled {
                    mirrorBanner(targetCount: store.mirrorTargets.count)
                }
                if showSearchBar {
                    TerminalSearchBar(
                        query: $searchQuery,
                        caseSensitive: $searchCaseSensitive,
                        matchIndex: searchIndex,
                        matchTotal: searchTotal,
                        totalCapped: searchCapped,
                        onNext: { runSearch(forward: true) },
                        onPrevious: { runSearch(forward: false) },
                        onQueryChanged: { scheduleSearch() },
                        onClose: closeSearch
                    )
                }
                if let selected = bridge.selectionText {
                    selectionPill(text: selected)
                }
                if disconnected {
                    disconnectedBanner
                }
                SwiftTermView(
                    dataSource: currentDataSource,
                    fontSize: settings.fontSize,
                    settings: settings,
                    bridge: bridge,
                    disconnected: $disconnected,
                    disconnectReason: $disconnectReason,
                    liveTitle: $liveTitle,
                    recorder: recorder,
                    healthMonitor: healthMonitor,
                    sessionStore: sessionStore,
                    ownSessionID: ownSessionID
                )
                .id(sessionID)
                // v3：主题背景 + U24 内边距（0 时与 v2 布局一致）。
                .padding(settings.terminalPadding)
                .background(TerminalThemeService.theme(id: settings.terminalThemeID).backgroundColor)
                // U29：手指划过终端能读内容（SwiftTerm 自带的无障碍有多少用多少，
                // 这里补一份最近输出的文本当无障碍值）。
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("终端")
                .accessibilityValue(bridge.accessibleTerminalText.isEmpty ? liveTitle : bridge.accessibleTerminalText)
                .accessibilityHint("手指划过可读终端内容；正在输入的命令在回车时播报")
            }
            .background(TerminalThemeService.theme(id: settings.terminalThemeID).backgroundColor)

            // U22 悬浮操作按钮：粘贴 / 片段 / 新建会话 / 搜索 / 自定义扩展栏 / 全屏
            Menu {
                Button {
                    pasteFromClipboard()
                } label: {
                    Label("粘贴", systemImage: "doc.on.clipboard")
                }
                Button {
                    bridge.showSnippetPicker = true
                } label: {
                    Label("代码片段", systemImage: "text.quote")
                }
                Button {
                    bridge.showServerPicker = true
                } label: {
                    Label("新建会话", systemImage: "plus.square")
                }
                Button {
                    showSearchBar = true
                } label: {
                    Label("终端内搜索", systemImage: "magnifyingglass")
                }
                Button {
                    bridge.showAccessoryCustomizer = true
                } label: {
                    Label("自定义扩展栏", systemImage: "keyboard")
                }
                Button {
                    settings.isTerminalFullscreen.toggle()
                } label: {
                    Label(
                        settings.isTerminalFullscreen ? "退出全屏" : "全屏",
                        systemImage: "arrow.up.left.and.arrow.down.right"
                    )
                }
            } label: {
                Image(systemName: "plus")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color.mistOnAccent)
                    // 第 5 轮 U-24：固定 48 圆在大字号下图标会溢出，改最小尺寸，
                    // 圆跟着图标长大。
                    .frame(minWidth: 48, minHeight: 48)
                    .background(Color.mistAccent, in: Circle())
                    .overlay(Circle().strokeBorder(Color.mistHairline, lineWidth: 0.5))
            }
            // 第 5 轮 U-06：悬浮菜单补 label。
            .accessibilityLabel("更多操作")
            .padding(.trailing, 16)
            .padding(.bottom, 16)
        }
        // U1 全屏恢复：右上角悬浮按钮（下滑手势同样恢复，见协调器）。
        // 用 overlay 而不用 ZStack 里的大 frame，避免整屏点击区域盖住终端。
        .overlay(alignment: .topTrailing) {
            if settings.isTerminalFullscreen {
                Button {
                    settings.isTerminalFullscreen = false
                } label: {
                    Label("退出全屏", systemImage: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color.terminalBackground, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.mistPaperWhiteOnDark.opacity(0.25), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.mistPaperWhiteOnDark)
                // 第 5 轮 U-20：填满模式下整页忽略安全区，胶囊离顶 10pt 会被
                // 灵动岛盖住；填满时至少留 50pt（岛底边约 48pt），安全适配
                // 模式下安全区本身已留空，保持 10pt。
                .padding(.top, settings.safeAreaMode == .fill ? 50 : 10)
                .padding(.trailing, 12)
            }
        }
        // U32 安全区布局模式：填满 = 铺到屏幕边缘；安全适配 = 默认留安全区。
        .ignoresSafeArea(edges: settings.safeAreaMode == .fill ? .all : [])
        .navigationBarHidden(true)
        // 页面离开 = 会话结束，关掉当前数据源（断开按钮也会先关再调 onClose）。
        // (第 17 轮 M01) closeOnDisappear == false 时三件事一起跳过，不要只跳过
        // close() 一行：healthMonitor.stop() 对本地本来就是 no-op（本地不启动
        // 探测），录制中 stopAndSave() 若留下、会在切走 tab 时把录制存盘——与
        // “页面没真的走”的语义冲突；会话没结束，录制应继续。
        .onDisappear {
            guard closeOnDisappear else { return }
            healthMonitor.stop()
            if isRecording {
                // 页面走了录制不停：后台把已录的存下来，不丢。
                let recorder = recorder
                Task { _ = await recorder.stopAndSave() }
                isRecording = false
            }
            currentDataSource.close()
        }
        // O7：远程会话进页就开始健康探测；本地 iSH 不走 SSH，不启动。
        .task {
            // (第 9 轮 H-02) 只在前台启动探测：后台启动挂载终端页时不跑。
            if scenePhase == .active, !isLocal, let server {
                healthMonitor.start(server: server)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // (第 9 轮 H-02) 切后台即停探测，回前台即启；本地 iSH 不启动。
            // start() 内部先调 stop()，重复触发不重复起任务（C-18 代次守卫）。
            if phase == .background {
                healthMonitor.stop()
            } else if phase == .active, !isLocal, let server {
                healthMonitor.start(server: server)
            }
        }
        // 系统动画：断线横条的出现/消失。
        .animation(.default, value: disconnected)
        .onChange(of: bridge.swipeDownCount) { handleSwipeDown() }
        .onChange(of: bridge.selectionText) { selectionCopied = false }
        .sheet(isPresented: $bridge.showSnippetPicker) {
            SnippetPickerView(
                store: snippetStore,
                onSelect: { snippet in
                    // 片段：直接发进终端，不自动加回车（除非片段本身以换行结尾）。
                    // v4：走 sendInput，镜像开着时片段也同步发给选中的会话。
                    sendInput(Data(snippet.command.utf8))
                    bridge.showSnippetPicker = false
                },
                onClose: { bridge.showSnippetPicker = false }
            )
        }
        .sheet(isPresented: $bridge.showAccessoryCustomizer) {
            AccessoryBarCustomizer(onClose: { bridge.showAccessoryCustomizer = false })
        }
        .sheet(isPresented: $bridge.showServerPicker) {
            ServerPickerSheet(
                onPickServer: { picked in
                    Task { try? await sessionStore?.open(server: picked) }
                    bridge.showServerPicker = false
                },
                onPickLocal: {
                    Task { try? await sessionStore?.openLocal() }
                    bridge.showServerPicker = false
                },
                sessionStoreAvailable: sessionStore != nil,
                onClose: { bridge.showServerPicker = false }
            )
        }
        .sheet(isPresented: $bridge.showSessionSwitcher) {
            SessionSwitcherSheet(
                onClose: { bridge.showSessionSwitcher = false },
                onNewSession: {
                    bridge.showSessionSwitcher = false
                    bridge.showServerPicker = true
                }
            )
        }
        // v3 sheets：主题选择器 / tmux / 录制列表 / 路径预览。
        .sheet(isPresented: $showThemePicker) {
            TerminalThemePickerView()
        }
        .sheet(isPresented: $showTmux) {
            if let server {
                TmuxSessionView(server: server, dataSource: currentDataSource)
            }
        }
        .sheet(isPresented: $showRecordings) {
            TerminalRecordingListView(host: server?.host, username: server?.username)
        }
        .sheet(item: Binding(
            get: { previewPath.map { PathPreviewBox(path: $0) } },
            set: { _ in previewPath = nil }
        )) { box in
            if let server {
                TerminalPathPreviewView(server: server, remotePath: box.path)
            }
        }
        .sheet(item: Binding(
            get: { previewURL.map { URLPreviewBox(urlString: $0) } },
            set: { _ in previewURL = nil }
        )) { box in
            SafariPreviewView(urlString: box.urlString)
        }
        // F8：录制停了且文件写好了，提示一次（不自动跳页）。
        .alert("录制已保存", isPresented: Binding(
            get: { justSavedRecording != nil },
            set: { if !$0 { justSavedRecording = nil } }
        )) {
            Button("去回放") {
                justSavedRecording = nil
                showRecordings = true
            }
            Button("稍后", role: .cancel) { justSavedRecording = nil }
        } message: {
            Text("录制文件已存到“终端录制”列表里。")
        }
        .alert("主机指纹确认", isPresented: Binding(
            get: { pendingHostKey != nil },
            set: { if !$0 { pendingHostKey = nil } }
        )) {
            Button("信任") {
                if let pending = pendingHostKey, let server {
                    HostKeyStore.shared.save(
                        key: pending.keyString,
                        forHost: server.host,
                        port: server.port
                    )
                    pendingHostKey = nil
                    reconnect()
                }
            }
            Button("取消", role: .cancel) { pendingHostKey = nil }
        } message: {
            if let pending = pendingHostKey {
                Text("首次连接该主机，请核对指纹：\n\(pending.fingerprint)")
            }
        }
        .alert("主机密钥已变化", isPresented: Binding(
            get: { pendingMismatch != nil },
            set: { if !$0 { pendingMismatch = nil } }
        )) {
            Button("仍信任并更新") {
                if let pending = pendingMismatch, let server {
                    // 用户已在弹窗里对照过旧/新指纹：一步把新 key 存下再重连。
                    HostKeyStore.shared.save(
                        key: pending.newKeyString,
                        forHost: server.host,
                        port: server.port
                    )
                    pendingMismatch = nil
                    reconnect()
                }
            }
            Button("取消", role: .cancel) { pendingMismatch = nil }
        } message: {
            if let pending = pendingMismatch {
                Text("主机密钥变了（可能是中间人，也可能是服务器重装）。\n旧指纹：\(pending.oldFingerprint)\n新指纹：\(pending.newFingerprint)")
            }
        }
        .alert("重连失败", isPresented: Binding(
            get: { reconnectError != nil },
            set: { if !$0 { reconnectError = nil } }
        )) {
            Button("好", role: .cancel) { reconnectError = nil }
        } message: {
            Text(reconnectError ?? "")
        }
    }

    // MARK: - 顶栏

    /// 纸感终端页眉（预览图）：ZZUU-SSH / TERMINAL + 红橙 02、衬线标题、
    /// 已连接状态行、扁平图标工具栏（图标+小字）、断开红橙描边。
    /// 铬固定深墨底（terminalBackground），不跟终端主题走——浅色主题下
    /// 纸白字仍可读（第 5 轮审计 U-01）。
    private var topBar: some View {
        VStack(spacing: 10) {
            PaperMasthead(label: "ZZUU-SSH / TERMINAL", number: "02", onDark: true)
            HStack(alignment: .center, spacing: 10) {
                // 返回列表（会话继续在后台跑，不断开）：只有容器里有
                // sessionStore 时才有处可回；本地 Tab 没有返回目标，不画。
                if let store = sessionStore {
                    Button {
                        store.isContainerPresented = false
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.title3.weight(.medium))
                            .foregroundStyle(Color.mistPaperWhiteOnDark)
                            .frame(width: 32, height: 40)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回服务器列表")
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(liveTitle)
                            .font(.paperSerif(30))
                            .foregroundStyle(Color.mistPaperWhiteOnDark)
                            .lineLimit(1)
                        // U10：测试环境标题旁鼠尾草点标识（固定深底专用色）。
                        if server?.styleName == "testing" {
                            Circle()
                                .fill(Color.mistAccentOnDark)
                                .frame(width: 8, height: 8)
                                .accessibilityLabel("测试环境")
                        }
                    }
                    HStack(spacing: 6) {
                        Circle()
                            .fill(disconnected ? Color.mistPaperRedOrangeOnDark
                                               : Color.mistAccentOnDark)
                            .frame(width: 7, height: 7)
                        Text(statusLineText)
                            .font(.subheadline)
                            .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.75))
                            .lineLimit(1)
                    }
                }
                Spacer()
                // 预览图右上角三线菜单：收纳 tmux / 会话切换 / 新建 / 粘贴 /
                // 自定义扩展栏（悬浮 + 菜单里也有同款入口，一个不丢）。
                Menu {
                    if !isLocal, server != nil {
                        Button {
                            showTmux = true
                        } label: {
                            Label("tmux 会话管理", systemImage: "rectangle.stack.badge.plus")
                        }
                    }
                    Button {
                        bridge.showSessionSwitcher = true
                    } label: {
                        Label("会话切换", systemImage: "rectangle.stack")
                    }
                    Button {
                        bridge.showServerPicker = true
                    } label: {
                        Label("新建会话", systemImage: "plus.square")
                    }
                    Button {
                        pasteFromClipboard()
                    } label: {
                        Label("粘贴", systemImage: "doc.on.clipboard")
                    }
                    Button {
                        bridge.showAccessoryCustomizer = true
                    } label: {
                        Label("自定义扩展栏", systemImage: "keyboard")
                    }
                } label: {
                    Image(systemName: "line.3.horizontal")
                        .font(.title3)
                        .foregroundStyle(Color.mistPaperWhiteOnDark)
                        .frame(width: 40, height: 40)
                }
                .accessibilityLabel("终端菜单")
            }
            Rectangle()
                .fill(Color.mistPaperWhiteOnDark.opacity(0.16))
                .frame(height: 0.5)
            HStack(alignment: .top, spacing: 0) {
                terminalToolButton(
                    icon: isRecording ? "record.circle.fill" : "record.circle",
                    label: "录制",
                    color: isRecording ? Color.mistDangerOnDark
                                       : Color.mistPaperWhiteOnDark.opacity(0.85),
                    accessibility: isRecording ? "停止录制" : "开始录制终端会话"
                ) { toggleRecording() }
                terminalToolButton(
                    icon: "play.rectangle.on.rectangle", label: "播放",
                    accessibility: "终端录制列表"
                ) { showRecordings = true }
                terminalToolButton(
                    icon: "plus.square", label: "新增",
                    accessibility: "新建会话"
                ) { bridge.showServerPicker = true }
                terminalToolButton(
                    icon: "paintpalette", label: "主题",
                    accessibility: "终端样式：主题、字体、粗体、内边距"
                ) { showThemePicker = true }
                terminalToolButton(
                    icon: "magnifyingglass", label: "搜索",
                    accessibility: "终端内搜索"
                ) {
                    showSearchBar.toggle()
                    if !showSearchBar { closeSearch() }
                }
                terminalToolButton(
                    icon: "chevron.left.forwardslash.chevron.right", label: "片段",
                    accessibility: "代码片段"
                ) { bridge.showSnippetPicker = true }
                terminalToolButton(
                    icon: "arrow.up.left.and.arrow.down.right", label: "全屏",
                    accessibility: settings.isTerminalFullscreen ? "退出全屏" : "全屏"
                ) { settings.isTerminalFullscreen.toggle() }
                if isLocal {
                    VStack(spacing: 6) {
                        Button("重启") {
                            disconnected = false
                            onRestart?()
                        }
                        .font(.subheadline)
                        .foregroundStyle(Color.mistAccentOnDark)
                        Button("停止") { disconnectAndClose() }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.mistPaperRedOrangeOnDark)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.mistPaperRedOrangeOnDark, lineWidth: 1)
                            )
                    }
                } else {
                    Button("断开") { disconnectAndClose() }
                        .font(.body.weight(.medium))
                        .foregroundStyle(Color.mistPaperRedOrangeOnDark)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.mistPaperRedOrangeOnDark, lineWidth: 1)
                        )
                        .accessibilityLabel("断开连接")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .background(Color.terminalBackground)
    }

    /// 已连接状态行文案：只写真实信息（本地 Alpine / 远程 user@host:port），
    /// 不编造 OpenSSH 版本之类拿不到的数据。
    private var statusLineText: String {
        if disconnected { return "已断开" }
        if isLocal { return "已连接 · Alpine 3.21" }
        if let server {
            return "已连接 · \(server.username)@\(server.displayAddress)"
        }
        return "已连接"
    }

    /// 工具栏扁平图标钮：图标 + 下方小字（预览图样式）。
    private func terminalToolButton(
        icon: String,
        label: String,
        color: SwiftUI.Color = SwiftUI.Color.mistPaperWhiteOnDark.opacity(0.85),
        accessibility: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.title3)
                Text(label)
                    .font(.caption2)
            }
            .foregroundStyle(color)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibility)
    }

    /// U10：生产环境红色警示条（写明“生产环境”）。
    private var productionBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text("生产环境 — 操作会直接影响线上服务，请谨慎")
                .font(.caption.weight(.semibold))
            Spacer()
        }
        .foregroundStyle(Color.mistPaperWhiteOnDark)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // 第 5 轮 U-21：裸 Color.red 改语义色 token。
        // (第 9 轮 M01) 当底必须用 mistDestructiveBackground：mistDanger
        // 深色值是提亮浅红，白字压上去对比度不够；再叠 0.85 透明度
        // 还会透出下层主题色。实色深红底白字两种外观都可读。
        .background(Color.mistDestructiveBackground)
        .accessibilityLabel("生产环境")
    }

    /// O7：健康横条的文案；healthy 时为 nil（不显示）。只在状态变化时翻。
    private var healthBannerText: String? {
        switch healthMonitor.health {
        case .healthy:
            return nil
        case .slow(let seconds):
            return "连接变慢（往返 \(String(format: "%.1f", seconds)) 秒）"
        case .failed(let reason):
            return "连接健康检查失败：\(reason)"
        }
    }

    /// O7：连接健康安静提示（只显示，不弹 alert）。
    private func healthBanner(text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(Color.mistWarningOnDark)
            Text(text)
                .font(.caption)
                .foregroundColor(Color.mistPaperWhiteOnDark)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // 纸感横条：固定深墨卡底 + 发丝线，浅色终端主题下纸白字仍成立。
        .background(Color(hex: 0x171D18))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(hex: 0x2A332B)).frame(height: 0.5)
        }
    }

    /// v4：镜像输入开着时的提示条（一直可见，打字前就能看到）。
    private func mirrorBanner(targetCount: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.on.rectangle")
                .foregroundStyle(Color.mistWarningOnDark)
            Text("镜像输入已开启：输入会同时发到另外 \(targetCount) 个会话")
                .font(.caption)
                .foregroundColor(Color.mistPaperWhiteOnDark)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.mistWarningOnDark.opacity(0.12))
        .background(Color(hex: 0x171D18))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(hex: 0x2A332B)).frame(height: 0.5)
        }
        .accessibilityLabel("镜像输入已开启，输入会同时发到另外 \(targetCount) 个会话")
    }

    /// F8 录制开关：开始时记当前终端尺寸进 cast 头；停止时后台写文件。
    private func toggleRecording() {
        if isRecording {
            isRecording = false
            let recorder = recorder
            Task {
                justSavedRecording = await recorder.stopAndSave()
            }
        } else {
            let dims = bridge.terminalView?.terminalDimensions
            recorder.start(cols: dims?.cols ?? 80, rows: dims?.rows ?? 24)
            isRecording = true
        }
    }

    // MARK: - U3 选区小条

    /// 长按选词后 SwiftTerm 自带菜单（复制/粘贴/选词/全选）之外，
    /// 再给一条常驻小条：复制走系统剪贴板，搜索直接进 F6 搜索。
    private func selectionPill(text: String) -> some View {
        HStack(spacing: 12) {
            Text("已选 \(text.count) 字")
                .font(.caption)
                .foregroundColor(Color.mistPaperWhiteOnDark.opacity(0.8))
                .lineLimit(1)
            Spacer()
            Button(selectionCopied ? "已复制" : "复制") {
                copySelectionAnonymized(text)
                selectionCopied = true
            }
            .foregroundStyle(Color.mistAccentOnDark)
            Button("搜索") {
                searchQuery = text
                showSearchBar = true
                runSearch(forward: true)
            }
            .foregroundStyle(Color.mistAccentOnDark)
            // U5：选区像文件路径（/… 或 ~/…）时给“预览”入口；
            // 像网址时给“打开网页”入口。长按选词是 SwiftTerm 内置的
            //（0.7s 长按出选词），这里复用选区，不另加手势抢长按。
            if let path = Self.pathFromSelection(text) {
                Button("预览") {
                    bridge.selectionText = nil
                    previewPath = path
                }
                .foregroundStyle(Color.mistAccentOnDark)
            } else if let url = Self.urlFromSelection(text) {
                Button("打开网页") {
                    bridge.selectionText = nil
                    previewURL = url
                }
                .foregroundStyle(Color.mistAccentOnDark)
            }
            Button {
                bridge.selectionText = nil
            } label: {
                Image(systemName: "xmark")
                    .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.6))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(hex: 0x171D18))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(hex: 0x2A332B)).frame(height: 0.5)
        }
    }

    /// U28：复制选区时若开着截图匿名化，主机名/用户名先替换成 ***。
    private func copySelectionAnonymized(_ text: String) {
        let clean = settings.anonymizeScreenshots
            ? ScreenshotAnonymizer.anonymize(text, host: server?.host, username: server?.username)
            : text
        UIPasteboard.general.string = clean
    }

    /// 选区 → 文件路径：去句尾标点，以 /、~/、./ 开头且含 /、不含空格；
    /// 带 ~ 的按 $HOME 展开（预览时再由服务器展开，这里只做展示用拼串）。
    static func pathFromSelection(_ text: String) -> String? {
        var candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 剥句尾标点与引号（与 F7 的链接清洗同款做法）。
        while let last = candidate.last, ".,;:!?\"'".contains(last) { candidate.removeLast() }
        guard !candidate.contains(" "),
              candidate.contains("/"),
              candidate.hasPrefix("/") || candidate.hasPrefix("~/") || candidate.hasPrefix("./") else {
            return nil
        }
        // 排除网址（http://… 里也有 /）。
        guard !candidate.lowercased().hasPrefix("http") else { return nil }
        return candidate
    }

    /// 选区 → 网址：http(s)://… 或 www.… 开头。
    static func urlFromSelection(_ text: String) -> String? {
        let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.lowercased().hasPrefix("http://") || candidate.lowercased().hasPrefix("https://") {
            return candidate
        }
        if candidate.lowercased().hasPrefix("www.") {
            return "https://" + candidate
        }
        return nil
    }

    // MARK: - 断线横条

    private var disconnectedBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "wifi.slash")
                .foregroundStyle(Color.mistPaperRedOrangeOnDark)
            VStack(alignment: .leading, spacing: 2) {
                Text("已断开")
                    .foregroundColor(Color.mistPaperWhiteOnDark)
                if let disconnectReason, !disconnectReason.isEmpty {
                    Text(disconnectReason)
                        .font(.caption)
                        .foregroundColor(Color.mistPaperWhiteOnDark.opacity(0.75))
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            Spacer()
            if isLocal {
                Button("重启") {
                    disconnected = false
                    disconnectReason = nil
                    onRestart?()
                }
                .foregroundStyle(Color.mistAccentOnDark)
            } else {
                Button("重连") { reconnect() }
                    .foregroundStyle(Color.mistAccentOnDark)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // 纸感断开横幅：深墨卡底 + 左侧红橙竖线，原因小字保留可选中复制。
        .background(Color(hex: 0x171D18))
        .overlay(alignment: .leading) {
            Rectangle().fill(Color.mistPaperRedOrangeOnDark).frame(width: 3)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(hex: 0x2A332B)).frame(height: 0.5)
        }
    }

    // MARK: - F6 搜索

    /// 第 5 轮审计 U-09：输入防抖 0.25 秒再搜（与编辑器高亮同款做法），
    /// 连续敲字时不每字同步搜 + 滚动；Return / 上下条仍走 runSearch 立即搜。
    private func scheduleSearch() {
        searchDebounceTask?.cancel()
        searchDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            runSearch(forward: true)
        }
    }

    private func runSearch(forward: Bool) {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            bridge.clearSearch()
            searchIndex = 0
            searchTotal = 0
            searchCapped = false
            return
        }
        let outcome = forward
            ? bridge.searchNext(term: query, caseSensitive: searchCaseSensitive)
            : bridge.searchPrevious(term: query, caseSensitive: searchCaseSensitive)
        searchIndex = outcome.index
        searchTotal = outcome.total
        searchCapped = outcome.capped
    }

    private func closeSearch() {
        showSearchBar = false
        searchQuery = ""
        searchIndex = 0
        searchTotal = 0
        searchCapped = false
        bridge.clearSearch()
    }

    // MARK: - U22 粘贴 / U19 下滑关闭

    // MARK: - v4 镜像输入（视图侧的发送入口：粘贴 / 代码片段）
    //
    // 键盘输入走 coordinator 的 send(source:data:)（已接镜像），
    // 这里只管视图侧直接调 currentDataSource.send 的两处（粘贴、片段），
    // 让“粘贴也是 send 路径”同样被镜像。目标已断开就跳过，不弹错。

    /// 发给当前会话，并（镜像开着时）同步发给选中的其他会话。
    private func sendInput(_ data: Data) {
        currentDataSource.send(data)
        guard let store = sessionStore, store.mirrorEnabled else { return }
        for target in store.mirrorTargets where target.id != ownSessionID {
            target.dataSource?.send(data)
        }
    }

    private func pasteFromClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        sendInput(Data(text.utf8))
    }

    /// U19 下滑回主页面：服务器终端下滑只把容器滑下去（和顶上“‹ 服务器”
    /// 按钮一致），会话不断、不关；本地终端没有会话仓库，走旧的 onClose
    ///（断开并返回）。
    private func handleSwipeDown() {
        if let store = sessionStore {
            store.isContainerPresented = false
        } else {
            disconnectAndClose()
        }
    }

    // MARK: - 断开 / 重连

    private func disconnectAndClose() {
        currentDataSource.close()
        onClose()
    }

    private func reconnect() {
        guard let server else { return }
        // 第 4 轮审计 C-17：按页防重入（见 isReconnecting 的注释）。
        guard !isReconnecting else { return }
        isReconnecting = true
        Task {
            defer { isReconnecting = false }
            do {
                let session = try await SSHConnectionManager.shared.connect(server: server)
                // (第 13 轮 M02) 有 store 时先写回 store、页自己不动状态：
                // store 里换了数据源，容器会按新 pageID 重建本页，新数据源由
                // init 传进去；旧页卸载时 onDisappear 关的是旧数据源（已关过，
                // 幂等）。顺序不能反——若先换了本页的 currentDataSource 再写回，
                // 重建时旧页 onDisappear 读到的就是新会话，会把它关掉，重连
                // 表面成功、终端立刻变空白。写回失败（tab 已关）时关掉新建的
                // 连接（与 store.reconnect 同款），不留孤儿。
                if let store = sessionStore, let ownSessionID {
                    let old = currentDataSource
                    old.close()
                    if store.replaceDataSource(id: ownSessionID, dataSource: session) {
                        return
                    }
                    session.close()
                    return
                }
                // 旧独立入口（无 store）：保持今天的行为，本页自己换数据源。
                // 第 4 轮审计 N-01：旧数据源必须显式关掉。只靠取消 pumpTask
                // 停不掉它——AsyncStream 的 for await 在空闲时不响应取消，
                // 被取消的 pump 仍挂在流上、强持有旧数据源，旧 SSH 连接就泄漏了。
                // 关掉旧数据源会结束它的输出流，旧 pump 的 for await 随之退出。
                // （store 层的 reconnect 已有关旧数据源，这里旧入口补上。）
                let old = currentDataSource
                currentDataSource = session
                old.close()
                // 换数据源：用 .id() 重建 SwiftTermView（新 Coordinator、新 pump）。
                sessionID = UUID()
                disconnected = false
                disconnectReason = nil
            } catch let error as SSHConnectionError {
                switch error {
                case .unknownHostKey(let fingerprint, let keyString):
                    pendingHostKey = (fingerprint, keyString)
                case .hostKeyMismatch(let fingerprint, let keyString):
                    let oldFingerprint = HostKeyStore.shared.knownFingerprint(
                        forHost: server.host, port: server.port) ?? "未知"
                    pendingMismatch = (oldFingerprint, fingerprint, keyString)
                default:
                    // (第 7 轮 R7-X1) SSHConnectionError 有 9 个 case，
                    // 只列 2 个、无 default 的 switch 编不过；其他错误
                    // 与通用 catch 同款处理。
                    // 原因同时写进横幅：本页挂了多个 alert，SwiftUI
                    // 同一时刻只呈现一个，重连失败弹框可能被吞，
                    // 横幅是保底可见的那一份。
                    disconnectReason = error.localizedDescription
                    disconnected = true
                    reconnectError = error.localizedDescription
                }
            } catch {
                disconnectReason = error.localizedDescription
                disconnected = true
                reconnectError = error.localizedDescription
            }
        }
    }
}

// MARK: - U18 新建会话：服务器选择

private struct ServerPickerSheet: View {
    @Environment(ServerStore.self) private var serverStore
    var onPickServer: (Server) -> Void
    var onPickLocal: () -> Void
    var sessionStoreAvailable: Bool
    var onClose: () -> Void

    var body: some View {
        NavigationStack {
            List {
                if !sessionStoreAvailable {
                    Section {
                        Text("会话容器尚未接入：新建会话需要 TerminalSessionStore（会话工人提供）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("本地") {
                    Button {
                        onPickLocal()
                    } label: {
                        Label("本地 · iSH", systemImage: "terminal")
                    }
                    .disabled(!sessionStoreAvailable)
                }
                Section("服务器") {
                    ForEach(serverStore.servers) { server in
                        Button {
                            onPickServer(server)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(server.name)
                                Text("\(server.host):\(server.port)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .disabled(!sessionStoreAvailable)
                    }
                }
            }
            .navigationTitle("新建会话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onClose)
                }
            }
        }
    }
}

// MARK: - U20 会话切换器

private struct SessionSwitcherSheet: View {
    @Environment(\.terminalSessionStore) private var sessionStore
    var onClose: () -> Void
    var onNewSession: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if let store = sessionStore {
                    List {
                        ForEach(store.sessions, id: \.id) { session in
                            Button {
                                store.activate(id: session.id)
                                onClose()
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(session.title)
                                            .foregroundStyle(Color.mistPrimaryText)
                                        Text(session.isLocal ? "本地 · iSH" : (session.server?.name ?? ""))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if store.activeSessionID == session.id {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.mistAccent)
                                    }
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    store.close(id: session.id)
                                } label: {
                                    Label("关闭", systemImage: "xmark")
                                }
                                .tint(Color.mistDestructiveBackground)
                            }
                        }
                        Section {
                            Button {
                                onNewSession()
                            } label: {
                                Label("新建会话", systemImage: "plus")
                            }
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "会话容器尚未接入",
                        systemImage: "rectangle.stack",
                        description: Text("会话切换需要 TerminalSessionStore（会话工人提供）。")
                    )
                }
            }
            .navigationTitle("会话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onClose)
                }
            }
        }
    }
}

// MARK: - 终端输出按帧合并

/// 后台收到的字节先攒进 pending，只在主线程每轮 runloop 最多喂一次。
/// “已安排刷新”标志位保证：已有未刷新的批次在排队时，不重复排队。
/// cat 大文件这种输出洪峰只会攒批、不会逐字节重绘。
/// 注意：这只管输出；输入走 delegate send 回调，立即发送，不经过这里。
private final class OutputCoalescer: @unchecked Sendable {
    /// (第 10 轮 H04) pending 字节上限 256KB：主线程忙时 flush 跟不上
    /// 输出洪峰，pending 以前无上限攒，cat 大文件能攒到几十 MB，
    /// flush 时一次性喂给终端还会长时间占主线程。超限丢最旧字节
    /// （保留最新输出），flush 时在批首插一行截断标记明说丢过。
    private static let maxPendingBytes = 262_144
    private static let truncationMarker = Data("\r\n…（输出过快，已截断部分内容）\r\n".utf8)

    private let lock = NSLock()
    private var pending = Data()
    private var flushScheduled = false
    private var truncatedSinceFlush = false
    private let feed: (ArraySlice<UInt8>) -> Void

    init(feed: @escaping (ArraySlice<UInt8>) -> Void) {
        self.feed = feed
    }

    func append(_ data: Data) {
        lock.lock()
        pending.append(data)
        if pending.count > Self.maxPendingBytes {
            pending.removeFirst(pending.count - Self.maxPendingBytes)
            truncatedSinceFlush = true
        }
        let shouldSchedule = !flushScheduled
        flushScheduled = true
        lock.unlock()
        guard shouldSchedule else { return }
        DispatchQueue.main.async { [weak self] in self?.flush() }
    }

    private func flush() {
        lock.lock()
        var batch = pending
        pending.removeAll(keepingCapacity: true)
        flushScheduled = false
        let truncated = truncatedSinceFlush
        truncatedSinceFlush = false
        lock.unlock()
        guard !batch.isEmpty else { return }
        if truncated {
            batch = Self.truncationMarker + batch
        }
        feed(ArraySlice([UInt8](batch)))
    }
}

// MARK: - SwiftTerm UIViewRepresentable

/// 名字特意不叫 TerminalView，避免与 SwiftTerm 的 TerminalView 类撞名。
private struct SwiftTermView: UIViewRepresentable {
    let dataSource: any TerminalDataSource
    let fontSize: Double
    let settings: AppSettings
    let bridge: TerminalBridge
    var disconnected: Binding<Bool>
    var disconnectReason: Binding<String?>
    var liveTitle: Binding<String>
    /// v3：录制器（后台 pump 分叉喂输出字节）与健康监测（按键/输出时刷新空闲计时）。
    var recorder: TerminalRecorder?
    var healthMonitor: ConnectionHealthMonitor?
    /// v4 镜像输入：会话 store（没有就是独立打开的旧入口，镜像不启用）
    /// 与本页会话 id（转发时排除自己）。
    var sessionStore: TerminalSessionStore?
    var ownSessionID: UUID?

    func makeCoordinator() -> TerminalCoordinator {
        TerminalCoordinator(
            dataSource: dataSource,
            settings: settings,
            bridge: bridge,
            disconnected: disconnected,
            disconnectReason: disconnectReason,
            liveTitle: liveTitle,
            recorder: recorder,
            healthMonitor: healthMonitor,
            sessionStore: sessionStore,
            ownSessionID: ownSessionID
        )
    }

    func makeUIView(context: Context) -> TerminalView {
        // O3：回滚缓冲区设内存上限。SwiftTerm 默认就是 500 行，这里显式定为
        // 1000 行（1000 行 × 200 列 × 每格约 40 字节 ≈ 8 MB 上限），
        // cat 大文件也吃不爆内存；内存压力下由 coordinator 收紧到 100 行。
        var options = TerminalOptions.default
        options.scrollback = 1000
        options.cursorStyle = context.coordinator.terminalCursorStyle()
        let theme = TerminalThemeService.theme(id: settings.terminalThemeID)
        let view = TerminalView(
            frame: .zero,
            font: TerminalFontManager.terminalFont(named: settings.customFontName, size: CGFloat(fontSize)),
            options: options
        )
        // v3：主题颜色立即生效（改 TerminalView 的颜色属性）。
        view.nativeBackgroundColor = theme.backgroundUIColor
        view.nativeForegroundColor = theme.foregroundUIColor
        view.selectedTextBackgroundColor = theme.selectionUIColor
        // F7 链接：隐式检测开（默认就是 .implicit，这里显式定死），
        // iOS 上点按激活（默认 .tap），显式 OSC 8 与隐式 URL 都可点。
        // 激活时调 delegate requestOpenLink(source:request:)。
        view.linkReporting = .implicit
        view.touchLinkActivation = .tap
        // F6：全部匹配同时高亮，当前匹配走选区颜色。
        view.highlightsAllSearchMatches = true
        // U4 光标颜色：有自定义色就用它，否则跟前景色（纸白）。
        context.coordinator.applyCursorColor(to: view)
        // U31 键盘外观：深色终端配深色键盘。
        view.keyboardAppearance = context.coordinator.uiKeyboardAppearance()
        view.terminalDelegate = context.coordinator
        context.coordinator.attach(view)
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {
        context.coordinator.applyFontSize(fontSize, to: view)
        context.coordinator.applyPreferences(to: view)
        context.coordinator.applyTheme(to: view)
        context.coordinator.initialResizeIfNeeded(view)
    }

    static func dismantleUIView(_ view: TerminalView, coordinator: TerminalCoordinator) {
        coordinator.detach()
    }
}

// MARK: - F19 自定义扩展栏（UIInputView）
//
// SwiftTerm 自带的 TerminalAccessory 是写死布局（setupUI 里硬编码按键，
// 没有公开的增删改键 API），所以 v2 用自己的栏替换 inputAccessoryView
//（TerminalView.inputAccessoryView 是公开可写的；setupAccessoryView 只在
// 初始化调一次，替换后不会被重置，updateUIView 里仍有兜底重装）。
// 栏只发字节：按键直接调 dataSource.send，不走 TerminalView.send，
// 这样 U2 的粘滞修饰键不会被 SwiftTerm 的“一发就清”逻辑清掉。
private final class CustomAccessoryBar: UIInputView {
    var onKey: ((AccessoryKey) -> Void)?
    var onLongPress: (() -> Void)?

    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private var currentKeys: [AccessoryKey] = []
    private var ctrlSticky = false
    private var altSticky = false

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 44), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        backgroundColor = UIColor(Color.terminalBackground)
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: scrollView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            stack.heightAnchor.constraint(equalTo: scrollView.heightAnchor),
        ])
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.6
        addGestureRecognizer(longPress)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        if gesture.state == .began { onLongPress?() }
    }

    /// 重建按键（顺序/显隐/粘滞高亮变化时调）。
    func configure(keys: [AccessoryKey], ctrlSticky: Bool, altSticky: Bool) {
        let changed = keys != currentKeys || ctrlSticky != self.ctrlSticky || altSticky != self.altSticky
        guard changed else { return }
        self.ctrlSticky = ctrlSticky
        self.altSticky = altSticky
        currentKeys = keys
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for key in keys {
            stack.addArrangedSubview(makeButton(for: key))
        }
    }

    private func makeButton(for key: AccessoryKey) -> UIButton {
        let button = UIButton(type: .system)
        var config = UIButton.Configuration.filled()
        // (第 9 轮 H04) 粘滞高亮是浅鼠尾草底，前景必须反转成深墨：
        // 恒纸白字压在浅鼠尾草上看不见。非粘滞键纸白字 + 发丝描边 chips。
        config.baseForegroundColor = isStickyHighlighted(for: key)
            ? UIColor(Color(hex: 0x101613))
            : UIColor(Color.mistPaperWhiteOnDark)
        config.background.backgroundColor = stickyHighlight(for: key)
        config.background.cornerRadius = 8
        config.background.strokeColor = UIColor(Color(hex: 0x2A332B))
        config.background.strokeWidth = 0.5
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)
        if let image = key.systemImage {
            config.image = UIImage(systemName: image)
        } else {
            config.title = key.title
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = UIFont.monospacedSystemFont(ofSize: 15, weight: .regular)
                return attributes
            }
        }
        button.configuration = config
        button.heightAnchor.constraint(equalToConstant: 36).isActive = true
        button.addAction(UIAction { [weak self] _ in self?.onKey?(key) }, for: .touchUpInside)
        // 第 5 轮 U-13：粘滞键只靠底色区分，读屏读不到开关状态；补上
        // accessibilityValue 与 isSelected trait。configure() 在粘滞变化
        // 时重建按钮，值跟着更新。
        if key == .ctrl || key == .alt {
            let sticky = key == .ctrl ? ctrlSticky : altSticky
            button.accessibilityValue = sticky ? "已锁定" : "未锁定"
            if sticky { button.accessibilityTraits.insert(.selected) }
        }
        // (第 16 轮 N01) 图键没有文字标题，VoiceOver 读不出名字；按 key 给
        // 中文名。文字键自带 title，不用另设。ctrl/alt 的 value 与 selected
        // trait（R5 U-13）一字不动。
        if key.systemImage != nil {
            switch key {
            case .left: button.accessibilityLabel = "左移"
            case .down: button.accessibilityLabel = "下移"
            case .up: button.accessibilityLabel = "上移"
            case .right: button.accessibilityLabel = "右移"
            case .hideKeyboard: button.accessibilityLabel = "收起键盘"
            default: break
            }
        }
        return button
    }

    private func isStickyHighlighted(for key: AccessoryKey) -> Bool {
        switch key {
        case .ctrl where ctrlSticky, .alt where altSticky:
            return true
        default:
            return false
        }
    }

    private func stickyHighlight(for key: AccessoryKey) -> UIColor {
        // 扩展栏底色固定深墨，高亮用固定浅鼠尾草（mistAccentOnDark），
        // 不随系统外观翻转；前景在 makeButton 里配深墨。非粘滞键深墨卡底。
        isStickyHighlighted(for: key)
            ? UIColor(Color.mistAccentOnDark)
            : UIColor(Color(hex: 0x171D18))
    }
}

// MARK: - TerminalViewDelegate 全量实现
//
// 协议的默认实现只有 3 个（bell(source:style:)、selectionFinished、
// programStatusChanged），其余方法没有默认实现——这里全部显式实现，
// 不赌默认实现存在。签名以 SwiftTerm main 分支
// Sources/SwiftTerm/Apple/TerminalViewDelegate.swift 为准核实过。

@MainActor
private final class TerminalCoordinator: NSObject, TerminalViewDelegate, UIGestureRecognizerDelegate {
    private let dataSource: any TerminalDataSource
    private let settings: AppSettings
    private let bridge: TerminalBridge
    private var disconnected: Binding<Bool>
    private var disconnectReason: Binding<String?>
    private var liveTitle: Binding<String>
    /// v3：录制器与健康监测（SwiftTermView 传进来，可空）。
    private let recorder: TerminalRecorder?
    private let healthMonitor: ConnectionHealthMonitor?
    /// v4 镜像输入：会话 store 与本页会话 id（没有 store = 旧独立入口，不镜像）。
    private let sessionStore: TerminalSessionStore?
    private let ownSessionID: UUID?

    private weak var terminalView: TerminalView?
    private var pumpTask: Task<Void, Never>?
    private var coalescer: OutputCoalescer?
    private var lastFontSize: Double?
    private var didInitialResize = false
    /// 内存警告监听 token：内存压力下把回滚上限从 1000 收紧到 100 行
    ///（changeScrollback 会自动丢弃旧行，只留最近的；本会话内不再放宽，
    /// 下次打开终端页重新按 1000 行起）。
    private var memoryWarningObserver: NSObjectProtocol?

    // MARK: 偏好缓存（updateUIView 里比对，变了才动 view）
    private var lastCursorStyle: CursorStyle?
    private var lastCursorColorHex: String?
    private var lastKeyboardAppearance: UIKeyboardAppearance?
    private var lastAccessorySignature = ""

    // MARK: U2 粘滞修饰键（自有状态，不走 SwiftTerm 的 controlModifier，
    // 因为 SwiftTerm 发一次就自动清掉——粘滞要一直锁到用户再点一下）。
    private var stickyCtrl = false
    private var stickyAlt = false

    // MARK: F19 双指捏合调字号
    private var pinchStartSize: Double?

    private var accessoryBar: CustomAccessoryBar?

    init(
        dataSource: any TerminalDataSource,
        settings: AppSettings,
        bridge: TerminalBridge,
        disconnected: Binding<Bool>,
        disconnectReason: Binding<String?>,
        liveTitle: Binding<String>,
        recorder: TerminalRecorder? = nil,
        healthMonitor: ConnectionHealthMonitor? = nil,
        sessionStore: TerminalSessionStore? = nil,
        ownSessionID: UUID? = nil
    ) {
        self.dataSource = dataSource
        self.settings = settings
        self.bridge = bridge
        self.disconnected = disconnected
        self.disconnectReason = disconnectReason
        self.liveTitle = liveTitle
        self.recorder = recorder
        self.healthMonitor = healthMonitor
        self.sessionStore = sessionStore
        self.ownSessionID = ownSessionID
    }

    /// 接线：建输出合并器、挂 onExit、启动后台 pump、装扩展栏与手势。
    /// feedSender 是线程安全的，后台 pump 直接喂，不用每次回主线程。
    func attach(_ view: TerminalView) {
        terminalView = view
        bridge.terminalView = view
        // O3：内存警告时收紧回滚上限（100 行），防 cat 大文件吃爆内存。
        // 只抓 view 的弱引用，不持有 coordinator 本身。
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak view] _ in
            view?.changeScrollback(100)
        }
        installAccessoryBar(on: view)
        installGestures(on: view)
        let sender = view.feedSender
        let coalescer = OutputCoalescer { bytes in
            sender.feed(byteArray: bytes)
        }
        self.coalescer = coalescer
        // onExit 回调在主队列；里面不调 send，只翻断线状态并带上原因。
        dataSource.onExit = { [weak self] exitCode, reason in
            DispatchQueue.main.async {
                guard let self else { return }
                if let reason, !reason.isEmpty {
                    self.disconnectReason.wrappedValue = reason
                } else if let exitCode, exitCode != 0 {
                    self.disconnectReason.wrappedValue = "远端 shell 已退出（退出码 \(exitCode)）"
                } else {
                    // 正常退出：清掉上一次的旧原因，别串到这次横幅上。
                    self.disconnectReason.wrappedValue = nil
                }
                self.disconnected.wrappedValue = true
            }
        }
        // v3：输出分叉——主路仍走 OutputCoalescer 按帧合并喂终端；
        // 录制只录这路输出字节（不录入），无障碍文本与健康探活也在
        // 这里顺手记一笔，都不回主线程、不动渲染帧率。
        // 注意：bridge 是 @MainActor 的 @Observable 类，后台线程调它的
        // noteOutputChunk 会切到主线程执行（Swift 6 下以编译器结论为准，
        // v3 CI 核对；如报隔离错误，改为经 MainActor.run 转发）。
        let recorder = recorder
        let bridge = bridge
        let healthMonitor = healthMonitor
        pumpTask = Task.detached { [dataSource, coalescer] in
            for await chunk in dataSource.output {
                coalescer.append(chunk)
                recorder?.record(chunk)
                await MainActor.run {
                    bridge.noteOutputChunk(chunk)
                    healthMonitor?.noteActivity()
                }
            }
        }
    }

    func detach() {
        pumpTask?.cancel()
        pumpTask = nil
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
            memoryWarningObserver = nil
        }
        bridge.terminalView = nil
        dataSource.onExit = nil
    }

    func applyFontSize(_ size: Double, to view: TerminalView) {
        guard lastFontSize != size else { return }
        lastFontSize = size
        // v3：自定义字体（TerminalFontManager），取不到回落系统等宽。
        view.font = TerminalFontManager.terminalFont(named: settings.customFontName, size: CGFloat(size))
    }

    /// v3：主题切换立即生效（改 TerminalView 的颜色属性）。
    /// 自定义光标色优先：用户设了 cursorColorHex 就不被主题光标色覆盖。
    private var lastThemeID: String?
    func applyTheme(to view: TerminalView) {
        guard lastThemeID != settings.terminalThemeID else { return }
        lastThemeID = settings.terminalThemeID
        let theme = TerminalThemeService.theme(id: settings.terminalThemeID)
        view.nativeBackgroundColor = theme.backgroundUIColor
        view.nativeForegroundColor = theme.foregroundUIColor
        view.selectedTextBackgroundColor = theme.selectionUIColor
        if settings.cursorColorHex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            view.caretColor = theme.cursorUIColor
        }
        // 注意：粗体开关未接线——SwiftTerm 未见公开 API，该设置仅存档、
        // 不假装生效；选中颜色已接线（selectedTextBackgroundColor）。
    }

    /// U4 光标样式：形状 × 闪烁 → CursorStyle（已核实：
    /// TerminalOptions.cursorStyle / TerminalView.setCursorStyle(_:)）。
    /// 注意：终端里的程序可用 DECSCUSR（CSI Ps SP q）改光标样式，
    /// 那是程序侧的请求，会覆盖这里的设置；下次偏好变化时再以设置为准。
    func terminalCursorStyle() -> CursorStyle {
        switch (settings.cursorShape, settings.cursorBlink) {
        case (.block, true): return .blinkBlock
        case (.block, false): return .steadyBlock
        case (.bar, true): return .blinkBar
        case (.bar, false): return .steadyBar
        case (.underline, true): return .blinkUnderline
        case (.underline, false): return .steadyUnderline
        }
    }

    /// U4 光标颜色：有自定义色就用它；否则跟前景色（纸白）。
    /// SwiftTerm 没有公开的“恢复默认光标色”API（caretColor 的 setter
    /// 会把 cursorColorIsDefault 置 false），所以默认态用前景色近似。
    func applyCursorColor(to view: TerminalView) {
        let raw = settings.cursorColorHex.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            view.caretColor = view.nativeForegroundColor
        } else {
            let cleaned = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
            let value = UInt32(cleaned, radix: 16) ?? 0xFFFFFF
            view.caretColor = UIColor(Color(hex: value))
        }
    }

    /// U31 键盘外观映射
    func uiKeyboardAppearance() -> UIKeyboardAppearance {
        switch settings.keyboardAppearance {
        case .system: return .default
        case .dark: return .dark
        case .light: return .light
        }
    }

    /// updateUIView 里调用：光标、键盘外观、扩展栏，变了才动 view。
    func applyPreferences(to view: TerminalView) {
        let style = terminalCursorStyle()
        if lastCursorStyle != style {
            lastCursorStyle = style
            view.setCursorStyle(style)
        }
        if lastCursorColorHex != settings.cursorColorHex {
            lastCursorColorHex = settings.cursorColorHex
            applyCursorColor(to: view)
        }
        let appearance = uiKeyboardAppearance()
        if lastKeyboardAppearance != appearance {
            lastKeyboardAppearance = appearance
            view.keyboardAppearance = appearance
            // 已弹起的键盘要重载才换外观
            if view.isFirstResponder { view.reloadInputViews() }
        }
        syncAccessoryBar(on: view)
    }

    /// 出现时读当前尺寸（0 则 fallback 80x24）调一次 resize；
    /// 之后尺寸变化走 sizeChanged 回调。
    func initialResizeIfNeeded(_ view: TerminalView) {
        guard !didInitialResize, view.bounds.width > 0 else { return }
        didInitialResize = true
        let dims = view.terminalDimensions
        dataSource.resize(cols: dims.cols > 0 ? dims.cols : 80, rows: dims.rows > 0 ? dims.rows : 24)
    }

    // MARK: - F19 扩展栏与手势

    private func installAccessoryBar(on view: TerminalView) {
        let bar = CustomAccessoryBar()
        bar.onKey = { [weak self] key in self?.handleAccessoryKey(key) }
        bar.onLongPress = { [weak self] in
            // 长按扩展栏进自定义
            self?.bridge.showAccessoryCustomizer = true
        }
        accessoryBar = bar
        view.inputAccessoryView = bar
        lastAccessorySignature = ""
        syncAccessoryBar(on: view)
    }

    private func syncAccessoryBar(on view: TerminalView) {
        // 兜底：如果哪个路径把 inputAccessoryView 换回了系统栏，重装 ours。
        if !(view.inputAccessoryView is CustomAccessoryBar), let bar = accessoryBar {
            view.inputAccessoryView = bar
            if view.isFirstResponder { view.reloadInputViews() }
        }
        guard let bar = accessoryBar else { return }
        let signature = settings.accessoryKeys.map(\.rawValue).joined(separator: ",")
            + "|\(stickyCtrl)|\(stickyAlt)"
        guard signature != lastAccessorySignature else { return }
        lastAccessorySignature = signature
        bar.configure(keys: settings.accessoryKeys, ctrlSticky: stickyCtrl, altSticky: stickyAlt)
    }

    private func installGestures(on view: TerminalView) {
        // F19 双指捏合调字号：实时改 settings.fontSize（updateUIView 即时预览），
        // 松手即已保存（fontSize 的 didSet 写 UserDefaults）。
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        pinch.cancelsTouchesInView = false
        view.addGestureRecognizer(pinch)
        // U18 双指点按新建会话（与全屏无关，全屏用顶栏按钮，不冲突）。
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFingerTap.numberOfTapsRequired = 1
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.delegate = self
        view.addGestureRecognizer(twoFingerTap)
        // U19 下滑关闭会话（全屏时下滑改为恢复全屏，见 handler）。
        let swipeDown = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeDown(_:)))
        swipeDown.direction = .down
        swipeDown.delegate = self
        view.addGestureRecognizer(swipeDown)
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchStartSize = settings.fontSize
        case .changed:
            guard let start = pinchStartSize else { return }
            settings.fontSize = min(24, max(10, start * Double(gesture.scale)))
        case .ended, .cancelled, .failed:
            pinchStartSize = nil
        default:
            break
        }
    }

    @objc private func handleTwoFingerTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        bridge.showServerPicker = true
    }

    @objc private func handleSwipeDown(_ gesture: UISwipeGestureRecognizer) {
        guard gesture.state == .ended else { return }
        // 键盘弹着时下滑先收键盘，不走关闭流程（否则用户想收键盘却弹了停止确认框）。
        if let view = terminalView, view.isFirstResponder {
            view.resignFirstResponder()
            return
        }
        // U1：全屏时下滑先恢复全屏，不关闭会话。
        if settings.isTerminalFullscreen {
            settings.isTerminalFullscreen = false
            return
        }
        bridge.swipeDownCount += 1
    }

    // UIGestureRecognizerDelegate
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // 我加的三个手势（捏合/双指点按/下滑）都和终端自己的滚动、
        // 点选手势共存；下滑是否生效另由 gestureRecognizerShouldBegin
        // 按“是否已滑到底”把关，不会误关会话。
        gestureRecognizer is UIPinchGestureRecognizer
            || gestureRecognizer is UITapGestureRecognizer
            || gestureRecognizer is UISwipeGestureRecognizer
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // U19：只在已滑到底（在提示符处）时下滑才关会话，
        // 在回滚里下滑是在翻历史，不触发关闭。
        if gestureRecognizer is UISwipeGestureRecognizer {
            guard let view = terminalView else { return false }
            let maxOffsetY = view.contentSize.height - view.bounds.height
            return view.contentOffset.y >= maxOffsetY - 4
        }
        return true
    }

    // MARK: - F19 / U2 扩展栏按键

    private func handleAccessoryKey(_ key: AccessoryKey) {
        switch key {
        case .ctrl:
            // U2 粘滞：点一下锁定（高亮），再点一下解锁；Esc 不粘滞。
            stickyCtrl.toggle()
            terminalView?.controlModifier = stickyCtrl
            if let view = terminalView { syncAccessoryBar(on: view) }
        case .alt:
            stickyAlt.toggle()
            terminalView?.metaModifier = stickyAlt
            if let view = terminalView { syncAccessoryBar(on: view) }
        case .snippets:
            bridge.showSnippetPicker = true
        case .hideKeyboard:
            terminalView?.resignFirstResponder()
        default:
            if let bytes = accessoryBytes(for: key) {
                // v4：扩展栏按键也走镜像（与键盘输入同一份字节）。
                sendWithMirror(Data(bytes))
            }
        }
    }

    /// 扩展栏按键 → 发送字节（直接走 dataSource，不走 TerminalView.send，
    /// 这样粘滞修饰键不会被 SwiftTerm 发后自动清掉）。
    /// 修饰键规则：Ctrl 只对字母与方向键有意义；Alt 给文本/方向键加 ESC 前缀；
    /// F 键 / Esc / Tab 不叠加修饰键（v3 如需再补）。
    private func accessoryBytes(for key: AccessoryKey) -> [UInt8]? {
        switch key {
        case .esc: return [0x1b]
        case .tab: return [0x09]
        case .tilde: return modifiedTextBytes("~")
        case .pipe: return modifiedTextBytes("|")
        case .slash: return modifiedTextBytes("/")
        case .dash: return modifiedTextBytes("-")
        case .f1: return [0x1b, 0x4f, 0x50]
        case .f2: return [0x1b, 0x4f, 0x51]
        case .f3: return [0x1b, 0x4f, 0x52]
        case .f4: return [0x1b, 0x4f, 0x53]
        case .f5: return [0x1b, 0x5b, 0x31, 0x35, 0x7e]
        case .f6: return [0x1b, 0x5b, 0x31, 0x37, 0x7e]
        case .f7: return [0x1b, 0x5b, 0x31, 0x38, 0x7e]
        case .f8: return [0x1b, 0x5b, 0x31, 0x39, 0x7e]
        case .f9: return [0x1b, 0x5b, 0x32, 0x30, 0x7e]
        case .f10: return [0x1b, 0x5b, 0x32, 0x31, 0x7e]
        case .up: return arrowBytes(0x41)
        case .down: return arrowBytes(0x42)
        case .right: return arrowBytes(0x43)
        case .left: return arrowBytes(0x44)
        case .ctrl, .alt, .snippets, .hideKeyboard:
            return nil
        }
    }

    /// 文本键：Alt 加 ESC 前缀；Ctrl 对符号键无意义，直接忽略。
    private func modifiedTextBytes(_ text: String) -> [UInt8] {
        var bytes = [UInt8](text.utf8)
        if stickyAlt { bytes = [0x1b] + bytes }
        return bytes
    }

    /// 方向键：Ctrl → CSI 1;5 X；Alt → ESC + CSI X；两者都按 → ESC + CSI 1;5 X。
    private func arrowBytes(_ final: UInt8) -> [UInt8] {
        if stickyCtrl && stickyAlt {
            return [0x1b, 0x1b, 0x5b, 0x31, 0x3b, 0x35, final]
        } else if stickyCtrl {
            return [0x1b, 0x5b, 0x31, 0x3b, 0x35, final]
        } else if stickyAlt {
            return [0x1b, 0x1b, 0x5b, final]
        } else {
            return [0x1b, 0x5b, final]
        }
    }

    // MARK: TerminalViewDelegate

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        dataSource.resize(cols: newCols, rows: newRows)
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        liveTitle.wrappedValue = title
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        // v1 不用当前目录。
    }

    /// 核心输入路径：用户按键字节从这里出来，立即写进 SSH。
    /// 不缓冲、不合并、不延迟；回显靠服务端 echo。
    /// 注意：禁止在 delegate 回调内调 TerminalView.send，这里调的是 dataSource.send。
    /// U2 粘滞：软件键盘 / 硬件键盘的按键走这里，SwiftTerm 发完会自动清
    /// controlModifier / metaModifier；粘滞开着时这里立刻重新锁上，
    /// 下一个键继续带修饰，直到用户在扩展栏再点一下解锁。
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        // v4 镜像输入：同一份字节先发本会话，再同步发给选中的其他会话。
        sendWithMirror(Data(data))
        // v3：U29 回车时播报正在执行的命令；O7 按键算活动，刷新空闲计时。
        bridge.noteInputBytes(data)
        healthMonitor?.noteActivity()
        if stickyCtrl { source.controlModifier = true }
        if stickyAlt { source.metaModifier = true }
    }

    /// v4：发给本会话，并（镜像开着时）同步发给选中的其他会话。
    /// 轻量同步 send，不阻塞主线程（send 本身只是把字节写进通道，
    /// 不等回显；120Hz 规则：转发不做任何等待与合并）；
    /// 目标已断开（dataSource 为 nil）就跳过，不弹错；
    /// 排除自己（分屏时非活动格打字也不会回灌给自己）。
    private func sendWithMirror(_ data: Data) {
        dataSource.send(data)
        guard let store = sessionStore, store.mirrorEnabled else { return }
        for target in store.mirrorTargets where target.id != ownSessionID {
            target.dataSource?.send(data)
        }
    }

    func scrolled(source: TerminalView, position: Double) {
        // v1 不用滚动位置。
    }

    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        openIfHTTP(request.link)
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        openIfHTTP(link)
    }

    /// F7：只开 http/https，其他 scheme 一律拒绝。
    /// 隐式检测（SwiftTerm 的 terminal.linkMatch）给的链接原文可能带上
    /// 句尾标点、或裸 www. 开头：先把结尾标点剥掉（括号按配对剥），
    /// 再补 https://；带端口 / 路径 / 查询参数的链接原样保留。
    private func openIfHTTP(_ string: String) {
        var link = string.trimmingCharacters(in: .whitespacesAndNewlines)
        // 剥结尾标点：.,;:!? 直接剥；) ] } 只有不成对时才剥。
        while let last = link.last, ".,;:!?".contains(last) {
            link.removeLast()
        }
        while let last = link.last, last == ")" || last == "]" || last == "}" {
            let open: Character = last == ")" ? "(" : (last == "]" ? "[" : "{")
            if link.filter({ $0 == open }).count >= link.filter({ $0 == last }).count { break }
            link.removeLast()
        }
        while let last = link.last, last == "\"" || last == "'" {
            link.removeLast()
        }
        if link.hasPrefix("www.") {
            link = "https://" + link
        }
        guard let url = URL(string: link),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        UIApplication.shared.open(url)
    }

    func bell(source: TerminalView) {
        source.playDefaultBell()
    }

    func bell(source: TerminalView, style: BellStyle) {
        if style.playsSound {
            source.playDefaultBell()
        }
    }

    // MARK: OSC 52 剪贴板互通（默认关，设置里可开）
    //
    // 已核实（SwiftTerm main，TerminalViewDelegate.swift）：
    // clipboardCopy 在远端发 OSC 52 写剪贴板时调，clipboardRead 在远端
    // 发 OSC 52 查询读剪贴板时调。默认都关（第 3 轮审计 S-01/S-02）：
    // 远端静默读剪贴板可偷走密码/令牌（高危），写剪贴板也可能被利用来投毒；
    // 只有用户在设置里打开“允许远端读写剪贴板”才放行。Kitty 剪贴板
    // （OSC 5522）仍按 v1 走系统剪贴板 fallback，不另接。

    func clipboardCopy(source: TerminalView, content: Data) {
        guard settings.allowRemoteClipboard else { return }
        UIPasteboard.general.string = String(decoding: content, as: UTF8.self)
    }

    func clipboardRead(source: TerminalView) -> Data? {
        guard settings.allowRemoteClipboard else { return nil }
        return UIPasteboard.general.string?.data(using: .utf8)
    }

    // Kitty 剪贴板（OSC 5522）：v1 不提供该扩展服务，走系统剪贴板。
    // capabilities 为空 = 模式 5522 不可用；其余三项返回 nil/.unsupported
    // 即“用平台剪贴板”，与协议文档的 fallback 语义一致。
    func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities {
        []
    }

    func kittyClipboardAvailableMimeTypes(
        source: TerminalView,
        location: KittyClipboardLocation
    ) -> [String]? {
        nil
    }

    func kittyClipboardRead(
        source: TerminalView,
        location: KittyClipboardLocation,
        mimeType: String
    ) -> KittyClipboardReadResult? {
        nil
    }

    func kittyClipboardWrite(
        source: TerminalView,
        location: KittyClipboardLocation,
        content: KittyClipboardWriteContent
    ) -> KittyClipboardWriteResult {
        .unsupported
    }

    func kittyClipboardRequestPermission(
        source: TerminalView,
        request: KittyClipboardPermissionRequest
    ) -> KittyClipboardPermissionResult {
        .deny
    }

    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {
        // v1 不处理 iTerm2 内联图片。
    }

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
        // v1 不用逐行变化通知。
    }

    func programStatusChanged(source: TerminalView, records: [TerminalProgramStatus]) {
        // v1 不用 OSC 7501 程序状态。
    }

    /// U3：选区手势结束时把选区文字交给 SwiftUI，显示复制 / 搜索小条。
    /// 长按选词本身是 SwiftTerm 内置的（0.7s 长按出 UIMenuController，
    /// 含复制/粘贴/选词/全选；双击选词）；copyOnSelect 保持默认 off，
    /// 不自动写剪贴板，复制只在用户点的那一下发生。
    func selectionFinished(source: TerminalView) {
        if let text = source.getSelection(), !text.isEmpty {
            bridge.selectionText = text
        } else {
            bridge.selectionText = nil
        }
    }
}

// MARK: - v3：U5 长按路径预览（sheet 用盒子）

/// sheet(item:) 要 Identifiable 包装。
private struct PathPreviewBox: Identifiable {
    var path: String
    var id: String { path }
}

private struct URLPreviewBox: Identifiable {
    var urlString: String
    var id: String { urlString }
}

// MARK: - v3：U5 终端路径预览
//
//  文件内容从服务器上取：小文件（≤1MB）走 SFTP 下载到临时文件再预览；
//  超过 1MB 的文本/代码只预览前 100KB（exec `head -c 102400` 取，
//  并提示已截断）；超过 1MB 的图片/PDF 不下全文件，只提示并给下载入口。
//  预览分流：代码/文本/Markdown/JSON → 纯文本；图片 → 可缩放图片；
//  PDF → QuickLook；其它类型 → 提示下载。
//  注意：本机无 Swift 工具链，未编译过；SFTPClient.download 与
//  SSHConnectionManager.exec 的签名以各自文件为准已核对，v3 CI 编译时再核一次。

private struct TerminalPathPreviewView: View {
    let server: Server
    let remotePath: String

    @State private var isLoading = true
    @State private var loadError: String?
    @State private var plainText: String?
    @State private var image: UIImage?
    @State private var localURL: URL?
    @State private var isTruncated = false
    @State private var fileSize: Int64 = 0
    @State private var showShare = false
    @Environment(\.dismiss) private var dismiss

    /// 超过 1MB 只预览前 100KB。
    private static let previewLimit: Int64 = 1 * 1024 * 1024
    private static let truncatedPreviewBytes = 102_400

    private var ext: String { (remotePath as NSString).pathExtension.lowercased() }
    private var isImage: Bool { ["png", "jpg", "jpeg", "gif", "heic", "webp", "bmp", "tiff"].contains(ext) }
    private var isPDF: Bool { ext == "pdf" }
    private var isTextLike: Bool {
        ["txt", "log", "conf", "ini", "md", "markdown", "json",
         "swift", "py", "sh", "bash", "zsh", "js", "ts", "jsx", "tsx", "mjs",
         "c", "h", "cpp", "cc", "hpp", "css", "html", "xml", "yaml", "yml", "toml"].contains(ext)
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("正在从服务器取文件…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadError {
                    ContentUnavailableView(
                        "预览失败", systemImage: "exclamationmark.triangle",
                        description: Text(loadError)
                    )
                } else if isImage, let image {
                    ScrollView([.horizontal, .vertical]) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                    }
                } else if isPDF, let localURL {
                    QuickLookPreviewView(url: localURL)
                } else if let plainText {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if isTruncated {
                                Text("文件超过 1MB，只显示前 100KB。")
                                    .font(.caption)
                                    .foregroundStyle(Color.mistWarning)
                            }
                            Text(plainText)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                    }
                } else {
                    ContentUnavailableView(
                        "这种文件不能预览", systemImage: "doc",
                        description: Text("可以下载到手机后再用其他应用打开。")
                    )
                }
            }
            .navigationTitle((remotePath as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if let localURL {
                        Button {
                            showShare = true
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .sheet(isPresented: $showShare) {
                            ShareSheetView(activityItems: [localURL])
                        }
                    }
                }
            }
            .task { await load() }
            .onDisappear {
                if let localURL { try? FileManager.default.removeItem(at: localURL) }
            }
        }
    }

    private func load() async {
        do {
            // 先问大小：stat 失败（不存在/没权限）直接报预览失败。
            let escaped = TmuxService.shellEscape(remotePath)
            let (sizeOutput, sizeCode) = try await SSHConnectionManager.shared.exec(
                server: server, command: "stat -c %s -- \(escaped) 2>/dev/null || stat -f %z -- \(escaped) 2>/dev/null"
            )
            // (第 8 轮 L-07) 两个条件拆开报：sizeCode != 0 是“文件不存在或
            // 读不到”，解析失败（超大文件溢出 Int64、输出带多余空白/单位）
            // 是“无法读取文件大小”——以前共用一句文案，用户会去检查文件
            // 是否存在，实际问题是大小解析。
            guard sizeCode == 0 else {
                throw SFTPError.message("文件不存在或读不到：\(remotePath)")
            }
            guard let size = Int64(sizeOutput.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw SFTPError.message("无法读取文件大小：\(remotePath)")
            }
            fileSize = size
            if size > Self.previewLimit, isTextLike {
                // 超大文本：只取前 100KB（head -c），不下全文件。
                let (head, _) = try await SSHConnectionManager.shared.exec(
                    server: server, command: "head -c \(Self.truncatedPreviewBytes) -- \(escaped)"
                )
                plainText = head
                isTruncated = true
                isLoading = false
                return
            }
            if size > Self.previewLimit {
                // 超大图片/PDF：不预览，只提示（下载入口在下面 下载全文件时才用）。
                loadError = "文件超过 1MB（\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))，请用 SFTP 下载后查看。"
                isLoading = false
                return
            }
            // ≤1MB：SFTP 下载到临时文件再预览。
            let sftp = try await SSHConnectionManager.shared.openSFTP(server: server)
            defer { sftp.close() }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "-" + (remotePath as NSString).lastPathComponent)
            try await sftp.download(remotePath: remotePath, to: url)
            localURL = url
            if isImage {
                // 第 5 轮 U-10：读盘 + 解码放后台做，别在 .task（主 actor）上
                // 冻住整页；≤1MB 的图才到这里，文本分支的截断逻辑不受影响。
                let decoded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                    guard let data = try? Data(contentsOf: url) else { return nil }
                    return UIImage(data: data)
                }.value
                guard let uiImage = decoded else {
                    throw SFTPError.message("图片打不开，文件可能已损坏")
                }
                image = uiImage
            } else if isPDF {
                // PDF 由 QuickLook 直接读临时文件。
            } else if isTextLike {
                plainText = try String(contentsOf: url, encoding: .utf8)
            } else {
                // 不能预览的类型：留 localURL 供分享/下载，不报错。
            }
            isLoading = false
        } catch {
            isLoading = false
            loadError = error.localizedDescription
        }
    }
}

// MARK: - v3：QuickLook 预览（PDF 用）

/// QLPreviewController 包装：只预览单个本地文件。
/// 注意：UIViewControllerRepresentable 签名以 UIKit / QuickLook 为准，
/// v3 CI 编译时核对。
private struct QuickLookPreviewView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as QLPreviewItem
        }
    }
}

// MARK: - v3：网页预览（选区里的 http(s) 链接用）

/// SFSafariViewController 包装：在 App 内打开网页，不跳 Safari。
/// 注意：UIViewControllerRepresentable 签名以 UIKit / SafariServices 为准，
/// v3 CI 编译时核对。
private struct SafariPreviewView: UIViewControllerRepresentable {
    let urlString: String

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let url = URL(string: urlString) ?? URL(string: "https://example.com")!
        return SFSafariViewController(url: url)
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
