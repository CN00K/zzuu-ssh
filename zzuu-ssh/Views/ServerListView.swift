//  zzuu-ssh — 服务器列表（分组管理 + 连接入口）

import SwiftUI
import UniformTypeIdentifiers

/// 服务器列表页：NavigationStack 包分组列表。
/// 点行连接；行上“文件”按钮进 SFTP；左滑删除（二次确认）、左滑/长按编辑。
/// 分组是一等功能：header 带数量和管理入口（改名/删除分组），见 GroupManageSheet。
/// v2：顶部快连栏 + 搜索框 + 排序选择；分组可折叠、组头带在线数；
/// 行上收藏星、颜色点、国旗 + 归属地；左滑补齐复制与文件入口；
/// 更多菜单里做导入导出（明文 JSON / 加密备份）。
struct ServerListView: View {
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

    // 分组管理
    @State private var managingGroupName: String?
    @State private var showGroupManage = false

    /// 搜索 + 排序后的分组列表（组序：“未分组”在前，其余按名字排；
    /// 组内顺序按 sortOption，默认收藏优先）。
    /// 搜索为空时等于全部分组；搜不到时返回空数组，列表显示“没有匹配”。
    private var groupedList: [ServerGroup] {
        store.visibleGroups(searchText: searchText, sort: sortOption)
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
    @ViewBuilder
    private var headerSection: some View {
        QuickConnectBar(onConnect: quickConnect)
        // 快连成功后留的“是否保存”卡片：终端是滑出来的容器、列表不会
        // disappear，所以不用 alert / onAppear 赌时机——卡片一直钉在
        // 列表顶部，用户回到列表就看到，点了保存 / 忽略才消失。
        if let pending = store.pendingQuickConnectSave {
            quickConnectSaveCard(server: pending)
        }
        // (第 7 轮 L-02) 通知未授权时的告警以前只有设置页能看到；
        // 列表页顶部也展示一次（同款横条，点了“我知道了”清掉）。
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
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        searchSortBar
    }

    /// (第 21 轮) 从 body 抽出：VStack + 基础修饰器，body 根部类型推断超时。
    private var contentStyled: some View {
        VStack(spacing: 0) {
            headerSection
            listSection
        }
        .mistBackground()
        .navigationTitle("服务器")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                // v3 U8：列表 / 卡片墙切换（默认列表）。
                Button { isCardView.toggle() } label: {
                    Image(systemName: isCardView ? "list.bullet" : "rectangle.grid.2x2")
                }
                .accessibilityLabel(isCardView ? "切换到列表视图" : "切换到卡片视图")
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { showAdd = true } label: {
                    Image(systemName: "plus")
                }
                // (第 16 轮 N01) 纯图标按钮补 label，否则 VoiceOver 只能读出
                // SF Symbol 的系统名（“plus / ellipsis circle”），中文用户
                // 猜不出动作；以下同款三处与分组行一并补。
                .accessibilityLabel("添加服务器")
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button("导出备份（JSON）") { showExportNotice = true }
                    Button("导出加密备份") { showEncryptedPasswordPrompt = true }
                    Button("导入备份") { showImporter = true }
                    Button("从 SSH 配置导入") { showSSHConfigImport = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("导入与导出")
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                NavigationLink(destination: SettingsView()) {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("设置")
            }
        }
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
    private var listSection: some View {
        Group {
            if store.servers.isEmpty {
                emptyState
            } else if groupedList.isEmpty {
                noSearchResults
            } else if isCardView {
                // v3 U8：卡片墙（默认列表；切到卡片才显示，见 cardWall）。
                cardWall
            } else {
                // 标准 SwiftUI List：行按需渲染，不一次性全量构建。
                // 120Hz：不写任何自定义刷新/定时器，滚动走系统默认行为。
                List {
                    ForEach(groupedList) { group in
                        Section(header: groupHeader(
                            group: group.key,
                            count: group.servers.count,
                            onlineCount: group.servers.filter(\.lastKnownReachable).count
                        )) {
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
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        Button("删除", role: .destructive) {
                                            pendingDeleteServer = server
                                        }
                                        Button("详情") {
                                            detailServer = server
                                        }
                                        Button("编辑") {
                                            editingServer = server
                                        }
                                        Button("复制") {
                                            duplicate(server)
                                        }
                                        Button("文件") {
                                            sftpServer = server
                                            showSFTP = true
                                        }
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
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
            }
        }
    }

    // MARK: - v2：搜索 + 排序栏

    private var searchSortBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索名字 / 主机 / 分组", text: $searchText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
            .mistGlassCard()
            Menu {
                Picker("排序", selection: $sortOption) {
                    ForEach(ServerSortOption.allCases, id: \.self) { option in
                        Text(option.label).tag(option)
                    }
                }
            } label: {
                Label(sortOption.label, systemImage: "arrow.up.arrow.down")
                    .font(.subheadline)
                    .padding(8)
                    .mistGlassCard()
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    // MARK: - v3 U8：卡片墙（默认列表，切到卡片才显示）

    /// 卡片墙：每台一张 ServerCardView（实时 CPU/内存/磁盘 + 系统 logo +
    /// 国家旗，见 Views/ServerStatusView.swift）；点卡片进详情页，
    /// 点“连接”走同款 connect(to:)。卡片只在切到卡片墙时才轮询状态。
    private var cardWall: some View {
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 160), spacing: 12)],
                spacing: 12
            ) {
                ForEach(groupedList.flatMap(\.servers)) { server in
                    ServerCardView(
                        server: server,
                        onConnect: { connect(to: server) },
                        onOpenDetail: { detailServer = server }
                    )
                }
            }
            .padding()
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
            Button("忽略") {
                KeychainStore.shared.deleteSecrets(for: server.id)
                store.pendingQuickConnectSave = nil
                store.quickConnectCandidateID = nil
            }
            .buttonStyle(.bordered)
        }
        .padding(10)
        .mistGlassCard()
        .padding(.horizontal)
        .padding(.top, 8)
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
                .font(.headline)
            Text("点右上角 + 添加第一台服务器")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("添加服务器") { showAdd = true }
                .buttonStyle(.borderedProminent)
                .tint(.mistAccent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    /// 副标题：地址 · 系统版本（没检测过只显示地址）。
    private var addressSubtitle: String {
        if let distro = snapshot?.distroDisplayText {
            return "\(server.displayAddress) · \(distro)"
        }
        return server.displayAddress
    }

    var body: some View {
        HStack(spacing: 10) {
            // 系统图标徽章（42pt）：没检测过显示通用服务器图标，不空白；
            // 状态点做右下角标（绿=上次连通，灰=未知），不再贴卡片边缘被切。
            DistroIconView(snapshot: snapshot, size: 42)
                .overlay(alignment: .bottomTrailing) {
                    Circle()
                        .fill(server.lastKnownReachable ? Color.mistSuccess : Color.gray)
                        .frame(width: 10, height: 10)
                        .overlay(Circle().stroke(Color.primary.opacity(0.15), lineWidth: 0.5))
                        .offset(x: 2, y: 2)
                        .accessibilityLabel(server.lastKnownReachable ? "上次连通" : "未知")
                }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(server.displayTitle)
                        .font(.headline)
                        .lineLimit(1)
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
                            .foregroundStyle(server.isFavorite ? Color.yellow : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(server.isFavorite ? "取消收藏" : "收藏")
                }
                Text(addressSubtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                // 归属地行：国家 地区 城市（国旗在行右侧）；无归属地不显示。
                if let location = server.location, !location.isEmpty {
                    Text(location)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let lastConnectedAt = server.lastConnectedAt {
                    Text("上次连接 \(Self.relativeFormatter.localizedString(for: lastConnectedAt, relativeTo: Date()))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if isConnecting {
                ProgressView()
                    // 第 5 轮 U-26：行内转圈补 label（旁边没有文字说明）。
                    .accessibilityLabel("正在连接")
            }

            if let flag = server.flagEmoji {
                Text(flag)
                    .accessibilityLabel("服务器归属地")
            }

            Button(action: onOpenSFTP) {
                Image(systemName: "folder")
                    .foregroundStyle(Color.mistAccent)
                    .padding(8)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("文件")
        }
        .padding(.vertical, 4)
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
        case .blue: return Color.mistAccent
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

