//  zzuu-ssh — 服务器列表（分组管理 + 连接入口）

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 服务器列表页：NavigationStack 包分组列表。
/// 点行连接；行上“文件”按钮进 SFTP；左滑删除（二次确认）、左滑/长按编辑。
/// 分组是一等功能：header 带数量和管理入口（改名/删除分组），见 GroupManageSheet。
/// v2：顶部快连栏 + 搜索框 + 排序选择；分组可折叠、组头带在线数；
/// 行上收藏星、颜色点、国旗 + 归属地；左滑补齐复制与文件入口；
/// 更多菜单里做导入导出（明文 JSON / 加密备份）。
struct ServerListView: View {
    /// 是否为当前 Tab（第 5 轮 H1）：ContentView 传 selectedTab == 0。
    /// 切到本地终端 Tab 后列表仍挂载，被遮盖时停仪表盘/卡片轮询。
    var isActiveTab: Bool = true

    @Environment(ServerStore.self) private var store
    @Environment(TerminalSessionStore.self) private var sessionStore
    /// 第 3 轮审计 S-03：锁着时不消费深链（不打开详情页），解锁后再消费。
    @Environment(BiometricLock.self) private var lock

    @State private var showAdd = false
    @State private var editingServer: Server?
    @State private var pendingDeleteServer: Server?
    @State private var sftpServer: Server?
    @State private var showSFTP = false

    // v4 F13：小组件深链（zzuu-ssh://server/<id>）的中转状态。
    @State private var deepLink = DeepLinkStore.shared
    /// (第 7 轮 L-02) 列表页顶部展示 App 内告警横条（通知未授权时）。
    @Bindable private var alerts = StatusAlertService.shared

    // v2：搜索 + 排序 + 分组折叠
    @State private var searchText = ""
    @State private var sortOption: ServerSortOption = .favoriteFirst
    @State private var collapsedGroups = Set<String>()

    // v2：导入导出
    @State private var showExportNotice = false
    @State private var exportDocument: ServerBackupDocument?
    @State private var showExporter = false
    @State private var showEncryptedPasswordPrompt = false
    @State private var backupPassword = ""
    @State private var encryptedDocument: EncryptedBackupDocument?
    @State private var showEncryptedExporter = false
    @State private var showImporter = false
    // v4：从 SSH 配置导入（只加入口，解析/展示在 SSHConfigImportView 里）。
    @State private var showSSHConfigImport = false
    @State private var pendingImportData: Data?
    @State private var showImportPasswordPrompt = false
    @State private var importPassword = ""
    @State private var backupMessage: String?
    @State private var duplicatedServerName: String?

    @State private var connectingServerIDs: Set<UUID> = []

    // v3：详情页入口 + U8 卡片墙切换（默认列表视图，选择会记住）。
    @State private var detailServer: Server?
    @AppStorage("zzuu-ssh.serverList.isCardView") private var isCardView = false

    // 主机指纹 / 错误
    @State private var pendingHostKey: (server: Server, host: String, port: Int, fingerprint: String, keyString: String)?
    @State private var pendingMismatch: (server: Server, host: String, port: Int, oldFingerprint: String, newFingerprint: String, newKeyString: String)?
    @State private var errorMessage: String?
    /// 数据库恢复/内存库警告：ServerStore 启动时磁盘库打不开、已重建
    /// （storeRecoveryHappened）或被迫退到内存库（isInMemoryStore）时弹一次，
    /// 告诉用户之前加的服务器为什么没了；内存库时每次出现都弹。
    @State private var showStoreHealthAlert = false

    // 与预览图对齐的快捷入口：密钥页、片段选择器（片段点选复制命令，
    // 列表页没有终端可发，复制后回终端粘贴；终端内片段仍是直接发送）。
    @State private var showKeys = false
    @State private var showSnippetPicker = false
    @State private var snippetStore = SnippetStore()
    @State private var copiedSnippetName: String?

    // 分组管理
    @State private var managingGroupName: String?
    @State private var showGroupManage = false

    /// 搜索 + 排序后的分组列表（组序：“未分组”在前，其余按名字排；
    /// 组内顺序按 sortOption，默认收藏优先）。
    /// 搜索为空时等于全部分组；搜不到时返回空数组，列表显示“没有匹配”。
    private var groupedList: [ServerGroup] {
        store.visibleGroups(searchText: searchText, sort: sortOption)
    }

    /// 标题副标题 / 「我的服务器」胶囊用的在线数（上次连通口径，与行状态点一致）。
    private var onlineCount: Int {
        store.servers.filter(\.lastKnownReachable).count
    }

    /// 仪表盘显示哪台：最近连接的一台优先，没连过任何一台时用
    /// 收藏优先排序的第一台。只轮询这一台（见 DashboardSectionView）。
    private var dashboardServer: Server? {
        let recent = store.servers
            .filter { $0.lastConnectedAt != nil }
            .max { ($0.lastConnectedAt ?? .distantPast) < ($1.lastConnectedAt ?? .distantPast) }
        if let recent { return recent }
        return store.visibleGroups(searchText: "", sort: .favoriteFirst)
            .first?.servers.first
    }

    /// 置顶大卡显示哪台：收藏的第一台优先，没有收藏用最近连接的一台；
    /// 都没有就不显示大卡（不编造置顶数据）。
    private var pinnedServer: (server: Server, isFavorite: Bool)? {
        if let favorite = store.servers.filter(\.isFavorite)
            .max(by: { ($0.lastConnectedAt ?? .distantPast) < ($1.lastConnectedAt ?? .distantPast) }) {
            return (favorite, true)
        }
        if let recent = store.servers.filter({ $0.lastConnectedAt != nil })
            .max(by: { ($0.lastConnectedAt ?? .distantPast) < ($1.lastConnectedAt ?? .distantPast) }) {
            return (recent, false)
        }
        return nil
    }

    /// 列表是否真正可见（第 5 轮 H1）：终端容器覆盖层（offset 滑上，
    /// 列表不卸载）、生物锁覆盖、详情页 push、切走 Tab 时都算被遮盖，
    /// 仪表盘与卡片墙据此停轮询，不在看不见时每 3/10 秒 exec。
    private var isPollingActive: Bool {
        isActiveTab
            && !sessionStore.isContainerPresented
            && (!lock.isEnabled || lock.isUnlocked)
            && detailServer == nil
    }

    var body: some View {
        NavigationStack {
            contentAlerts
            .alert("加密备份口令", isPresented: $showEncryptedPasswordPrompt) {
                SecureField("口令", text: $backupPassword)
                Button("导出") { Task { await startEncryptedExport() } }
                    // (第 14 轮 N01) 口令至少 4 位：以前只拒空口令，1 位口令也能导出，
                    // 离线暴力破解是瞬时的（PBKDF2 只拖时间）。只拦导出侧：导入要兼容
                    // 以前导出的短口令备份，encrypt 本体也不动。
                    .disabled(backupPassword.count < 4)
                Button("取消", role: .cancel) { backupPassword = "" }
            } message: {
                Text("备份用这个口令加密，导入时要输同一个口令。口令丢了就打不开备份。口令至少 4 位。")
            }
            .alert("输入备份口令", isPresented: $showImportPasswordPrompt) {
                SecureField("口令", text: $importPassword)
                Button("导入") { Task { await applyEncryptedImport() } }
                    .disabled(importPassword.isEmpty)
                Button("取消", role: .cancel) {
                    importPassword = ""
                    pendingImportData = nil
                }
            } message: {
                Text("这个加密备份需要口令才能打开。口令不对会提示，请重新输入。")
            }
            .alert("备份", isPresented: backupAlertBinding) {
                Button("好", role: .cancel) { backupMessage = nil }
            } message: {
                Text(backupMessage ?? "")
            }
            .alert("已复制", isPresented: duplicatedAlertBinding) {
                Button("好", role: .cancel) { duplicatedServerName = nil }
            } message: {
                Text("已复制为“\(duplicatedServerName ?? "")”。密码/私钥没有跟着复制，连接前请先编辑补填密码。")
            }
            .fileExporter(
                isPresented: $showExporter,
                document: exportDocument ?? ServerBackupDocument(data: Data()),
                contentType: .json,
                defaultFilename: ServerImportExport.defaultExportFileName()
            ) { _ in }
            .fileExporter(
                isPresented: $showEncryptedExporter,
                document: encryptedDocument ?? EncryptedBackupDocument(data: Data()),
                contentType: EncryptedBackupDocument.readableContentTypes.first ?? .data,
                defaultFilename: ServerImportExport.defaultEncryptedFileName()
            ) { _ in }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.json] + EncryptedBackupDocument.readableContentTypes,
                allowsMultipleSelection: false
            ) { result in
                handleImportURLs(result)
            }
        }
    }

    /// (第 21 轮) 从 body 抽出：顶部横条区，body 根部类型推断超时。
    /// (第 22 轮) 多语句体需显式 @ViewBuilder：自定义 some View 属性不像
    /// body 那样隐式带 @ViewBuilder，4 条顶层语句推不出返回类型。
    /// 纸感页头：编辑式页眉 + 衬线大标题 + 在线副标题 + 置顶大卡，
    /// 「快速连接」小节（5 个扁平描边圆入口 + 快连输入纸卡），
    /// 整行宽搜索栏，「我的服务器」小节头。列表模式下整块是 List
    /// 的第一行随列表滚动，卡片墙模式下在 ScrollView 顶部。
    @ViewBuilder
    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            PaperMasthead(label: "ZZUU-SSH / SERVERS", number: "01")
            titleRow
            if let pinned = pinnedServer {
                pinnedCard(server: pinned.server, isFavorite: pinned.isFavorite)
            }
            quickConnectSection
            // 快连成功后留的“是否保存”卡片：终端是滑出来的容器、列表不会
            // disappear，所以不用 alert / onAppear 赌时机——卡片一直钉在
            // 列表顶部，用户回到列表就看到，点了保存 / 忽略才消失。
            if let pending = store.pendingQuickConnectSave {
                quickConnectSaveCard(server: pending)
            }
            // (第 7 轮 L-02) 通知未授权时的告警以前只有设置页能看到；
            // 列表页顶部也展示一次（同款横条，点了“知道了”清掉）。
            if let inAppAlert = alerts.latestInAppAlert {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.mistWarning)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(inAppAlert.summary)
                            .font(.subheadline)
                        Text("通知未授权，这条只在 App 内提示，未推送到系统通知。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("知道了") {
                        alerts.dismissInAppAlert()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            searchSortBar
            myServersHeader
        }
    }

    /// 预览图标题行：衬线「服务器」大标题 + 「N 台在线 · SSH」副标题，
    /// 右上角圆形 … 菜单（添加在快速连接第一个入口）。
    private var titleRow: some View {
        HStack(alignment: .lastTextBaseline, spacing: 12) {
            Text("服务器")
                .font(.paperSerif(44, weight: .bold))
                .foregroundStyle(Color.mistPrimaryText)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(onlineCount) 台在线 · SSH")
                    .font(.paperSerif(16, weight: .regular))
                    .foregroundStyle(Color.mistPrimaryText)
                Rectangle()
                    .fill(Color.mistHairline)
                    .frame(width: 72, height: 0.5)
            }
            Spacer()
            // 预览图右上角圆形 …：收纳全部功能（卡片墙/设置/导入导出）。
            Menu {
                moreMenuItems
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color.mistPrimaryText)
                    .frame(width: 44, height: 44)
                    .background(Color.cardBackground, in: Circle())
                    .overlay(Circle().strokeBorder(Color.mistHairline, lineWidth: 0.5))
            }
            .accessibilityLabel("全部功能")
        }
    }

    /// 置顶大卡（预览图 ZZ 大卡）：只用真实收藏/最近服务器，
    /// 点箭头圆钮直接连接这台；没有收藏也没有最近连接时不显示。
    private func pinnedCard(server: Server, isFavorite: Bool) -> some View {
        HStack(spacing: 16) {
            Text("ZZ")
                .font(.system(size: 52, weight: .bold, design: .serif))
                .italic()
                .foregroundStyle(Color.mistPrimaryText)
                .overlay(alignment: .bottomTrailing) {
                    Circle()
                        .fill(Color.mistAccent)
                        .frame(width: 10, height: 10)
                        .offset(x: 12, y: -4)
                }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.mistPaperRedOrange)
                        .frame(width: 6, height: 6)
                    Text(isFavorite ? "置顶 — PINNED" : "最近 — RECENT")
                        .font(.paperMonoLabel(10))
                        .tracking(2)
                        .foregroundStyle(Color.mistSecondaryText)
                }
                Text(server.displayTitle)
                    .font(.paperSerif(26))
                    .foregroundStyle(Color.mistPrimaryText)
                    .lineLimit(1)
                Text("\(server.username)@\(server.displayAddress)")
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(Color.mistSecondaryText)
                    .lineLimit(1)
                Rectangle()
                    .fill(Color.mistHairline)
                    .frame(width: 96, height: 0.5)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 8) {
                Text("FEATURED\nSERVER\n— 001")
                    .font(.paperMonoLabel(9))
                    .tracking(1)
                    .foregroundStyle(Color.mistSecondaryText)
                    .multilineTextAlignment(.trailing)
                Button { connect(to: server) } label: {
                    Image(systemName: "arrow.up.right")
                        .font(.body.weight(.medium))
                        .foregroundStyle(Color.mistPrimaryText)
                        .frame(width: 44, height: 44)
                        .overlay(Circle().strokeBorder(Color.mistHairline, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("连接 \(server.displayTitle)")
            }
        }
        .padding(18)
        .mistGlassCard()
    }

    /// 预览图「快速连接」小节：编辑式小节头 + 5 个扁平描边圆入口，
    /// 下方快连输入行单独一张纸卡（QuickConnectBar）。
    private var quickConnectSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            PaperSectionHeader(english: "QUICK CONNECT", chinese: "快速连接") {
                EmptyView()
            }
            // 五个扁平描边圆入口（预览图），不套卡片。
            HStack(alignment: .top, spacing: 0) {
                Button { showAdd = true } label: {
                    QuickEntryLabel(title: "新建连接", systemImage: "plus", highlighted: true)
                }
                .buttonStyle(.plain)
                // 最近连接：切排序为最近连接（不直接连，避免误触就建连；
                // 排完最近一台就在列表最上面，点行即连）。
                Button { sortOption = .recent } label: {
                    QuickEntryLabel(title: "最近连接", systemImage: "clock.arrow.circlepath")
                }
                .buttonStyle(.plain)
                // 密钥：按钮 + navigationDestination，不用 NavigationLink，
                // 免得 List 行里自动挂一个 disclosure chevron 破坏版式。
                Button { showKeys = true } label: {
                    QuickEntryLabel(title: "密钥", systemImage: "key")
                }
                .buttonStyle(.plain)
                Button { showSnippetPicker = true } label: {
                    QuickEntryLabel(title: "片段", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                .buttonStyle(.plain)
                Menu {
                    moreMenuItems
                } label: {
                    QuickEntryLabel(title: "更多", systemImage: "ellipsis")
                }
                .accessibilityLabel("更多功能")
            }
            // 快连输入行单独一张纸卡（功能不变）。
            QuickConnectBar(onConnect: quickConnect)
                .padding(14)
                .mistGlassCard()
        }
    }

    /// 原工具栏四图标的功能收纳处（「全部」与「更多」共用）：
    /// 卡片墙切换、设置、导入导出四项，一个不丢。
    @ViewBuilder
    private var moreMenuItems: some View {
        Button(isCardView ? "切换到列表视图" : "切换到卡片视图") {
            isCardView.toggle()
        }
        NavigationLink(destination: SettingsView()) {
            Text("设置")
        }
        Divider()
        Button("导出备份（JSON）") { showExportNotice = true }
        Button("导出加密备份") { showEncryptedPasswordPrompt = true }
        Button("导入备份") { showImporter = true }
        Button("从 SSH 配置导入") { showSSHConfigImport = true }
    }

    /// 预览图「我的服务器」小节头 + 右侧「● N 在线」胶囊。
    private var myServersHeader: some View {
        PaperSectionHeader(english: "MY SERVERS", chinese: "我的服务器") {
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(onlineCount > 0 ? Color.mistSuccess : Color.mistSecondaryText)
                        .frame(width: 7, height: 7)
                    Text("\(onlineCount) 在线")
                        .font(.caption)
                        .foregroundStyle(Color.mistPrimaryText)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.mistAccent.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.mistAccent.opacity(0.45), lineWidth: 0.5))
                Menu {
                    moreMenuItems
                } label: {
                    HStack(spacing: 2) {
                        Text("全部")
                        Image(systemName: "arrow.right")
                            .font(.caption)
                            .foregroundStyle(Color.mistPaperRedOrange)
                    }
                    .font(.subheadline)
                    .foregroundStyle(Color.mistPrimaryText)
                }
                .accessibilityLabel("全部功能")
            }
        }
    }

    /// 与预览图对齐：隐藏系统导航栏，标题/添加/全部功能都在页头里
    /// （原工具栏四图标功能收进「全部 / 更多」菜单，一个不丢）；
    /// 列表模式单 List 滚动（页头是第一行），卡片墙模式 ScrollView。
    private var contentStyled: some View {
        Group {
            if isCardView {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        headerSection
                        if store.servers.isEmpty {
                            emptyState
                        } else if groupedList.isEmpty {
                            noSearchResults
                        } else {
                            cardWall
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }
            } else {
                listSection
            }
        }
        .mistBackground()
        .toolbar(.hidden, for: .navigationBar)
        // 终端容器不在导航里推：它在 ContentView 里常驻挂载、滑出来显示。
        // 导航 push 的话返回列表时会卸载容器，TerminalPageView 的 onDisappear
        // 会关掉全部会话的数据源——所以这里不留 navigationDestination(showTerminal)。
    }

    /// (第 21 轮) 修饰器链拆分：导航 + 监听。
    private var contentLinked: some View {
        contentStyled
        .navigationDestination(isPresented: $showSFTP) {
            if let server = sftpServer {
                SFTPBrowserView(server: server)
            } else {
                EmptyView()
            }
        }
        // v3：详情页入口（行左滑“详情”/长按菜单“服务器详情”进）。
        .navigationDestination(item: $detailServer) { server in
            ServerDetailView(server: server)
        }
        // 快捷入口「密钥」（按钮触发，免 List 行 disclosure chevron）。
        .navigationDestination(isPresented: $showKeys) {
            KeyManagementView()
        }
        // v4 F13：小组件深链——点进来打开对应服务器的详情页；
        // App 冷启动时深链可能比视图先到，onAppear 再消费一次。
        // 第 3 轮审计 S-03：锁着时不消费（consumeDeepLink 里守着，
        // 不清 pendingServerID），解锁后这里再消费一次。
        .onChange(of: deepLink.pendingServerID) { _, id in
            consumeDeepLink(id)
        }
        // (第 7 轮 M-03) 消费小组件“连接”的失败/指纹中转位：失败弹
        // errorMessage，未知主机/指纹变化进现有的 F18 确认框。
        // onAppear 里也各调一次，防冷启动时中转比视图先到。
        .onChange(of: deepLink.pendingConnectError) { _, message in
            consumeConnectError(message)
        }
        .onChange(of: deepLink.pendingHostKeyRequest) { _, request in
            consumeHostKeyRequest(request)
        }
        .onChange(of: deepLink.pendingMismatchRequest) { _, request in
            consumeMismatchRequest(request)
        }
        .onChange(of: lock.isUnlocked) { _, unlocked in
            if unlocked {
                consumePendingDeepLinkRequests()
            }
        }
        .onAppear {
            consumePendingDeepLinkRequests()
            // 数据库恢复提示：磁盘库打不开时 ServerStore 已挪走旧库重建
            // （或极端情况退到内存库），之前加的服务器已不在新库里；
            // 弹一次告诉用户，避免空列表被当成“没加过”。
            if store.storeRecoveryHappened || store.isInMemoryStore {
                showStoreHealthAlert = true
            }
        }
    }

    /// (第 21 轮) 修饰器链拆分：sheet。
    private var contentSheets: some View {
        contentLinked
        .sheet(isPresented: $showAdd) {
            AddServerView(server: nil)
        }
        // 快捷入口「片段」：列表页没有终端可发送，点选复制命令，
        // 回终端粘贴执行（终端内的片段选择器仍是直接发送，不受影响）。
        .sheet(isPresented: $showSnippetPicker) {
            SnippetPickerView(
                store: snippetStore,
                onSelect: { snippet in
                    UIPasteboard.general.string = snippet.command
                    showSnippetPicker = false
                    copiedSnippetName = snippet.name
                },
                onClose: { showSnippetPicker = false }
            )
        }
        // v4：从 SSH 配置导入（文件选择或粘贴文本，见 SSHConfigImportView）。
        .sheet(isPresented: $showSSHConfigImport) {
            SSHConfigImportView()
        }
        .sheet(item: $editingServer) { server in
            AddServerView(server: server)
        }
        .sheet(isPresented: $showGroupManage) {
            if let name = managingGroupName {
                GroupManageSheet(
                    groupName: name,
                    count: groupedList.first(where: { $0.key == name })?.servers.count ?? 0,
                    onRename: { renameGroup(name, to: $0) },
                    onDelete: { deleteGroup(name) }
                )
            }
        }
    }

    /// (第 21 轮) 修饰器链拆分：前 5 个 alert。
    private var contentAlerts: some View {
        contentSheets
        .alert("删除服务器", isPresented: deleteServerAlertBinding) {
            Button("删除", role: .destructive) {
                if let server = pendingDeleteServer {
                    // ServerStore.delete 同时清 Keychain 与 host key。
                    store.delete(server)
                }
                pendingDeleteServer = nil
            }
            Button("取消", role: .cancel) { pendingDeleteServer = nil }
        } message: {
            if let server = pendingDeleteServer {
                Text("确定删除“\(server.displayTitle)”吗？保存的密码/密钥和主机指纹会一并清除，此操作不可恢复。")
            }
        }
        .alert("主机指纹确认", isPresented: hostKeyAlertBinding) {
            Button("信任") {
                if let pending = pendingHostKey {
                    // (第 8 轮 M-04) 用失败时拍的 host/port 快照存 key，
                    // 不用 pending.server 的当前值：确认框开着时服务器
                    // 可能在另一入口被改了地址。
                    HostKeyStore.shared.save(
                        key: pending.keyString,
                        forHost: pending.host,
                        port: pending.port
                    )
                    pendingHostKey = nil
                    connect(to: pending.server)
                }
            }
            Button("取消", role: .cancel) { pendingHostKey = nil }
        } message: {
            if let pending = pendingHostKey {
                Text("首次连接该主机，请核对指纹：\n\(pending.fingerprint)")
            }
        }
        .alert("主机密钥已变化", isPresented: mismatchAlertBinding) {
            Button("仍信任并更新") {
                if let pending = pendingMismatch {
                    // 用户已在弹窗里对照过旧/新指纹：一步把新 key 存下再重连。
                    // 不再先删旧 key 再走 unknownHostKey 二次确认。
                    // (第 8 轮 M-04) 用失败时拍的 host/port 快照（同上）。
                    HostKeyStore.shared.save(
                        key: pending.newKeyString,
                        forHost: pending.host,
                        port: pending.port
                    )
                    pendingMismatch = nil
                    connect(to: pending.server)
                }
            }
            Button("取消", role: .cancel) { pendingMismatch = nil }
        } message: {
            if let pending = pendingMismatch {
                Text("“\(pending.server.displayTitle)”的主机密钥变了（可能是中间人，也可能是服务器重装）。\n旧指纹：\(pending.oldFingerprint)\n新指纹：\(pending.newFingerprint)")
            }
        }
        .alert("连接失败", isPresented: connectErrorAlertBinding) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        // MARK: v2：导入导出
        .alert("导出备份", isPresented: $showExportNotice) {
            Button("继续导出") { startPlainExport() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("导出包含全部服务器、分组、颜色标签和收藏。不含密码和私钥，恢复后需要重新输入。")
        }
        .alert("已复制片段", isPresented: copiedSnippetAlertBinding) {
            Button("好", role: .cancel) { copiedSnippetName = nil }
        } message: {
            Text("“\(copiedSnippetName ?? "")”的命令已复制，进终端粘贴即可执行。")
        }
        // 数据库健康警告：磁盘库打不开已重建 / 被迫退到内存库。
        // 内存库那支不清除标记（条件还在，每次进列表都该再提示）。
        .alert("服务器数据库", isPresented: $showStoreHealthAlert) {
            Button("知道了", role: .cancel) {
                store.storeRecoveryHappened = false
            }
        } message: {
            if store.isInMemoryStore {
                Text("本地服务器数据库暂时打不开，现在列表只保存在内存里；不过每次改动都会写一份备份，下次打开会自动恢复，不用重新添加。重装 App 可以彻底修好。")
            } else {
                Text("本地服务器数据库损坏打不开，已新建一个空数据库。之前添加的服务器需要重新添加，之后添加的会正常保存。")
            }
        }
    }

    /// (第 20 轮) 从 body 抽出：列表/空态区，body 根部类型推断超时。
    /// 列表模式：单 List 滚动——页头第一行、分组行、服务器卡行、
    /// 仪表盘行依次排下，与预览图一页到底的版式一致（以前页头固定在
    /// List 外、一台服务器下方大片空白）。左滑/长按/分组折叠照旧，
    /// 左滑按钮逐个显式 tint（深色浅鼠尾草全局 tint 会让左滑浅底白字）。
    private var listSection: some View {
        List {
            headerSection
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 6, trailing: 16))

            if store.servers.isEmpty {
                emptyState
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 40, leading: 16, bottom: 16, trailing: 16))
            } else if groupedList.isEmpty {
                noSearchResults
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 40, leading: 16, bottom: 16, trailing: 16))
            } else {
                ForEach(groupedList) { group in
                    groupHeader(
                        group: group.key,
                        count: group.servers.count,
                        onlineCount: group.servers.filter(\.lastKnownReachable).count
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 2, trailing: 16))

                    if !collapsedGroups.contains(group.key) {
                        ForEach(group.servers) { server in
                            ServerRowView(
                                server: server,
                                isConnecting: connectingServerIDs.contains(server.id),
                                onConnect: { connect(to: server) },
                                onOpenSFTP: {
                                    sftpServer = server
                                    showSFTP = true
                                }
                            )
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                // 深色全局 tint 是浅鼠尾草，左滑默认拿 tint 当底、
                                // 白字当前景看不清：逐个显式配色，
                                // 删除红底、其余深墨绿底（mistSwipeBackground）。
                                Button("删除", role: .destructive) {
                                    pendingDeleteServer = server
                                }
                                .tint(Color.mistDestructiveBackground)
                                Button("详情") {
                                    detailServer = server
                                }
                                .tint(Color.mistSwipeBackground)
                                Button("编辑") {
                                    editingServer = server
                                }
                                .tint(Color.mistSwipeBackground)
                                Button("复制") {
                                    duplicate(server)
                                }
                                .tint(Color.mistSwipeBackground)
                                Button("文件") {
                                    sftpServer = server
                                    showSFTP = true
                                }
                                .tint(Color.mistSwipeBackground)
                            }
                            .contextMenu {
                                Button("服务器详情") { detailServer = server }
                                Button("编辑") { editingServer = server }
                                Button(server.isFavorite ? "取消收藏" : "收藏") {
                                    store.toggleFavorite(server)
                                }
                                Button("复制") { duplicate(server) }
                                Button("连接") { connect(to: server) }
                                Button("删除", role: .destructive) {
                                    pendingDeleteServer = server
                                }
                            }
                        }
                    }
                }

                // 预览图服务器卡下方的状态仪表盘：只轮询一台
                // （dashboardServer），搜索时隐藏免得与结果混在一起。
                if searchText.isEmpty, let dashboard = dashboardServer {
                    DashboardSectionView(server: dashboard, isActive: isPollingActive)
                        .id(dashboard.id)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 24, trailing: 16))
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    // MARK: - 搜索栏（整行宽 + 右侧内嵌排序筛选，预览图样式）

    private var searchSortBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            // 占位文案照实写实际能搜的字段（名字/主机/分组），
            // 预览图写的是“服务器、IP 或标签”，标签并不参与搜索，不冒充。
            TextField("搜索名字 / 主机 / 分组", text: $searchText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
            // 排序收进搜索栏右侧的筛选图标（原“收藏优先”胶囊位置），
            // 功能不变，当前排序在无障碍标签和菜单勾选里可见。
            Menu {
                Picker("排序", selection: $sortOption) {
                    ForEach(ServerSortOption.allCases, id: \.self) { option in
                        Text(option.label).tag(option)
                    }
                }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .foregroundStyle(Color.mistPrimaryText)
            }
            .accessibilityLabel("排序：\(sortOption.label)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .mistGlassCard()
    }

    // MARK: - v3 U8：卡片墙（默认列表，切到卡片才显示）

    /// 卡片墙网格（外层 ScrollView 与页头在 contentStyled 里）：
    /// 每台一张 ServerCardView，点卡片进详情、点“连接”走 connect(to:)。
    private var cardWall: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 160), spacing: 12)],
            spacing: 12
        ) {
            ForEach(groupedList.flatMap(\.servers)) { server in
                ServerCardView(
                    server: server,
                    isActive: isPollingActive,
                    onConnect: { connect(to: server) },
                    onOpenDetail: { detailServer = server }
                )
            }
        }
    }

    // MARK: - v2：快连成功后“是否保存”卡片

    private func quickConnectSaveCard(server: Server) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color.mistSuccess)
            Text("已连上 \(server.displayAddress)，保存到列表吗？")
                .font(.subheadline)
                .lineLimit(2)
            Spacer()
            Button("保存") {
                store.pendingQuickConnectSave = nil
                store.quickConnectCandidateID = nil
                store.add(server)
            }
            .buttonStyle(.borderedProminent)
            .tint(.mistAccent)
            .foregroundStyle(Color.mistOnAccent)
            Button("忽略") {
                KeychainStore.shared.deleteSecrets(for: server.id)
                store.pendingQuickConnectSave = nil
                store.quickConnectCandidateID = nil
            }
            .buttonStyle(.bordered)
        }
        .padding(10)
        .mistGlassCard()
    }

    // MARK: - v2：快连 / 复制

    /// 快连栏点“连接”：建临时服务器（不入库）、密码先写 Keychain（按临时 id，
    /// 引擎连接时才读得到），登记快连后调会话工人的 connect(to:)。
    /// 连接成功时 touchConnected 会把这台服务器记到 pendingQuickConnectSave，
    /// 列表顶部出现“是否保存”卡片；失败则 pending 为空，临时密码在下次
    /// 快连点“连接”时清掉（见本函数开头）。
    private func quickConnect(_ target: QuickConnectTarget, password: String?) {
        if store.pendingQuickConnectSave == nil,
           let staleID = store.quickConnectCandidateID {
            KeychainStore.shared.deleteSecrets(for: staleID)
        }
        let server = Server(
            name: target.host,
            host: target.host,
            port: target.port,
            username: target.username,
            group: "",
            authMethod: .password
        )
        if let password, !password.isEmpty {
            // 第 3 轮审计 S-04：临时密码写 Keychain 失败就别连了——
            // 连上去引擎也读不到密码，只会报 noCredentials。直接报错。
            do {
                try KeychainStore.shared.savePassword(password, for: server.id)
            } catch {
                errorMessage = "密码保存失败：\(error.localizedDescription)"
                return
            }
        }
        store.registerQuickConnect(server)
        connect(to: server)
    }

    private func duplicate(_ server: Server) {
        let copy = store.duplicate(server)
        duplicatedServerName = copy.displayTitle
    }

    // MARK: - v2：导入导出

    private func startPlainExport() {
        do {
            let data = try ServerImportExport.exportData(servers: store.servers)
            exportDocument = ServerBackupDocument(data: data)
            showExporter = true
        } catch {
            backupMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    private func startEncryptedExport() async {
        // (第 16 轮 N04) PBKDF2 21 万轮在主线程跑约几百毫秒，点导出后 UI 会顿
        // 一拍；只有加/解密放后台线程做（U-08 同款：await Task.detached 的
        // .value，做完回主线程再写状态）。exportData 仍在主线程（它读 @Model
        // 字段，跨线程读是 C-06 那类违规）。encrypt 本体一字不动（纯函数，
        // R14-N01 的口令口径依赖它不动）。
        let plain: Data
        do {
            plain = try ServerImportExport.exportData(servers: store.servers)
        } catch {
            backupPassword = ""
            backupMessage = "加密导出失败：\(error.localizedDescription)"
            return
        }
        let password = backupPassword
        do {
            let encrypted = try await Task.detached(priority: .userInitiated) {
                try EncryptedBackupService.encrypt(plaintext: plain, password: password)
            }.value
            // 加密结果回来再置 document、弹 exporter——不要先弹空文件的 exporter 再补数据。
            encryptedDocument = EncryptedBackupDocument(data: encrypted)
            backupPassword = ""
            showEncryptedExporter = true
        } catch {
            backupPassword = ""
            backupMessage = "加密导出失败：\(error.localizedDescription)"
        }
    }

    private func handleImportURLs(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            backupMessage = "导入失败：\(error.localizedDescription)"
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            // (第 12 轮 R12-N09) 先查大小再读：正常备份只有几 KB 到几十 KB，
            // 超过 10MB 的“备份”直接拒掉，不整份进内存、不跑 PBKDF2。
            // 查不到大小时走下面的读文件路径（读不到再报原错误）。
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
               size > 10 * 1024 * 1024 {
                backupMessage = "导入失败：备份文件过大（超过 10MB），请确认选的是 zzuu-ssh 导出的备份文件。"
                return
            }
            guard let data = try? Data(contentsOf: url) else {
                backupMessage = "导入失败：读不到这个文件。"
                return
            }
            if url.pathExtension.lowercased() == "zzuussh" {
                pendingImportData = data
                importPassword = ""
                showImportPasswordPrompt = true
            } else {
                applyImportData(data)
            }
        }
    }

    private func applyImportData(_ data: Data) {
        do {
            let parsed = try ServerImportExport.parseImport(data: data)
            let result = store.importDTOs(parsed.servers)
            var message = "导入完成：新增 \(result.imported) 条，跳过 \(result.skipped) 条重复。"
            if parsed.skippedMalformed > 0 {
                message += "另有 \(parsed.skippedMalformed) 条损坏，已跳过。"
            }
            backupMessage = message
        } catch {
            backupMessage = "导入失败：\(error.localizedDescription)"
        }
    }

    private func applyEncryptedImport() async {
        guard let data = pendingImportData else { return }
        pendingImportData = nil
        // (第 16 轮 N04) 解密放后台线程做（同 startEncryptedExport 的道理）；
        // 口令清零与失败提示仍在主线程。data 是 Data（值类型），进 detached
        // 安全；decrypt 本体一字不动。导入侧 Data(contentsOf:) 的读盘仍留在
        // handleImportURLs 里同步跑：读盘在 security-scoped 的 defer 作用域
        // 内、且 ≤10MB 只有几毫秒，挪走要动 scoped 访问的生命周期，不值得。
        let password = importPassword
        do {
            let plain = try await Task.detached(priority: .userInitiated) {
                try EncryptedBackupService.decrypt(data: data, password: password)
            }.value
            importPassword = ""
            applyImportData(plain)
        } catch {
            importPassword = ""
            // 口令不对时这里就是“口令不对，请重新输入。”，不崩。
            backupMessage = error.localizedDescription
        }
    }

    // MARK: - 分组 header：折叠 + 名字 + 数量 + 在线数 + 管理入口

    private func groupHeader(group: String, count: Int, onlineCount: Int) -> some View {
        HStack(spacing: 6) {
            Button {
                if collapsedGroups.contains(group) {
                    collapsedGroups.remove(group)
                } else {
                    collapsedGroups.insert(group)
                }
            } label: {
                Image(systemName: collapsedGroups.contains(group) ? "chevron.right" : "chevron.down")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(collapsedGroups.contains(group) ? "展开分组" : "折叠分组")
            Text(group.isEmpty ? "未分组" : group)
                .font(.paperSerif(16))
                .foregroundStyle(Color.mistPrimaryText)
            Text("\(count) 台 · 在线 \(onlineCount)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                managingGroupName = group
                showGroupManage = true
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("管理分组")
            .buttonStyle(.plain)
        }
    }

    // MARK: - 空状态

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "server.rack")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("还没有服务器")
                .font(.paperSerif(22))
            Text("点右上角 + 添加第一台服务器")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("添加服务器") { showAdd = true }
                .buttonStyle(.borderedProminent)
                .tint(.mistAccent)
                .foregroundStyle(Color.mistOnAccent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    /// 搜索有词但没命中任何服务器时显示。
    private var noSearchResults: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("没有匹配“\(searchText)”的服务器")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("清除搜索") { searchText = "" }
                .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    // MARK: - 连接

    // v4 F13：消费小组件深链（找不到服务器时静默丢弃，不弹错）。
    // 第 3 轮审计 S-03：锁着时不消费、不清 pendingServerID，等解锁后
    // onChange(of: lock.isUnlocked) 再消费，避免深链绕过生物锁。
    private func consumeDeepLink(_ id: UUID?) {
        guard let id else { return }
        // 锁着时保留，等解锁后再消费。
        guard lock.isUnlocked || !lock.isEnabled else { return }
        // (第 7 轮 L-01) 已解锁但服务器不存在：清掉脏值，否则每次
        // onAppear / 解锁都会再试一次（无害但无意义）。
        guard let server = store.servers.first(where: { $0.id == id }) else {
            deepLink.pendingServerID = nil
            return
        }
        deepLink.pendingServerID = nil
        // (第 18 轮 N01) 终端容器开着时先收起来再推详情页，否则详情页
        // 推在全屏不透明的容器下面，用户看不到（容器是常驻挂载、只改
        // offset/opacity，收起来不触发任何一页的 onDisappear，会话不受影响）。
        // pendingConnectServerID 那条路本来就是要弹容器，不要收。
        sessionStore.isContainerPresented = false
        detailServer = server
    }

    /// (第 7 轮 M-03) 消费小组件“连接”的失败文案：进列表已有的 errorMessage 弹框。
    /// (第 8 轮 M-03) 锁着时不消费、不清中转位，等解锁后 onChange(of: lock.isUnlocked)
    /// 再消费（同 consumeDeepLink 的守卫）；以前三个消费函数都没有锁分支，
    /// 确认框状态会直接 armed 在 LockView 下面。
    /// 已有提示在显示时不覆盖：两条拼成一条，别让后到的深链文案顶掉列表页
    /// 正在显示的连接失败提示（多弹框同时只能显示一个的收敛是 U-11 的重构范围，
    /// 这里只保证文案不丢）。
    private func consumeConnectError(_ message: String?) {
        guard let message else { return }
        guard lock.isUnlocked || !lock.isEnabled else { return }
        deepLink.pendingConnectError = nil
        if let existing = errorMessage {
            errorMessage = existing + "\n" + message
        } else {
            errorMessage = message
        }
    }

    /// (第 7 轮 M-03) 消费小组件“连接”的未知主机请求：进现有的 F18 确认框。
    /// 服务器已被删时只清中转位，不弹框。
    /// (第 8 轮 M-03) 补锁分支（同上）；(第 8 轮 M-04) host/port 用中转里
    /// 失败时拍的快照，不用消费时重查的当前值。
    /// (第 19 轮) 从 body 抽出：onChange(of: lock.isUnlocked) 与 onAppear
    /// 里重复的 4 个消费调用，缓解类型推断超时。
    /// (第 8 轮 M-03) 锁着时暂存的连接失败/指纹请求，解锁后在这里补消费——
    /// 以前只补消费了 pendingServerID，三个中转位锁着时被消费函数直接吃掉，
    /// 确认框会 armed 在 LockView 下面。
    private func consumePendingDeepLinkRequests() {
        consumeDeepLink(deepLink.pendingServerID)
        consumeConnectError(deepLink.pendingConnectError)
        consumeHostKeyRequest(deepLink.pendingHostKeyRequest)
        consumeMismatchRequest(deepLink.pendingMismatchRequest)
    }

    /// (第 18 轮) 内联 Binding 抽出：body 类型推断超时，6 处同款一次全抽。
    private var deleteServerAlertBinding: Binding<Bool> {
        Binding(get: { pendingDeleteServer != nil }, set: { if !$0 { pendingDeleteServer = nil } })
    }

    private var hostKeyAlertBinding: Binding<Bool> {
        Binding(get: { pendingHostKey != nil }, set: { if !$0 { pendingHostKey = nil } })
    }

    private var mismatchAlertBinding: Binding<Bool> {
        Binding(get: { pendingMismatch != nil }, set: { if !$0 { pendingMismatch = nil } })
    }

    private var connectErrorAlertBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
    }

    private var backupAlertBinding: Binding<Bool> {
        Binding(get: { backupMessage != nil }, set: { if !$0 { backupMessage = nil } })
    }

    private var copiedSnippetAlertBinding: Binding<Bool> {
        Binding(get: { copiedSnippetName != nil }, set: { if !$0 { copiedSnippetName = nil } })
    }

    private var duplicatedAlertBinding: Binding<Bool> {
        Binding(get: { duplicatedServerName != nil }, set: { if !$0 { duplicatedServerName = nil } })
    }

    private func consumeHostKeyRequest(_ request: HostKeyRequest?) {
        guard let request else { return }
        guard lock.isUnlocked || !lock.isEnabled else { return }
        deepLink.pendingHostKeyRequest = nil
        guard let server = store.servers.first(where: { $0.id == request.serverID }) else { return }
        pendingHostKey = (server, request.host, request.port, request.fingerprint, request.keyString)
    }

    /// (第 7 轮 M-03) 消费小组件“连接”的指纹变化请求：进现有的 F18 警告框。
    /// 旧指纹从 Keychain 里读出来给用户对照（同 connect(to:) 的做法）。
    /// (第 8 轮 M-03) 补锁分支；(第 8 轮 M-04) host/port 用快照，旧指纹的
    /// 查找也用快照地址——指纹变了的那台主机就是快照地址上的那台。
    private func consumeMismatchRequest(_ request: HostKeyRequest?) {
        guard let request else { return }
        guard lock.isUnlocked || !lock.isEnabled else { return }
        deepLink.pendingMismatchRequest = nil
        guard let server = store.servers.first(where: { $0.id == request.serverID }) else { return }
        let oldFingerprint = HostKeyStore.shared.knownFingerprint(
            forHost: request.host, port: request.port) ?? "未知"
        pendingMismatch = (server, request.host, request.port, oldFingerprint, request.fingerprint, request.keyString)
    }

    private func connect(to server: Server) {
        // 第 4 轮审计 C-17：守卫按服务器 id（集合），不是全局单值。
        // 以前连 A 时点 B 会被静默忽略；现在 A、B 各连各的互不拦，
        // 同一台重复点才拦（store 内还有一层按 id 的去重）。
        guard !connectingServerIDs.contains(server.id) else { return }
        connectingServerIDs.insert(server.id)
        Task {
            defer { connectingServerIDs.remove(server.id) }
            do {
                // 多会话：store 内去重（同一台已有 tab 就切过去，不重复建连），
                // 失败时把错抛回这里，照原来的中文提示 / host key 流程处理。
                try await sessionStore.open(server: server)
                store.touchConnected(server: server)
                // 容器在 ContentView 里常驻挂载，这里只把它滑出来。
                sessionStore.isContainerPresented = true
            } catch let error as SSHConnectionError {
                switch error {
                case .unknownHostKey(let fingerprint, let keyString):
                    // 首次见主机：不是连通失败，不标 unreachable，等用户确认指纹。
                    // (第 8 轮 M-04) host/port 在这里就拍快照：pendingHostKey
                    // 里存的是 @Model 引用，确认框开着时服务器被改了地址，
                    // 事后读 pending.server.host 会读到新地址；保存时必须用
                    // 失败当时的值。
                    pendingHostKey = (server, server.host, server.port, fingerprint, keyString)
                case .hostKeyMismatch(let fingerprint, let keyString):
                    // 变了就拒绝连接（引擎已拒），这里只弹警告；
                    // 旧指纹从 Keychain 里读出来给用户对照。
                    let oldFingerprint = HostKeyStore.shared.knownFingerprint(
                        forHost: server.host, port: server.port) ?? "未知"
                    pendingMismatch = (server, server.host, server.port, oldFingerprint, fingerprint, keyString)
                default:
                    // (第 7 轮 R7-X1) SSHConnectionError 有 9 个 case，
                    // 只列 2 个、无 default 的 switch 编不过（App target
                    // 从未被编过，第 10 步只 typecheck 三个 ish 文件）。
                    // 其他 SSH 错误与通用 catch 同款处理：算本次连不通。
                    store.markUnreachable(server: server)
                    errorMessage = error.localizedDescription
                }
            } catch {
                // 其他失败都算本次连不通：状态点跟着变灰。
                store.markUnreachable(server: server)
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - 分组管理：改名 / 删除（删分组只把组内服务器回“未分组”，不删服务器）

    private func renameGroup(_ old: String, to new: String) {
        let name = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !old.isEmpty, !name.isEmpty, name != old else { return }
        for server in store.servers where server.group == old {
            server.group = name
            store.update(server: server)
        }
    }

    private func deleteGroup(_ group: String) {
        guard !group.isEmpty else { return }
        for server in store.servers where server.group == group {
            server.group = ""
            store.update(server: server)
        }
    }
}

// MARK: - 服务器行

/// 一行只负责展示 + 点按；v2 加了收藏星、颜色点、国旗 + 归属地。
/// 归属地查询在行出现时触发（.task），解析 / DNS / 联网全在后台线程，
/// 查到后在主线程写回 Server；无归属地时不显示、不占位。
struct ServerRowView: View {
    @Environment(ServerStore.self) private var store

    let server: Server
    let isConnecting: Bool
    let onConnect: () -> Void
    let onOpenSFTP: () -> Void

    /// 环境快照缓存（系统图标/版本用）；没检测过为 nil，行上显示通用图标。
    private var snapshot: EnvironmentSnapshot? {
        EnvironmentSnapshot.decode(json: server.environmentSnapshotJSON)
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    /// 状态行：在线点后接系统版本 · 归属地 · 上次连接（预览图
    /// “在线 · 系统 · 时长”一行；没有延迟/在线时长数据，不编造）。
    private var statusLineText: String {
        var parts: [String] = [server.lastKnownReachable ? "在线" : "状态未知"]
        if let distro = snapshot?.distroDisplayText {
            parts.append(distro)
        }
        if let flag = server.flagEmoji, let location = server.location, !location.isEmpty {
            parts.append("\(flag) \(location)")
        } else if let location = server.location, !location.isEmpty {
            parts.append(location)
        }
        if let lastConnectedAt = server.lastConnectedAt {
            parts.append("上次连接 \(Self.relativeFormatter.localizedString(for: lastConnectedAt, relativeTo: Date()))")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 14) {
            // 预览图左侧系统徽章（56pt）+ 发丝描边环；
            // 状态点做右下角标，不贴卡片边缘。
            DistroIconView(snapshot: snapshot, size: 56)
                .overlay(Circle().strokeBorder(Color.mistHairline, lineWidth: 0.5))
                .overlay(alignment: .bottomTrailing) {
                    Circle()
                        .fill(server.lastKnownReachable ? Color.mistSuccess : Color.mistSecondaryText)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color.primary.opacity(0.15), lineWidth: 0.5))
                        .offset(x: 2, y: 2)
                        .accessibilityLabel(server.lastKnownReachable ? "上次连通" : "未知")
                }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(server.displayTitle)
                        .font(.paperSerif(20))
                        .lineLimit(1)
                    // 分组标签胶囊（预览图名称旁的“生产”；未分组不显示）。
                    if !server.group.isEmpty {
                        Text(server.group)
                            .font(.caption2)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.mistMutedBackground, in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.mistHairline, lineWidth: 0.5))
                            .lineLimit(1)
                    }
                    // 颜色标签点（无标签时不占位）。
                    if ServerColorTag.from(server.colorTag) != .none {
                        Circle()
                            .fill(Color.colorTag(ServerColorTag.from(server.colorTag)))
                            .frame(width: 8, height: 8)
                            .accessibilityLabel("颜色标签：\(ServerColorTag.from(server.colorTag).label)")
                    }
                    // 收藏星：点一下切换收藏；收藏的默认排在组内最上面。
                    Button {
                        store.toggleFavorite(server)
                    } label: {
                        Image(systemName: server.isFavorite ? "star.fill" : "star")
                            .font(.caption)
                            // (第 9 轮 L01) 收藏星用 mistWarning 自适应色，
                            // 不用 Color.yellow（纸底上过亮/对比失衡）。
                            .foregroundStyle(server.isFavorite ? Color.mistWarning : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(server.isFavorite ? "取消收藏" : "收藏")
                }
                // 预览图第二行：终端图标 + root@地址:端口。
                HStack(spacing: 5) {
                    Image(systemName: "terminal")
                        .font(.caption)
                    Text("\(server.username)@\(server.displayAddress)")
                        .font(.system(.subheadline, design: .monospaced))
                        .lineLimit(1)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                // 预览图第三行：绿点 + 在线 · 系统 · 归属地 · 上次连接。
                HStack(spacing: 5) {
                    Circle()
                        .fill(server.lastKnownReachable ? Color.mistSuccess : Color.mistSecondaryText)
                        .frame(width: 7, height: 7)
                    Text(statusLineText)
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if isConnecting {
                ProgressView()
                    // 第 5 轮 U-26：行内转圈补 label（旁边没有文字说明）。
                    .accessibilityLabel("正在连接")
            }

            // 预览图右侧：文件夹按钮 + 描边圆 chevron。
            Button(action: onOpenSFTP) {
                Image(systemName: "folder")
                    .foregroundStyle(Color.mistPrimaryText)
                    .frame(width: 40, height: 40)
                    .background(Color.mistMutedBackground,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.mistHairline, lineWidth: 0.5)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("文件")

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.mistPrimaryText)
                .frame(width: 34, height: 34)
                .overlay(Circle().strokeBorder(Color.mistHairline, lineWidth: 0.5))
        }
        .padding(14)
        .contentShape(Rectangle())
        .onTapGesture(perform: onConnect)
        .mistGlassCard()
        .task {
            // 行出现时才查归属地；缓存 30 天内不重复查，同一台同时只查一次
            // （GeoIPService 内部处理）；解析 / DNS / 联网都在后台线程。
            switch await GeoIPService.shared.lookupIfStale(
                host: server.host,
                serverID: server.id,
                location: server.location,
                countryCode: server.countryCode,
                locationUpdatedAt: server.locationUpdatedAt
            ) {
            case .upToDate:
                break
            case .found(let result):
                await MainActor.run {
                    store.updateLocation(server, location: result.displayString, countryCode: result.countryCode)
                }
            case .notFound:
                await MainActor.run {
                    store.markLocationAttempt(server)
                }
            case .transientFailure:
                // (第 8 轮 L-09) 限流/断网是暂时的失败，不记尝试时间：
                // 记了就 30 天不再试，一次 transient 限流封存一个月。
                // 下次行出现时再试一次。
                break
            }
        }
    }
}

// MARK: - 颜色标签配色（v2）

extension Color {
    /// 颜色标签对应的圆点颜色；.none 返回 clear（行上不画点）。
    static func colorTag(_ tag: ServerColorTag) -> Color {
        switch tag {
        case .none: return .clear
        case .red: return Color(hex: 0xD64545)
        case .orange: return Color(hex: 0xE08A2E)
        case .green: return Color(hex: 0x3E8E5A)
        case .blue: return Color(hex: 0x3E6B8E)
        case .purple: return Color(hex: 0x8B5FC7)
        }
    }
}

// MARK: - 分组管理表

struct GroupManageSheet: View {
    let groupName: String
    let count: Int
    let onRename: (String) -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var newName: String
    @State private var showDeleteConfirm = false

    init(groupName: String, count: Int, onRename: @escaping (String) -> Void, onDelete: @escaping () -> Void) {
        self.groupName = groupName
        self.count = count
        self.onRename = onRename
        self.onDelete = onDelete
        _newName = State(initialValue: groupName)
    }

    var body: some View {
        NavigationStack {
            Form {
                if groupName.isEmpty {
                    Section {
                        Text("“未分组”不能改名或删除，组内服务器改分组后会自动离开这里。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Section("分组名称") {
                        TextField("分组名称", text: $newName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    Section {
                        Text("组内共 \(count) 台服务器。改名后组内服务器自动跟随新分组。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Section {
                        Button("删除分组", role: .destructive) {
                            showDeleteConfirm = true
                        }
                    } footer: {
                        Text("删除分组不会删除服务器，组内服务器会回到“未分组”。")
                    }
                }
            }
            .navigationTitle(groupName.isEmpty ? "未分组" : "管理分组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onRename(newName)
                        dismiss()
                    }
                    .disabled(groupName.isEmpty || newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert("删除分组", isPresented: $showDeleteConfirm) {
                Button("删除分组", role: .destructive) {
                    onDelete()
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("“\(groupName)”内的 \(count) 台服务器将回到“未分组”，服务器本身不会被删除。")
            }
        }
    }
}


// MARK: - 快捷入口标签（预览图圆形图标 + 下方文字）

/// 「快速连接」的一个快捷入口：56pt 扁平描边圆 + 下方小字。
/// highlighted 的那个（新建连接）右上角带红橙小点，与预览图一致。
struct QuickEntryLabel: View {
    let title: String
    let systemImage: String
    var highlighted: Bool = false

    var body: some View {
        VStack(spacing: 7) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(Color.mistPrimaryText)
                .frame(width: 56, height: 56)
                .background(Color.cardBackground, in: Circle())
                .overlay(Circle().strokeBorder(Color.mistHairline, lineWidth: 0.5))
                .overlay(alignment: .topTrailing) {
                    // 预览图「新建连接」圆右上角的红橙小点。
                    if highlighted {
                        Circle()
                            .fill(Color.mistPaperRedOrange)
                            .frame(width: 10, height: 10)
                            .offset(x: -2, y: 2)
                    }
                }
            Text(title)
                .font(.caption)
                .foregroundStyle(Color.mistPrimaryText)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

// MARK: - 仪表盘（预览图服务器卡下方的状态卡片）

/// 列表页仪表盘：只轮询一台（调用方选好的 dashboardServer），
/// 3 秒一采让折线动起来（与详情页同节奏）；离开页面/切后台停轮询，
/// 照 ServerCardView 的模式。告警判断与小组件缓存与卡片墙同款，
/// 不另起轮询。换台时调用方用 .id(server.id) 重建本视图，
/// 旧服务随视图释放、轮询任务弱持有 self 会自己退出。
struct DashboardSectionView: View {
    let server: Server
    /// 列表是否可见（第 5 轮 H1）：被终端容器/锁屏/详情页/其他 Tab
    /// 遮盖时为 false，停轮询；恢复可见时重起。
    var isActive: Bool = true

    @State private var statusService = ServerStatusService()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 编辑式小节头（预览图 OVERVIEW / 系统概览 02）；
            // 多台时标明仪表盘是哪台的，不编造时间范围切换。
            HStack(alignment: .bottom, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("OVERVIEW")
                        .font(.paperMonoLabel(10))
                        .tracking(2)
                        .foregroundStyle(Color.mistSecondaryText)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("系统概览")
                            .font(.paperSerif(22))
                            .foregroundStyle(Color.mistPrimaryText)
                        Text("02")
                            .font(.paperMonoLabel(13))
                            .foregroundStyle(Color.mistPaperRedOrange)
                    }
                }
                Spacer()
                Text(server.displayTitle)
                    .font(.caption)
                    .foregroundStyle(Color.mistSecondaryText)
                    .lineLimit(1)
            }
            ServerStatusView(
                status: statusService.status,
                history: statusService.history,
                isLoading: statusService.isLoading,
                errorMessage: statusService.errorMessage
            )
        }
        .task {
            // 后台启动时不轮询，回前台由 onChange 补起（同 ServerCardView H-02）；
            // 被遮盖时也不起（H1），恢复可见由下面 onChange(isActive) 补起。
            if scenePhase == .active, isActive {
                statusService.startPolling(server: server, intervalSeconds: 3)
            }
        }
        .onChange(of: isActive) { _, active in
            // (第 5 轮 H1) 遮盖即停、露面即起；start/stop 幂等。
            if active {
                if scenePhase == .active {
                    statusService.startPolling(server: server, intervalSeconds: 3)
                }
            } else {
                statusService.stopPolling()
            }
        }
        .onChange(of: statusService.status) { _, newStatus in
            if let newStatus {
                StatusAlertService.shared.evaluate(server: server, status: newStatus)
                WidgetServerCache.record(WidgetServerSnapshot(
                    id: server.id, name: server.displayTitle,
                    host: server.host, port: server.port,
                    reachable: server.lastKnownReachable,
                    cpuPercent: newStatus.cpuPercent,
                    memoryPercent: newStatus.memoryPercent,
                    memoryUsedMB: newStatus.memoryUsedMB,
                    memoryTotalMB: newStatus.memoryTotalMB,
                    diskPercent: newStatus.diskPercentComputed,
                    diskUsedGB: newStatus.diskUsedGB,
                    diskTotalGB: newStatus.diskTotalGB,
                    updatedAt: newStatus.updatedAt))
            }
        }
        .onChange(of: statusService.errorMessage) { _, newError in
            if newError != nil {
                WidgetServerCache.recordOffline(serverID: server.id, name: server.displayTitle, host: server.host, port: server.port)
            }
        }
        .onDisappear {
            statusService.stopPolling()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                statusService.stopPolling()
            } else if phase == .active, isActive {
                // 回前台但仍被遮盖（容器/锁屏）时不起，等 isActive 变 true。
                statusService.startPolling(server: server, intervalSeconds: 3)
            }
        }
    }
}
