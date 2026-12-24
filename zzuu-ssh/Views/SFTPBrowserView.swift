//  zzuu-ssh — SFTP 文件浏览（v2：浏览是主体，传输是附带）
//
//  v1 行为全部保留：面包屑 + 目录进出 + 大小/时间列表是主体；
//  上传/下载/改名/删除是附带操作；点不能预览的文件仍走下载后弹分享单。
//  v2 新增：F3 传输队列（工具栏入口）、F2 内置文本编辑器、
//  文件预览（先预览，不能预览的才下载/分享）、U15 类型图标 + 列表/网格切换、
//  U16 排序筛选、U17 多选批量操作。
//  注意：本机无 Swift 工具链，未编译过；API 拿不准处已留注释，v3 CI 编译时核对。

import SwiftUI
import UniformTypeIdentifiers

// MARK: - 排序 / 显示方式

enum SFTPSortOption: String, CaseIterable {
    case name = "名称"
    case size = "大小"
    case date = "时间"
    case type = "类型"
}

enum SFTPDisplayMode {
    case list
    case grid
}

/// 新建种类：空文件 / 文件夹（标题直接用作新建确认框的标题）。
enum CreateKind: String {
    case file = "新建文件"
    case directory = "新建文件夹"
}

struct SFTPBrowserView: View {
    let server: Server

    /// 直传目标选择用：列出除当前服务器外的全部服务器。
    @Environment(ServerStore.self) private var serverStore

    @State private var sftp: SFTPClient?
    @State private var currentPath: String = "/"
    @State private var entries: [SFTPEntry] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    /// 底栏磁盘用量（当前目录所在文件系统）：df 失败或没回来时为 nil，底栏不显示。
    @State private var diskUsedGB: Double?
    @State private var diskTotalGB: Double?
    /// (第 12 轮 R12-N11) 落盘失败时留下的临时文件（第 10 轮 N-05 特意不删，
    /// 但原来没有任何找回入口，文件实际上还是丢了）：记下来给错误屏里的
    /// “重试移到 Documents”按钮用；移成功或重新加载时清掉。
    @State private var failedMove: (tempURL: URL, fileName: String)?

    // (第 8 轮 M-04) host/port 是 openAndLoad 失败时拍的快照（同 ServerListView
    // 的做法）：确认框开着时服务器可能在另一入口被改了地址，保存时必须用
    // 失败当时的值，不能用 server 的当前值。
    @State private var pendingHostKey: (host: String, port: Int, fingerprint: String, keyString: String)?
    @State private var pendingMismatch: (host: String, port: Int, oldFingerprint: String, newFingerprint: String, newKeyString: String)?
    @State private var showUploadImporter = false
    @State private var shareItem: ShareItem?
    @State private var renamingEntry: SFTPEntry?
    @State private var renameText = ""
    @State private var deletingEntry: SFTPEntry?
    /// 修改权限：长按菜单进权限表；只改低 12 位权限位，setuid/setgid/sticky 原样保留。
    @State private var permissionEntry: SFTPEntry?
    @State private var showPermissionsSheet = false
    @State private var creatingKind: CreateKind?
    @State private var createName = ""
    @State private var uploadError: String?
    /// (审计) 轻提示（同名拦截/跳过文件夹等）：走 alert，不进 errorMessage——
    /// errorMessage 会把列表换成整屏“加载失败”，拦截类提示不该踢走用户。
    @State private var noticeMessage: String?
    /// (审计 H2) 上传同名待确认覆盖的队列：当前一个 + 后面排队的
    /// （拖入多个同名文件时逐个确认，不互相顶掉）。
    @State private var pendingUpload: PendingUpload?
    @State private var pendingUploadQueue: [PendingUpload] = []
    @State private var showUploadOverwriteConfirm = false

    // MARK: v2 状态

    /// 传输队列：本页持有唯一实例，队列页共用它；只放内存，不持久化。
    @State private var transferQueue = TransferQueue()
    /// “下载到本地”的轮询 Task（第 10 轮 N-05）：按队列任务 id 存，
    /// onDisappear 时取消；以前是无结构 Task，离页后继续轮询到任务
    /// 结束或 1 小时兜底。
    @State private var downloadPollTasks: [UUID: Task<Void, Never>] = [:]
    @State private var showQueue = false
    @State private var previewEntry: SFTPEntry?
    @State private var editEntry: SFTPEntry?
    @State private var searchText = ""
    @State private var sortOption: SFTPSortOption = .name
    /// 第 5 轮审计 U-04：排序结果缓存，只在 entries / searchText /
    /// sortOption 变化时重算——之前是计算属性，每次 body 求值都全量
    /// 过滤 + 排序，传输进度每 tick 都附带一次全目录重排。
    @State private var cachedFilteredSortedEntries: [SFTPEntry] = []
    @State private var displayMode: SFTPDisplayMode = .list
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<String> = []
    @State private var showMoveSheet = false
    @State private var showBatchDeleteConfirm = false
    /// 剪贴板：复制/剪切的条目 + 是剪切还是复制；只在内存里，不持久化。
    /// SFTP v3 没有服务端复制操作，复制是下载到临时目录再上传。
    @State private var clipboard: (entries: [SFTPEntry], isCut: Bool)?

    // MARK: v3 状态（U13 双窗格 / U14 拖拽 / 服务器间直传）

    /// U13：当前窗格（远程/本地），顶部切换。
    @State private var pane: SFTPPane = .remote
    /// 服务器间直传服务（自带一条 TransferQueue，两段进度都在它的队列页看）。
    @State private var serverTransfer = ServerTransferService()
    /// 待直传的文件（长按/右键菜单里选的）。
    @State private var transferEntry: SFTPEntry?
    /// 直传的目标服务器 + 目标目录（目标选择表里填）。
    @State private var transferTargetServer: Server?
    @State private var transferTargetPath = "/"
    @State private var showTransferTargetSheet = false
    @State private var showTransferConfirm = false
    @State private var showServerTransferQueue = false
    @State private var transferError: String?

    fileprivate static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter
    }()

    /// GB（Double）→ 字节数（Int64）：df 报出异常大值时 Int64(Double)
    /// 直接转会 trap，先夹到安全范围（9e18 < Int64.max）。
    fileprivate static func byteCount(fromGB gb: Double) -> Int64 {
        guard gb.isFinite else { return 0 }
        return Int64(min(max(gb * 1024 * 1024 * 1024, 0), 9_000_000_000_000_000_000))
    }

    fileprivate static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        // (第 12 轮 R12-N05) 固定格式加 en_US_POSIX（与 R11-N08 同款）：
        // 默认 locale 下非拉丁数字会进显示。
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    /// 相对时间（参考图样式）：取最大的两个单位，如“1个月6天”“25天9小时”
    /// “11小时12分钟”“2年5个月”；1 分钟内或时间在未来时为“刚刚”。
    /// 行上只给相对时间看个大概，精确日期在“修改权限”表里看绝对时间。
    fileprivate static func relativeTimeString(from date: Date, now: Date = Date()) -> String {
        guard date <= now else { return "刚刚" }
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date, to: now)
        let units: [(Int?, String)] = [
            (comps.year, "年"), (comps.month, "个月"), (comps.day, "天"),
            (comps.hour, "小时"), (comps.minute, "分钟"),
        ]
        let parts = units.compactMap { (value, label) -> String? in
            guard let value, value > 0 else { return nil }
            return "\(value)\(label)"
        }
        if parts.isEmpty { return "刚刚" }
        return parts.prefix(2).joined()
    }

    /// U16：先按搜索框过滤文件名，再按所选方式排序。
    /// 默认“名称”：文件夹在前、文件在后，各按名字排（v1 行为）。
    /// 第 5 轮 U-04：计算属性改成“算一次、缓存起来”，调用方只读
    /// filteredSortedEntries（缓存）；失效点在 body 的 onChange。
    private var filteredSortedEntries: [SFTPEntry] { cachedFilteredSortedEntries }

    private func computeFilteredSortedEntries() -> [SFTPEntry] {
        let filtered: [SFTPEntry]
        if searchText.isEmpty {
            filtered = entries
        } else {
            filtered = entries.filter {
                $0.name.localizedCaseInsensitiveContains(searchText)
            }
        }
        switch sortOption {
        case .name:
            return filtered.sorted { a, b in
                if a.isDirectory != b.isDirectory {
                    return a.isDirectory
                }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        case .size:
            return filtered.sorted { a, b in
                if a.isDirectory != b.isDirectory {
                    return a.isDirectory
                }
                return (a.size ?? 0) > (b.size ?? 0)
            }
        case .date:
            return filtered.sorted { a, b in
                if a.isDirectory != b.isDirectory {
                    return a.isDirectory
                }
                let ta = a.mtime ?? .distantPast
                let tb = b.mtime ?? .distantPast
                return ta > tb
            }
        case .type:
            return filtered.sorted { a, b in
                if a.isDirectory != b.isDirectory {
                    return a.isDirectory
                }
                let ka = SFTPFileKind.of(entry: a)
                let kb = SFTPFileKind.of(entry: b)
                if ka.sortRank != kb.sortRank {
                    return ka.sortRank < kb.sortRank
                }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }

    /// 面包屑段：每段（显示名，完整路径）。
    private var breadcrumbs: [(name: String, path: String)] {
        var result: [(name: String, path: String)] = [("/", "/")]
        let parts = currentPath.split(separator: "/").map(String.init)
        var prefix = ""
        for part in parts {
            prefix += "/" + part
            result.append((part, prefix))
        }
        return result
    }

    /// 当前目录下的子文件夹（移动目标选择用）。
    private var subdirectories: [SFTPEntry] {
        entries.filter { $0.isDirectory }
    }

    /// 选中的条目（按 path 对上 entries）。
    private var selectedEntries: [SFTPEntry] {
        entries.filter { selection.contains($0.path) }
    }

    private var isSelecting: Bool {
        editMode == .active
    }

    var body: some View {
        contentAlerts
        .alert("批量删除", isPresented: $showBatchDeleteConfirm) {
            Button("删除", role: .destructive) {
                deleteSelectedEntries()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("确定删除选中的 \(selection.count) 项吗？文件夹需为空才能删除。此操作不可恢复。")
        }
        .alert("主机指纹确认", isPresented: hostKeyAlertBinding) {
            Button("信任") {
                if let pending = pendingHostKey {
                    HostKeyStore.shared.save(
                        key: pending.keyString,
                        forHost: pending.host,
                        port: pending.port
                    )
                    pendingHostKey = nil
                    Task { await openAndLoad() }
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
                    HostKeyStore.shared.save(
                        key: pending.newKeyString,
                        forHost: pending.host,
                        port: pending.port
                    )
                    pendingMismatch = nil
                    Task { await openAndLoad() }
                }
            }
            Button("取消", role: .cancel) { pendingMismatch = nil }
        } message: {
            if let pending = pendingMismatch {
                Text("主机密钥变了（可能是中间人，也可能是服务器重装）。\n旧指纹：\(pending.oldFingerprint)\n新指纹：\(pending.newFingerprint)")
            }
        }
        .alert("上传失败", isPresented: uploadErrorBinding) {
            Button("好", role: .cancel) { uploadError = nil }
        } message: {
            Text(uploadError ?? "")
        }
        .alert("提示", isPresented: noticeBinding) {
            Button("好", role: .cancel) { noticeMessage = nil }
        } message: {
            Text(noticeMessage ?? "")
        }
        .alert("覆盖同名文件？", isPresented: $showUploadOverwriteConfirm) {
            Button("覆盖", role: .destructive) { confirmPendingUpload() }
            Button("取消", role: .cancel) { cancelPendingUpload() }
        } message: {
            Text("当前目录已有“\(pendingUpload?.remoteName ?? "")”，上传会覆盖它，此操作不可恢复。")
        }
    }

    /// (第 21 轮) 从 body 抽出：双窗格远程内容区，body 根部类型推断超时。
    private var paneContent: some View {
        Group {
            Group {
                if isLoading {
                    loadingState
                } else if let errorMessage {
                    errorState(message: errorMessage)
                } else if filteredSortedEntries.isEmpty {
                    // 搜不到时与空目录区分开：搜不到提示改关键词。
                    if searchText.isEmpty {
                        emptyState
                    } else {
                        noSearchResultState
                    }
                } else if displayMode == .list {
                    entryList
                } else {
                    entryGrid
                }
            }
            // U17：多选模式底部批量操作栏。
            if isSelecting {
                batchActionBar
            }
            // 剪贴板非空时底部剪贴板栏：粘贴到当前目录 / 清除。
            if clipboard != nil {
                clipboardBar
            }
        }
    }

    /// (第 21 轮) 从 body 抽出：VStack + 基础修饰器，body 根部类型推断超时。
    private var contentStyled: some View {
        VStack(spacing: 0) {
            // U13：本地窗格时不显示远程面包屑（路径是本地的，不是一回事）。
            if pane == .remote {
                breadcrumbBar
                Divider()
            }
            // (第 8 轮 L-13) 传输进行中时提示：队列与 SFTP 连接都在本页，
            // 离开页面会中断传输（onDisappear 关连接）。只提示，不拦离开——
            // SwiftUI 没有可靠的“离开前确认”拦截点；把队列提升到 App 级、
            // 随页面之外继续跑，是结构性改动，延期。
            if transferQueue.activeCount > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text("有 \(transferQueue.activeCount) 个传输进行中，离开本页会中断传输")
                        .font(.caption)
                }
                .foregroundStyle(Color.mistWarning)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.mistWarning.opacity(0.12))
            }
            // U13 双窗格：远程内容（原来的列表/网格/批量栏）原样包进来，不改 v2 逻辑。
            SFTPDualPaneView(pane: $pane, onUploadLocalFile: { url in
                uploadLocalFile(url)
            }) {
            paneContent
            } // SFTPDualPaneView 远程内容
            // 底栏磁盘用量（参考图样式）：当前目录所在文件系统的可用/已用/总共。
            // df 失败或没回来时不显示，不挡列表。
            if let used = diskUsedGB, let total = diskTotalGB, total > 0 {
                HStack(spacing: 8) {
                    diskRing(used: used, total: total)
                    Text("可用 \(Self.byteFormatter.string(fromByteCount: Self.byteCount(fromGB: total - used)))  已用 \(Self.byteFormatter.string(fromByteCount: Self.byteCount(fromGB: used)))  总共 \(Self.byteFormatter.string(fromByteCount: Self.byteCount(fromGB: total)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.primary.opacity(0.04))
            }
        }
        .mistBackground()
        .navigationTitle(server.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索文件名")
        // 上传完成（成功）后刷新目录：监听队列的已完成上传计数。
        // 注意：不要在 .task 里给队列塞闭包——闭包捕获的是旧 View 值，里面的 sftp 是 nil。
        .onChange(of: transferQueue.finishedUploadCount) { _, _ in
            Task { await loadCurrentDirectory() }
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                queueButton
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Picker("排序", selection: $sortOption) {
                        ForEach(SFTPSortOption.allCases, id: \.self) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    Picker("显示方式", selection: $displayMode) {
                        Text("列表").tag(SFTPDisplayMode.list)
                        Text("网格").tag(SFTPDisplayMode.grid)
                    }
                    Button(isSelecting ? "完成选择" : "选择") {
                        withAnimation {
                            editMode = isSelecting ? .inactive : .active
                            if !isSelecting {
                                selection.removeAll()
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                // (第 16 轮 N01) Menu 的 label 加在 Menu 本体上，不要加到里面的
                // 条目上——条目本来就有文字，再加 label 会重复读。
                .accessibilityLabel("排序与显示")
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button("新建文件") {
                        creatingKind = .file
                        createName = ""
                    }
                    Button("新建文件夹") {
                        creatingKind = .directory
                        createName = ""
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("新建")
                .disabled(sftp == nil)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { showUploadImporter = true } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("上传文件")
                .disabled(sftp == nil)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await loadCurrentDirectory() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新")
                .disabled(sftp == nil)
            }
        }
    }

    /// (第 21 轮) 修饰器链拆分：任务 + 监听 + 离页清理。
    private var contentTasks: some View {
        contentStyled
        .task {
            await openAndLoad()
        }
        // 第 5 轮 U-04：排序缓存的失效点——entries / 搜索词 / 排序方式
        // 变了才重算；传输进度变化只刷新队列条，不再附带全目录重排。
        .onChange(of: entries) { _, _ in
            cachedFilteredSortedEntries = computeFilteredSortedEntries()
        }
        .onChange(of: searchText) { _, _ in
            cachedFilteredSortedEntries = computeFilteredSortedEntries()
        }
        .onChange(of: sortOption) { _, _ in
            cachedFilteredSortedEntries = computeFilteredSortedEntries()
        }
        .onDisappear {
            handleDisappear()
        }
        .fileImporter(
            isPresented: $showUploadImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in handleImportResult(result) }
    }

    /// (第 21 轮) 修饰器链拆分：sheet。
    private var contentSheets: some View {
        contentTasks
        .sheet(isPresented: $showQueue) {
            TransferQueueView(queue: transferQueue)
        }
        // (第 12 轮 R12-X1) 分享单：以前 downloadAndShare 只写 shareItem，
        // 全仓没有任何一处呈现它，ActivityView 定义了却从未实例化——
        // 点“下载/分享”后文件默默下到 tmp，分享框根本不弹，分享是死的。
        // 补上这处 sheet；关掉后删临时文件（R12-N02 的分享残留同款）。
        .sheet(item: $shareItem) { item in
            ActivityView(url: item.url) {
                try? FileManager.default.removeItem(at: item.url)
            }
        }
        .sheet(isPresented: previewSheetBinding) {
            if let entry = previewEntry, let sftp {
                FilePreviewView(
                    sftp: sftp,
                    entry: entry,
                    onEdit: {
                        // 预览页已 dismiss，这里再打开编辑器。
                        editEntry = entry
                    },
                    onDownloadShare: {
                        downloadAndShare(entry)
                    }
                )
            }
        }
        .sheet(isPresented: editSheetBinding) {
            if let entry = editEntry, let sftp {
                SFTPTextEditorView(sftp: sftp, entry: entry) {
                    Task { await loadCurrentDirectory() }
                }
            }
        }
        .sheet(isPresented: $showMoveSheet) {
            moveTargetSheet
        }
        // v3：服务器间直传——目标选择表、直传队列页。
        .sheet(isPresented: $showTransferTargetSheet) {
            transferTargetSheet
        }
        .sheet(isPresented: $showServerTransferQueue) {
            TransferQueueView(queue: serverTransfer.queue)
        }
        // 修改权限（chmod）：长按菜单进权限表，保存后刷新当前目录。
        .sheet(isPresented: $showPermissionsSheet) {
            if let entry = permissionEntry {
                SFTPPermissionsSheet(entry: entry) { bits in
                    changePermissions(entry, to: bits)
                }
            }
        }
        // 直传失败：服务里的 lastError 变了就弹（onChange 在下面挂）。
        .onChange(of: serverTransfer.lastError) { _, newValue in
            if let newValue {
                transferError = newValue
            }
        }
    }

    /// (第 21 轮) 修饰器链拆分：前 4 个 alert。
    private var contentAlerts: some View {
        contentSheets
        .alert("确认直传", isPresented: $showTransferConfirm) {
            Button("开始传输") {
                startServerTransfer()
            }
            Button("取消", role: .cancel) {}
        } message: {
            if let entry = transferEntry, let target = transferTargetServer {
                Text("把“\(entry.name)”（\(sizeText(for: entry))）从 \(server.displayTitle) 传到 \(target.displayTitle) 的 \(transferTargetPath)。手机当中转：先下载到临时文件再上传，传完自动清理。\(isLargeFile(entry) ? "\n文件较大（超过 10 MB），传输期间请保持本页打开。" : "")")
            }
        }
        .alert("直传失败", isPresented: transferErrorBinding) {
            Button("好", role: .cancel) { transferError = nil }
        } message: {
            Text(transferError ?? "")
        }
        .alert("改名", isPresented: renamingBinding) {
            TextField("新名称", text: $renameText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("改名") {
                if let entry = renamingEntry {
                    renameEntry(entry, to: renameText)
                }
                renamingEntry = nil
            }
            Button("取消", role: .cancel) { renamingEntry = nil }
        } message: {
            if let entry = renamingEntry {
                Text("把“\(entry.name)”改名。")
            }
        }
        .alert("删除", isPresented: deletingBinding) {
            Button("删除", role: .destructive) {
                if let entry = deletingEntry {
                    deleteEntry(entry)
                }
                deletingEntry = nil
            }
            Button("取消", role: .cancel) { deletingEntry = nil }
        } message: {
            if let entry = deletingEntry {
                Text(entry.isDirectory
                    ? "确定删除文件夹“\(entry.name)”吗？非空文件夹删不掉（需先清空里面），此操作不可恢复。"
                    : "确定删除“\(entry.name)”吗？此操作不可恢复。")
            }
        }
        .alert(creatingKind?.rawValue ?? "新建", isPresented: creatingBinding) {
            TextField("名称", text: $createName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("创建") {
                if let kind = creatingKind {
                    createEntry(kind: kind, name: createName)
                }
                creatingKind = nil
            }
            Button("取消", role: .cancel) { creatingKind = nil }
        } message: {
            Text(creatingKind == .directory ? "在当前目录新建一个文件夹。" : "在当前目录新建一个空文件。")
        }
    }

    /// (第 20 轮) 从 body 抽出：fileImporter 的结果处理闭包，类型推断超时。
    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            uploadFile(url)
        case .failure(let error):
            uploadError = error.localizedDescription
        }
    }

    /// (第 19 轮) 从 body 抽出：onDisappear 的清理闭包，缓解类型推断超时。
    private func handleDisappear() {
        // (第 10 轮 N-05) 取消“下载到本地”的轮询 Task：以前离页后它继续
        // 轮询到任务结束或 1 小时兜底。只取消轮询不够——队列里的下载
        // 本身也要停（transferQueue.cancel），否则下载继续跑、临时文件
        // 残留；这与本页已有的行为一致：离页关连接、中断传输
        // （见上方警告条，onDisappear 关连接后进行中任务本就会失败）。
        for (taskID, pollTask) in downloadPollTasks {
            pollTask.cancel()
            transferQueue.cancel(id: taskID)
        }
        downloadPollTasks.removeAll()
        // 关闭页时关 SFTP 连接，并把队列的 client 引用清掉
        // （队列里的进行中任务会因 client 为 nil 而失败，不会野指针）。
        // 第 4 轮审计 C-05：sftp 引用本身也要清掉，否则重进时
        // openAndLoad 的“sftp != nil”重入守卫会误判（拿着已关的旧连接）。
        transferQueue.sftpClient = nil
        sftp?.close()
        sftp = nil
    }

    /// (第 18 轮) 内联 Binding 抽出：body 类型推断超时，8 处同款一次全抽。
    private var previewSheetBinding: Binding<Bool> {
        Binding(get: { previewEntry != nil }, set: { if !$0 { previewEntry = nil } })
    }

    private var editSheetBinding: Binding<Bool> {
        Binding(get: { editEntry != nil }, set: { if !$0 { editEntry = nil } })
    }

    private var transferErrorBinding: Binding<Bool> {
        Binding(get: { transferError != nil }, set: { if !$0 { transferError = nil } })
    }

    private var renamingBinding: Binding<Bool> {
        Binding(get: { renamingEntry != nil }, set: { if !$0 { renamingEntry = nil } })
    }

    private var deletingBinding: Binding<Bool> {
        Binding(get: { deletingEntry != nil }, set: { if !$0 { deletingEntry = nil } })
    }

    private var creatingBinding: Binding<Bool> {
        Binding(get: { creatingKind != nil }, set: { if !$0 { creatingKind = nil } })
    }

    private var hostKeyAlertBinding: Binding<Bool> {
        Binding(get: { pendingHostKey != nil }, set: { if !$0 { pendingHostKey = nil } })
    }

    private var mismatchAlertBinding: Binding<Bool> {
        Binding(get: { pendingMismatch != nil }, set: { if !$0 { pendingMismatch = nil } })
    }

    private var uploadErrorBinding: Binding<Bool> {
        Binding(get: { uploadError != nil }, set: { if !$0 { uploadError = nil } })
    }

    private var noticeBinding: Binding<Bool> {
        Binding(get: { noticeMessage != nil }, set: { if !$0 { noticeMessage = nil } })
    }

    // MARK: - 工具栏：传输队列入口

    /// 队列入口：显示进行中的数量；有已知总进度时还显示百分比。
    /// 注意：ToolbarItem 里直接用 .badge 修饰 Button 在 iOS 17 上表现不稳定，
    /// 这里用 ZStack 自己画一个小红点数字，稳妥。
    private var queueButton: some View {
        Button { showQueue = true } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "arrow.up.arrow.down")
                if transferQueue.activeCount > 0 {
                    Text("\(transferQueue.activeCount)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(4)
                        .background(Color.mistDestructiveBackground, in: Circle())
                        .offset(x: 8, y: -8)
                }
            }
        }
        .disabled(sftp == nil)
        .accessibilityLabel(
            transferQueue.activeCount > 0
                ? "传输队列，\(transferQueue.activeCount) 个进行中"
                : "传输队列"
        )
    }

    // MARK: - 面包屑

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(breadcrumbs.enumerated()), id: \.offset) { index, crumb in
                    if index > 0 {
                        Text("/")
                            .foregroundStyle(.secondary)
                    }
                    Button(crumb.name) {
                        navigate(to: crumb.path)
                    }
                    .foregroundStyle(index == breadcrumbs.count - 1 ? Color.primary : Color.mistAccent)
                    .fontWeight(index == breadcrumbs.count - 1 ? .semibold : .regular)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(Color.primary.opacity(0.04))
    }

    // MARK: - 三种状态

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("正在加载…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorState(message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 36))
                .foregroundStyle(Color.mistWarning)
            Text("加载失败")
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("重试") {
                Task {
                    // (第 8 轮 M-02) 连接阶段失败时 sftp 还是 nil，
                    // loadCurrentDirectory 首行守卫直接返回，重试是空操作，
                    // 用户只能离开重进；nil 时重走 openAndLoad 建连。
                    if sftp == nil {
                        await openAndLoad()
                    } else {
                        await loadCurrentDirectory()
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.mistAccent)
            .foregroundStyle(Color.mistOnAccent)  // 鼠尾草底配对字：浅色纸白字、深色深墨字
            // (第 12 轮 R12-N11) 落盘失败的重试入口：不重新下载，移留下的那份
            // 临时文件；移成功后清掉错误屏回到列表（失败时 moveDownloadToDocuments
            // 会重写 errorMessage 与 failedMove，入口仍在）。
            if let failed = failedMove {
                Button("重试移到 Documents") {
                    Task {
                        await moveDownloadToDocuments(tempURL: failed.tempURL, fileName: failed.fileName)
                        if failedMove == nil {
                            errorMessage = nil
                        }
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("文件夹为空")
                .font(.headline)
            Text("可以用右上角的上传按钮传文件进来")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            // 第 5 轮 U-17：空态只有文案没有入口，拇指够不到右上角时多一步；
            // 内联一个上传按钮，调已有的上传导入器。
            Button("上传文件") {
                showUploadImporter = true
            }
            .buttonStyle(.borderedProminent)
            .tint(.mistAccent)
            .foregroundStyle(Color.mistOnAccent)  // 鼠尾草底配对字：浅色纸白字、深色深墨字
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noSearchResultState: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("没有找到“\(searchText)”")
                .font(.headline)
            Text("换个关键词试试")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 列表 / 网格

    private var entryList: some View {
        // 注意：不用 List(selection:)——List 自带的点选和行的 onTapGesture 会双重切换，
        // 多选只走 tapEntry 里的 selection 切换，行里画勾选圈。
        List {
            ForEach(filteredSortedEntries, id: \.path) { entry in
                SFTPEntryRow(
                    entry: entry,
                    isSelected: selection.contains(entry.path),
                    showSelection: isSelecting,
                    onTap: { tapEntry(entry) }
                )
                    .listRowSeparator(.hidden)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        // 左滑显式配色：深色全局 tint 浅鼠尾草会浅底白字。
                        Button("改名") {
                            renamingEntry = entry
                            renameText = entry.name
                        }
                        .tint(Color.mistSwipeBackground)
                        Button("删除", role: .destructive) {
                            deletingEntry = entry
                        }
                        .tint(Color.mistDestructiveBackground)
                    }
                    .contextMenu {
                        Button("改名") {
                            renamingEntry = entry
                            renameText = entry.name
                        }
                        Button("修改权限") {
                            permissionEntry = entry
                            showPermissionsSheet = true
                        }
                        Button("复制") {
                            copyEntries([entry])
                        }
                        Button("剪切") {
                            cutEntries([entry])
                        }
                        if !entry.isDirectory {
                            Button("下载/分享") { downloadAndShare(entry) }
                            // v3：远程 → 本地（走队列下载，完成后移到 Documents）。
                            Button("下载到本地") { downloadToLocal(entry) }
                            // v3：服务器间直传入口。
                            Button("发送到另一台服务器") {
                                transferEntry = entry
                                transferTargetServer = nil
                                transferTargetPath = "/"
                                showTransferTargetSheet = true
                            }
                        }
                        Button("删除", role: .destructive) {
                            deletingEntry = entry
                        }
                    }
                    // U14：把文件拖出到“文件”App（目录不拖）。
                    .modifier(RemoteFileDragModifier(entry: entry, sftp: sftp))
            }
        }
        .listStyle(.plain)
        // U14：从“文件”App 把文件拖进来上传（不用走上传按钮选文件）。
        .onDrop(of: [UTType.fileURL], isTargeted: nil, perform: handleDrop)
        // 下拉刷新用系统默认行为。
        .refreshable { await loadCurrentDirectory() }
    }

    /// U15 网格：LazyVGrid 懒加载，只渲染可见格子；大目录不一次全量进视图层级。
    private var entryGrid: some View {
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 96), spacing: 12)],
                spacing: 12
            ) {
                ForEach(filteredSortedEntries, id: \.path) { entry in
                    SFTPGridCell(
                        entry: entry,
                        isSelected: selection.contains(entry.path),
                        onTap: { tapEntry(entry) }
                    )
                    // v3：网格里也给直传/下载到本地入口 + 拖出（与列表一致）。
                    .contextMenu {
                        transferMenuItems(for: entry)
                    }
                    .modifier(RemoteFileDragModifier(entry: entry, sftp: sftp))
                }
            }
            .padding(12)
        }
        // U14：网格里拖进来同样上传。
        .onDrop(of: [UTType.fileURL], isTargeted: nil, perform: handleDrop)
        .refreshable { await loadCurrentDirectory() }
    }

    // MARK: - U17 批量操作栏

    private var batchActionBar: some View {
        HStack(spacing: 0) {
            batchBarButton(title: "下载", systemImage: "arrow.down.to.line") {
                downloadSelectedEntries()
            }
            .disabled(selectedEntries.filter { !$0.isDirectory }.isEmpty)
            Divider()
            batchBarButton(title: "删除", systemImage: "trash") {
                showBatchDeleteConfirm = true
            }
            .disabled(selection.isEmpty)
            Divider()
            batchBarButton(title: "移动", systemImage: "folder") {
                showMoveSheet = true
            }
            .disabled(selection.isEmpty)
            Divider()
            batchBarButton(title: "复制", systemImage: "doc.on.doc") {
                copyEntries(selectedEntries)
                withAnimation {
                    editMode = .inactive
                    selection.removeAll()
                }
            }
            .disabled(selection.isEmpty)
            Divider()
            batchBarButton(title: "剪切", systemImage: "scissors") {
                cutEntries(selectedEntries)
                withAnimation {
                    editMode = .inactive
                    selection.removeAll()
                }
            }
            .disabled(selection.isEmpty)
            Divider()
            batchBarButton(title: "取消", systemImage: "xmark") {
                withAnimation {
                    editMode = .inactive
                    selection.removeAll()
                }
            }
        }
        // 第 5 轮 U-24：固定高 52 在大字号下会纵向裁掉 caption 按钮，
        // 改最小高，内容长了栏跟着长高。
        .frame(minHeight: 52)
        .background(Color.cardBackground)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    /// 剪贴板栏（仿 batchActionBar 的样式）：左面显示已复制/剪切几项，
    /// 右面是粘贴与清除。复制粘贴后剪贴板保留，可再贴到别的目录；
    /// 剪切粘贴后清空（源文件已经搬走了）。
    private var clipboardBar: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: clipboard?.isCut == true ? "scissors" : "doc.on.doc")
                Text(clipboard.map { "已\($0.isCut ? "剪切" : "复制") \($0.entries.count) 项" } ?? "")
                    .font(.caption)
            }
            .frame(maxWidth: .infinity)
            Divider()
            Button {
                pasteClipboard()
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "doc.on.clipboard")
                    Text("粘贴")
                        .font(.caption)
                }
                .frame(maxWidth: .infinity)
            }
            Divider()
            Button {
                clipboard = nil
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "xmark")
                    Text("清除")
                        .font(.caption)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(minHeight: 52)
        .background(Color.cardBackground)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private func batchBarButton(
        title: String, systemImage: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                Text(title)
                    .font(.caption)
            }
            .frame(maxWidth: .infinity)
        }
        .disabled(selection.isEmpty && title != "取消")
    }

    /// 移动目标选择：当前路径下的文件夹；点一个就把选中的全部 rename 过去。
    /// 注意：移动用 rename 实现；目标目录只能选当前路径下的文件夹，
    /// 不能跨到别的目录（跨目录移动以后再加）。
    private var moveTargetSheet: some View {
        NavigationStack {
            List {
                if subdirectories.isEmpty {
                    Text("当前目录下没有文件夹，无法移动")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(subdirectories, id: \.path) { dir in
                        Button {
                            showMoveSheet = false
                            moveSelectedEntries(to: dir.path)
                        } label: {
                            HStack {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(Color.mistAccent)
                                Text(dir.name)
                            }
                        }
                    }
                }
            }
            .navigationTitle("移动到…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("取消") { showMoveSheet = false }
                }
            }
        }
    }

    // MARK: - 连接与加载

    /// 出现时先 openSFTP（同样处理主机指纹确认），再 REALPATH 得家目录，最后拉列表。
    private func openAndLoad() async {
        isLoading = true
        errorMessage = nil
        // (第 12 轮 R12-N11) 重新加载时清掉上一笔落盘失败的重试入口，
        // 不让它挂在下一次别的错误屏上。
        failedMove = nil
        do {
            let client = try await SSHConnectionManager.shared.openSFTP(server: server)
            // 第 4 轮审计 C-05：页面消失时 .task 被取消，但 openSFTP
            // 不响应取消；回来后仍会 sftp = client，onDisappear 当时
            // sftp 还是 nil 什么都没关，连接就泄漏了。已取消就立即关掉。
            guard !Task.isCancelled else {
                client.close()
                // 第 5 轮 U-28：取消路径直接返回时 isLoading 停在 true，
                // 转圈会一直转到下一次加载；这里复位。
                isLoading = false
                return
            }
            // 重入：另一路 openAndLoad 已先建好连接，关掉这条多余的，
            // 不覆盖（覆盖会漏关旧的那条）。
            if sftp != nil {
                client.close()
                // (第 8 轮 L-06) 提前返回前复位 isLoading：函数开头已置
                // true，这一路不复位，转圈会一直转到另一路的完成路径。
                isLoading = false
                return
            }
            sftp = client
            transferQueue.sftpClient = client
            // 默认进根目录 /（不用家目录：root 登录时家目录是 /root）。
            currentPath = "/"
            await loadCurrentDirectory()
        } catch let error as SSHConnectionError {
            isLoading = false
            switch error {
            case .unknownHostKey(let fingerprint, let keyString):
                pendingHostKey = (server.host, server.port, fingerprint, keyString)
            case .hostKeyMismatch(let fingerprint, let keyString):
                let oldFingerprint = HostKeyStore.shared.knownFingerprint(
                    forHost: server.host, port: server.port) ?? "未知"
                pendingMismatch = (server.host, server.port, oldFingerprint, fingerprint, keyString)
            default:
                // (第 7 轮 R7-X1) SSHConnectionError 有 9 个 case，
                // 只列 2 个、无 default 的 switch 编不过；其他错误
                // 与通用 catch 同款处理（isLoading 在 switch 之前已清）。
                errorMessage = error.localizedDescription
            }
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    /// 拉当前目录列表。注意：约定接口 listDirectory 是一次性返回全量列表，
    /// 视图侧是拿到后才渲染——大目录下这是已知行为，流式 entries 是以后的改进点。
    private func loadCurrentDirectory() async {
        guard let sftp else { return }
        // 第 4 轮审计 C-13：记下请求时的 path，返回后核对；快速切目录时
        // 旧加载后回，不能盖掉新目录的列表。过期时直接丢弃（isLoading 由
        // 新的那路加载管，不在这里清，避免闪烁）。
        let requestedPath = currentPath
        isLoading = true
        errorMessage = nil
        // (第 12 轮 R12-N11) 同 openAndLoad：重新加载时清掉上一笔落盘失败的
        // 重试入口，不让它挂在下一次别的错误屏上。
        failedMove = nil
        do {
            let loaded = try await sftp.listDirectory(requestedPath)
            guard requestedPath == currentPath else { return }
            entries = loaded
            isLoading = false
            // 底栏磁盘用量另起一路跑，不挡列表渲染。
            Task { await refreshDiskUsage(path: requestedPath) }
        } catch {
            guard requestedPath == currentPath else { return }
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    /// 底栏磁盘用量：对当前目录跑 `df -k`，失败就静默留空（不弹错、不挡列表）。
    /// exec 每次新开一条 SSH 连接；结果回来时核对目录没变才写。
    /// 路径是绝对路径（以 / 开头，不会被当成选项），单引号转义后拼进命令。
    private func refreshDiskUsage(path: String) async {
        let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
        do {
            let (output, exitCode) = try await SSHConnectionManager.shared.exec(
                server: server, command: "df -k '\(escaped)' 2>/dev/null", timeoutSeconds: 10
            )
            guard exitCode == 0, path == currentPath else { return }
            guard let (used, total) = Self.parseDF(output), total > 0 else { return }
            diskUsedGB = used
            diskTotalGB = total
        } catch {
            // 静默：底栏直接不显示。
        }
    }

    /// df 输出解析（与 ServerStatusService.parseDF 同款字段逻辑）：
    /// 取第一行数据行（跳过 Filesystem 表头），1K-blocks 列是总量，Used 列是已用。
    private static func parseDF(_ text: String) -> (usedGB: Double, totalGB: Double)? {
        for line in text.components(separatedBy: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 6, fields[0] != "Filesystem",
                  let totalKB = Double(fields[1]), totalKB.isFinite, totalKB > 0,
                  let usedKB = Double(fields[2]), usedKB.isFinite else { continue }
            return (usedKB / 1024 / 1024, totalKB / 1024 / 1024)
        }
        return nil
    }

    /// 底栏磁盘用量小圆环：已用占比，参考图里那个饼图。
    private func diskRing(used: Double, total: Double) -> some View {
        let fraction = total > 0 ? min(1, max(0, used / total)) : 0
        return ZStack {
            Circle().stroke(Color.primary.opacity(0.15), lineWidth: 3)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(Color.mistAccent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 22, height: 22)
    }

    private func navigate(to path: String) {
        guard path != currentPath else { return }
        currentPath = path
        // 换目录时清掉多选，避免把别的目录的 path 带进批量操作。
        selection.removeAll()
        Task { await loadCurrentDirectory() }
    }

    // MARK: - 行操作

    private func tapEntry(_ entry: SFTPEntry) {
        // 多选模式下点行是勾选/取消勾选，不进目录、不预览。
        if isSelecting {
            if selection.contains(entry.path) {
                selection.remove(entry.path)
            } else {
                selection.insert(entry.path)
            }
            return
        }
        if entry.isDirectory {
            navigate(to: entry.path)
        } else if SFTPFileKind.of(entry: entry).isPreviewable {
            previewEntry = entry
        } else {
            // 不能预览的走原来的下载/分享流程（v1 行为保留）。
            downloadAndShare(entry)
        }
    }

    /// 点文件：下载到临时文件后弹分享（可存到“文件”）。
    private func downloadAndShare(_ entry: SFTPEntry) {
        guard let sftp else { return }
        Task {
            do {
                // 临时文件名加 UUID 前缀：同名文件连续分享时不互相覆盖
                //（第 2 轮审计 #7；本文件其他直下点已是这写法）。
                let localURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString + "-" + entry.name)
                try await sftp.download(remotePath: entry.path, to: localURL)
                shareItem = ShareItem(url: localURL)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 上传：先把 fileImporter 给的 URL 拷到临时目录，再进传输队列。
    /// 注意：fileImporter 的 URL 是 security-scoped 的，出了 uploadFile 这个函数
    /// 作用域就不能再读了，所以必须先拷一份，队列里传的是临时目录的副本。
    private func uploadFile(_ url: URL) {
        guard sftp != nil else { return }
        Task {
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing { url.stopAccessingSecurityScopedResource() }
            }
            // (审计 L4) 文件夹直接拦：拷到临时目录再传会在读目录时失败，
            // 还留一份无用副本。逐个上传里面的文件才是支持的用法。
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                uploadError = "不能上传文件夹“\(url.lastPathComponent)”，请逐个上传里面的文件。"
                return
            }
            do {
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
                // 拷文件放后台，不占主线程。
                try await Task.detached(priority: .utility) {
                    try FileManager.default.copyItem(at: url, to: tempURL)
                }.value
                // (审计 H2) 同名先确认再进队列（见 requestUpload）。
                requestUpload(
                    localURL: tempURL,
                    remoteName: url.lastPathComponent,
                    deleteOnCancel: true
                )
            } catch {
                uploadError = error.localizedDescription
            }
        }
    }

    /// (审计 H2) 上传入口统一过这里：当前目录 entries 里有同名时先弹
    /// 确认覆盖，不静默覆盖；同名的是文件夹则直接拦（覆盖不了）。
    /// entries 是当前目录的快照——确认期间目录内容被别人改了的竞态
    /// 拦不住（服务端无条件 rename），至少本机可见的同名都确认过。
    /// destDir 在这里拍下：确认框开着时用户切目录也不传错地方。
    private func requestUpload(localURL: URL, remoteName: String, deleteOnCancel: Bool) {
        if let existing = entries.first(where: { $0.name == remoteName }) {
            if existing.isDirectory {
                if deleteOnCancel {
                    try? FileManager.default.removeItem(at: localURL)
                }
                uploadError = "当前目录已有同名文件夹“\(remoteName)”，不能用文件覆盖它。"
                return
            }
            let pending = PendingUpload(
                localURL: localURL,
                remoteName: remoteName,
                destDir: currentPath,
                deleteOnCancel: deleteOnCancel
            )
            if pendingUpload == nil {
                pendingUpload = pending
                showUploadOverwriteConfirm = true
            } else {
                pendingUploadQueue.append(pending)
            }
            return
        }
        transferQueue.enqueueUpload(
            localURL: localURL,
            remotePath: joinPath(currentPath, remoteName)
        )
        showQueue = true
    }

    private func confirmPendingUpload() {
        guard let pending = pendingUpload else { return }
        pendingUpload = nil
        showUploadOverwriteConfirm = false
        transferQueue.enqueueUpload(
            localURL: pending.localURL,
            remotePath: joinPath(pending.destDir, pending.remoteName)
        )
        advancePendingUpload()
    }

    private func cancelPendingUpload() {
        guard let pending = pendingUpload else { return }
        pendingUpload = nil
        showUploadOverwriteConfirm = false
        // 取消的临时副本删掉（本地窗格的源文件在 Documents，不删）。
        if pending.deleteOnCancel {
            try? FileManager.default.removeItem(at: pending.localURL)
        }
        advancePendingUpload()
    }

    /// 确认/取消一个后：队列里还有就接着弹下一个；没有就打开队列页
    /// 看进度（延一拍，避免 alert 还没收完 sheet 就抢着弹）。
    private func advancePendingUpload() {
        if !pendingUploadQueue.isEmpty {
            pendingUpload = pendingUploadQueue.removeFirst()
            DispatchQueue.main.async { showUploadOverwriteConfirm = true }
        } else {
            DispatchQueue.main.async { showQueue = true }
        }
    }
    // MARK: - 复制 / 剪切 / 粘贴（剪贴板）

    /// 剪贴板：记下要复制的条目（复制不搬东西，粘贴时才下载再上传）。
    private func copyEntries(_ entries: [SFTPEntry]) {
        guard !entries.isEmpty else { return }
        clipboard = (entries: entries, isCut: false)
    }

    /// 剪贴板：记下要剪切的条目（粘贴时 rename 过去）。
    private func cutEntries(_ entries: [SFTPEntry]) {
        guard !entries.isEmpty else { return }
        clipboard = (entries: entries, isCut: true)
    }

    /// 粘贴剪贴板到当前目录：剪切走 rename，复制走下载再上传；跑完刷新，
    /// 失败进 errorMessage。剪切粘贴后清空剪贴板（源文件已经搬走了），
    /// 复制粘贴后保留（可再贴到别的目录，点“清除”才清掉）。
    private func pasteClipboard() {
        guard let sftp, let board = clipboard else { return }
        // 开贴前拍下目标目录与当时的名字集合：粘贴在 Task 里跑，跑的时候
        // 用户可能已经切了目录，拿 live 的 entries/currentPath 对会错。
        let destDir = currentPath
        var usedNames = Set(entries.map(\.name))
        // 先在主线程把每项的目标路径算好，Task 里只按单子执行，不改共享状态
        //（Task 闭包里改捕获的 var 在 Swift 6 下编不过）。
        var jobs: [(entry: SFTPEntry, destPath: String)] = []
        for entry in board.entries {
            if board.isCut {
                // 源和目标同一目录：没东西可移，跳过。
                let parentDir = (entry.path as NSString).deletingLastPathComponent
                guard parentDir != destDir else { continue }
                // 目标已存在同名：rename 会静默覆盖（OpenSSH），先拦截报错，
                // 一项都不动。
                if usedNames.contains(entry.name) {
                    errorMessage = "目标已存在同名文件：\(entry.name)，未覆盖。"
                    return
                }
                usedNames.insert(entry.name)
                jobs.append((entry: entry, destPath: joinPath(destDir, entry.name)))
            } else {
                let destName = uniqueCopyName(for: entry.name, isDirectory: entry.isDirectory, existingNames: usedNames)
                usedNames.insert(destName)
                jobs.append((entry: entry, destPath: joinPath(destDir, destName)))
            }
        }
        guard !jobs.isEmpty else { return }
        if board.isCut {
            clipboard = nil
        }
        Task {
            do {
                for job in jobs {
                    if board.isCut {
                        try await sftp.rename(from: job.entry.path, to: job.destPath)
                    } else {
                        try await copyRemoteEntry(job.entry, client: sftp, to: job.destPath)
                    }
                }
                await loadCurrentDirectory()
            } catch {
                errorMessage = error.localizedDescription
                await loadCurrentDirectory()
            }
        }
    }

    /// 复制一个远端条目到目标路径：文件先下载到临时目录再上传；
    /// 目录递归（listDirectory + createDirectory 逐层拷）。临时文件
    /// 用 UUID 前缀（与 downloadAndShare 同款写法），走完就删。
    private func copyRemoteEntry(_ entry: SFTPEntry, client: SFTPClient, to destPath: String) async throws {
        if entry.isDirectory {
            try await client.createDirectory(at: destPath)
            let children = try await client.listDirectory(entry.path)
            for child in children {
                try await copyRemoteEntry(child, client: client, to: joinPath(destPath, child.name))
            }
        } else {
            let localURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "-" + entry.name)
            defer { try? FileManager.default.removeItem(at: localURL) }
            try await client.download(remotePath: entry.path, to: localURL)
            try await client.upload(localURL: localURL, to: destPath)
        }
    }

    /// 粘贴复制时目标同名：自动改名“ 副本”/“ 副本 2”（文件在扩展名前加，
    /// 目录直接追加）。只对调用时传进来的名字集合判重，调用方负责
    /// 把每贴一个的新名也记进去（同一批里两个同名也能区分）。
    private func uniqueCopyName(for name: String, isDirectory: Bool, existingNames: Set<String>) -> String {
        guard existingNames.contains(name) else { return name }
        // 文件只拆最后一个扩展名："a.tar.gz" → "a.tar 副本.gz"；
        // 目录或无扩展名直接追加。
        let base: String
        let ext: String
        if isDirectory || !name.contains(".") {
            base = name
            ext = ""
        } else {
            let pathExtension = URL(fileURLWithPath: name).pathExtension
            ext = pathExtension.isEmpty ? "" : "." + pathExtension
            base = String(name.dropLast(ext.count))
        }
        var n = 1
        while true {
            let candidate = n == 1 ? "\(base) 副本\(ext)" : "\(base) 副本 \(n)\(ext)"
            if !existingNames.contains(candidate) { return candidate }
            n += 1
        }
    }

    private func renameEntry(_ entry: SFTPEntry, to newName: String) {
        guard let sftp else { return }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != entry.name else { return }
        // (第 19 轮 N03) 新名含 `/` 或是 `.`/`..` 时拦截：改名只在当前目录内进行，
        // 否则 `../x` 会把文件移出当前目录；OpenSSH rename(2) 还会静默覆盖已存在的目标。
        guard !name.contains("/"), name != ".", name != ".." else {
            errorMessage = "新名称不能包含 /，改名只在当前目录内进行。"
            return
        }
        // (审计 H1) 同名拦截：OpenSSH rename 会静默覆盖已存在的目标，
        // 改名撞上同目录已有条目时先拦下，一项都不动。
        guard !entries.contains(where: { $0.name == name && $0.path != entry.path }) else {
            noticeMessage = "当前目录已存在同名文件或文件夹“\(name)”，未覆盖。"
            return
        }
        Task {
            do {
                try await sftp.rename(from: entry.path, to: joinPath(currentPath, name))
                await loadCurrentDirectory()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func deleteEntry(_ entry: SFTPEntry) {
        guard let sftp else { return }
        Task {
            do {
                try await sftp.delete(entry: entry)
                await loadCurrentDirectory()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 改权限（chmod）：只改低 12 位权限位，其余属性不动；改完刷新当前目录，
    /// 行上的权限串与详情一起更新。失败时 errorMessage 弹错。
    private func changePermissions(_ entry: SFTPEntry, to bits: UInt32) {
        guard let sftp else { return }
        Task {
            do {
                try await sftp.setPermissions(at: entry.path, to: bits)
                await loadCurrentDirectory()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 新建文件 / 文件夹：只在当前目录内建；同名先拦（mkdir 重名会报错，
    /// open 已存在文件不加 .truncate 也不会清空，但直接报“已存在”更清楚）。
    private func createEntry(kind: CreateKind, name: String) {
        guard let sftp else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        // 与改名同一条规则：含 `/` 或是 `.`/`..` 时拦截，不让新建越出当前目录。
        guard !name.contains("/"), name != ".", name != ".." else {
            errorMessage = "名称不能包含 /，新建只在当前目录内进行。"
            return
        }
        guard !entries.contains(where: { $0.name == name }) else {
            errorMessage = "已存在同名文件或文件夹。"
            return
        }
        let path = joinPath(currentPath, name)
        Task {
            do {
                switch kind {
                case .file: try await sftp.createFile(at: path)
                case .directory: try await sftp.createDirectory(at: path)
                }
                await loadCurrentDirectory()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - U17 批量操作

    /// 批量下载：选中的文件（跳过文件夹）逐个进传输队列，完成后打开队列页。
    private func downloadSelectedEntries() {
        let files = selectedEntries.filter { !$0.isDirectory }
        let folderCount = selectedEntries.count - files.count
        guard !files.isEmpty else {
            if folderCount > 0 {
                noticeMessage = "选中的都是文件夹，批量下载只下文件，已全部跳过。"
            }
            return
        }
        for entry in files {
            transferQueue.enqueueDownload(entry: entry)
        }
        editMode = .inactive
        selection.removeAll()
        // (审计 L4) 跳过了文件夹要明说，不能装作全下了；这时不自动开
        // 队列页（alert 与 sheet 同拍会互相顶掉），进度在工具栏队列入口看。
        if folderCount > 0 {
            noticeMessage = "已跳过 \(folderCount) 个文件夹（批量下载只下文件），其余 \(files.count) 个已加入下载队列。"
        } else {
            showQueue = true
        }
    }
    /// 批量删除：二次确认后逐个删，删完刷新一次；中途失败就停下并报错。
    private func deleteSelectedEntries() {
        guard let sftp else { return }
        let targets = selectedEntries
        guard !targets.isEmpty else { return }
        editMode = .inactive
        selection.removeAll()
        Task {
            do {
                for entry in targets {
                    try await sftp.delete(entry: entry)
                }
                await loadCurrentDirectory()
            } catch {
                errorMessage = error.localizedDescription
                await loadCurrentDirectory()
            }
        }
    }

    /// 批量移动：逐个 rename 到目标目录，移完刷新一次；中途失败就停下并报错。
    private func moveSelectedEntries(to targetDir: String) {
        guard let sftp else { return }
        let targets = selectedEntries
        guard !targets.isEmpty else { return }
        Task {
            do {
                // (审计 H1) 先预检、后动手，一项都不先移：
                // 1) 不能把文件夹移进它自己或它的子目录；
                // 2) 目标目录已有同名时 rename 会静默覆盖（OpenSSH），拦截；
                // 3) 本批内部重名（清洗后的显示名撞车）同样拦截。
                if let selfMove = targets.first(where: {
                    targetDir == $0.path || targetDir.hasPrefix($0.path + "/")
                }) {
                    noticeMessage = "不能把“\(selfMove.name)”移进它自己或它的子目录。"
                    return
                }
                let names = targets.map(\.name)
                if Set(names).count != names.count {
                    noticeMessage = "选中的项目里有重名，批量移动会互相覆盖，未移动。"
                    return
                }
                let existingNames = Set(try await sftp.listDirectory(targetDir).map(\.name))
                if let conflict = targets.first(where: { existingNames.contains($0.name) }) {
                    noticeMessage = "目标文件夹已存在同名文件或文件夹“\(conflict.name)”，未覆盖、未移动。"
                    return
                }
                // 预检过了才退出多选（拦截时保留选中，用户改完可重试）。
                editMode = .inactive
                selection.subtract(targets.map(\.path))
                for entry in targets {
                    try await sftp.rename(from: entry.path, to: joinPath(targetDir, entry.name))
                }
                await loadCurrentDirectory()
            } catch {
                errorMessage = error.localizedDescription
                await loadCurrentDirectory()
            }
        }
    }
    // MARK: - v3：服务器间直传

    /// 直传目标选择表：挑一台别的服务器 + 填目标目录。
    /// 注意：只列除当前服务器外的服务器；直传不支持目录（只传文件）。
    private var transferTargetSheet: some View {
        NavigationStack {
            List {
                Section("目标服务器") {
                    let others = serverStore.servers.filter { $0.id != server.id }
                    if others.isEmpty {
                        Text("没有其他服务器可传")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(others) { target in
                            Button {
                                transferTargetServer = target
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(target.displayTitle)
                                        Text(target.displayAddress)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if transferTargetServer?.id == target.id {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.mistAccent)
                                    }
                                }
                            }
                        }
                    }
                }
                Section("目标目录") {
                    TextField("目标目录，如 /home/user", text: $transferTargetPath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section {
                    Text("先从当前服务器下载到手机临时文件，再上传到目标服务器；传完自动清理临时文件。两段进度都在直传队列页看。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("发送到另一台服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showTransferTargetSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("下一步") {
                        showTransferTargetSheet = false
                        showTransferConfirm = true
                    }
                    .disabled(transferTargetServer == nil)
                }
            }
        }
    }

    /// 网格用的直传/下载到本地菜单项（列表里是内联写的同一套，见 entryList）。
    @ViewBuilder
    private func transferMenuItems(for entry: SFTPEntry) -> some View {
        Button("复制") { copyEntries([entry]) }
        Button("剪切") { cutEntries([entry]) }
        Button("修改权限") {
            permissionEntry = entry
            showPermissionsSheet = true
        }
        if !entry.isDirectory {
            Button("下载到本地") { downloadToLocal(entry) }
            Button("发送到另一台服务器") {
                transferEntry = entry
                transferTargetServer = nil
                transferTargetPath = "/"
                showTransferTargetSheet = true
            }
        }
    }

    /// 确认框里“开始传输”调这里：目标目录为空时按 "/" 算。
    private func startServerTransfer() {
        guard let entry = transferEntry,
              let target = transferTargetServer,
              let sftp else { return }
        let targetPath = transferTargetPath.trimmingCharacters(in: .whitespacesAndNewlines)
        serverTransfer.lastError = nil
        serverTransfer.startTransfer(
            entry: entry,
            sourceClient: sftp,
            targetServer: target,
            targetPath: targetPath.isEmpty ? "/" : targetPath
        )
        // 直传开始后自动打开它的队列页看进度。
        showServerTransferQueue = true
    }

    private func sizeText(for entry: SFTPEntry) -> String {
        guard let size = entry.size else { return "大小未知" }
        return Self.byteFormatter.string(fromByteCount: Int64(clamping: size))
    }

    private func isLargeFile(_ entry: SFTPEntry) -> Bool {
        guard let size = entry.size else { return false }
        return Int64(clamping: size) >= ServerTransferService.largeFileThreshold
    }

    // MARK: - v3 U13：本地/远程之间传文件

    /// 本地 → 远程：本地窗格的文件直接进传输队列，上传到当前远程目录。
    /// 本地文件在 Documents 里长期存在，队列稍后读它没问题（不像临时文件）。
    private func uploadLocalFile(_ url: URL) {
        guard sftp != nil else { return }
        // (审计 L4) 本地窗格只给文件挂“上传”按钮，这里再守一道。
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            uploadError = "不能上传文件夹“\(url.lastPathComponent)”，请逐个上传里面的文件。"
            return
        }
        // (审计 H2) 与导入/拖入共用同名确认；源文件在 Documents，
        // 取消确认时不删它。
        requestUpload(
            localURL: url,
            remoteName: url.lastPathComponent,
            deleteOnCancel: false
        )
    }

    /// 远程 → 本地：走传输队列下载（进度在队列页看），完成后把临时文件
    /// 移到 Documents（本地窗格可见）。同名不覆盖，加 -1、-2 后缀。
    private func downloadToLocal(_ entry: SFTPEntry) {
        let taskID = transferQueue.enqueueDownload(entry: entry)
        showQueue = true
        // (第 10 轮 N-05) 轮询 Task 存表里，onDisappear 时取消（见上）。
        let pollTask = Task {
            // 退出时从表里摘掉自己（正常结束/取消/超时都走这里），
            // 否则已完成的 Task 一直留在表里。
            defer { downloadPollTasks.removeValue(forKey: taskID) }
            // 轮询队列：下载完成后再移文件（每 0.5 秒看一次，不占主线程）。
            // 第 4 轮审计 C-12：加总超时与取消检查。以前 while true 无上限，
            // 传输卡住就永远轮询下去。超时为兜底上限（1 小时），与文件大小无关。
            let deadline = Date(timeIntervalSinceNow: 3600)
            while true {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { return }
                if Date() > deadline {
                    transferQueue.cancel(id: taskID)
                    return
                }
                // 取任务的实际临时路径（enqueueDownload 生成的唯一子目录路径，
                // 不要自己拼“临时目录 + 文件名”，同名会撞，第 2 轮审计 #7）。
                let task = await MainActor.run {
                    transferQueue.tasks.first(where: { $0.id == taskID })
                }
                switch task?.status {
                case .done:
                    if let tempURL = task?.localURL {
                        await moveDownloadToDocuments(tempURL: tempURL, fileName: entry.name)
                    }
                    return
                case .failed, .cancelled, nil:
                    return
                default:
                    continue
                }
            }
        }
        downloadPollTasks[taskID] = pollTask
    }

    private func moveDownloadToDocuments(tempURL: URL, fileName: String) async {
        let result = await Task.detached(priority: .utility) { () -> Result<URL, Error> in
            let docs = FileManager.default.urls(
                for: .documentDirectory, in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            var dest = docs.appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: dest.path) {
                let base = dest.deletingPathExtension().lastPathComponent
                let ext = dest.pathExtension
                var index = 1
                while FileManager.default.fileExists(atPath: dest.path) {
                    let name = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
                    dest = docs.appendingPathComponent(name)
                    index += 1
                }
            }
            do {
                try FileManager.default.moveItem(at: tempURL, to: dest)
                return .success(dest)
            } catch {
                return .failure(error)
            }
        }.value
        // (第 10 轮 N-05) 落盘失败不再静默吞掉：以前 try? 失败时用户只看到
        // 队列任务“完成”，文件却不在 Documents 里。错误进已有的
        // errorMessage 通道（不新起 alert，避开 R5 U-11 的坑）；
        // 临时文件留在原地不删——它是已下载好的唯一一份，删了就没了。
        if case .failure(let error) = result {
            errorMessage = "文件已下载，但移到 Documents 失败：\(error.localizedDescription)"
            // (第 12 轮 R12-N11) 记下来，给下面的“重试移到 Documents”入口用。
            failedMove = (tempURL: tempURL, fileName: fileName)
        } else {
            // (第 12 轮 R12-N02) 移成功了：空的 UUID 子目录顺手清掉
            //（与直传 defer 同款）；失败时不删，见 R10 N-05 的取舍。
            failedMove = nil
            let parent = tempURL.deletingLastPathComponent()
            if parent != FileManager.default.temporaryDirectory,
               (try? FileManager.default.contentsOfDirectory(atPath: parent.path))?.isEmpty == true {
                try? FileManager.default.removeItem(at: parent)
            }
        }
    }

    // MARK: - v3 U14：从“文件”App 拖进来上传

    /// 拖入处理：只认文件 URL；每个文件复用 uploadFile（先拷临时目录再进队列）。
    /// 注意：loadItem 的回调不在主线程，先切回主线程再调 uploadFile。
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard sftp != nil else { return false }
        var handled = false
        for provider in providers {
            guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else {
                continue
            }
            handled = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let url = item as? URL else { return }
                Task { @MainActor in
                    self.uploadFile(url)
                }
            }
        }
        return handled
    }

    private func joinPath(_ base: String, _ name: String) -> String {
        base == "/" ? "/" + name : base + "/" + name
    }
}

// MARK: - SFTP 行（U15 类型图标）

private struct SFTPEntryRow: View {
    let entry: SFTPEntry
    let isSelected: Bool
    let showSelection: Bool
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if showSelection {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.mistAccent : Color.secondary)
            }
            Image(systemName: SFTPFileKind.of(entry: entry).systemImage)
                .foregroundStyle(entry.isDirectory ? Color.mistAccent : Color.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.body)
                    .lineLimit(1)
                // 参考图样式：所有者 群组 · 权限符号串。SFTP 只给权限位与修改时间，
                // 建立时间协议里没有，时间列仍是修改时间（右边显示相对时间）。
                HStack(spacing: 6) {
                    if let owner = entry.owner, let group = entry.group {
                        Text("\(owner)  \(group)")
                    } else if let owner = entry.owner {
                        Text(owner)
                    }
                    if entry.permissions != 0 {
                        Text(entry.symbolicPermissions)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            // 参考图样式：右列上面是大小（目录显示 -），下面是相对时间。
            VStack(alignment: .trailing, spacing: 2) {
                if entry.isDirectory {
                    Text("-")
                } else if let size = entry.size {
                    Text(SFTPBrowserView.byteFormatter.string(fromByteCount: Int64(clamping: size)))
                } else {
                    Text("-")
                }
                if let mtime = entry.mtime {
                    Text(SFTPBrowserView.relativeTimeString(from: mtime))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if entry.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }
}

// MARK: - 修改权限（chmod）

/// 权限表：9 个读写执行开关（所有者/群组/其他）+ 八进制与符号串实时显示。
/// 只改低 12 位权限位；setuid/setgid/sticky 不在表里改，原样保留。
/// 保存走 SFTP SETSTAT（Citadel setAttributes，只带权限标志）。
private struct SFTPPermissionsSheet: View {
    let entry: SFTPEntry
    let onSave: (UInt32) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var bits: UInt32

    init(entry: SFTPEntry, onSave: @escaping (UInt32) -> Void) {
        self.entry = entry
        self.onSave = onSave
        self._bits = State(initialValue: entry.permissionBits)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("名称", value: entry.name)
                    LabeledContent("路径", value: entry.path)
                    if !entry.isDirectory, let size = entry.size {
                        LabeledContent("大小", value: SFTPBrowserView.byteFormatter.string(fromByteCount: Int64(clamping: size)))
                    }
                    if let mtime = entry.mtime {
                        LabeledContent("修改时间", value: SFTPBrowserView.dateFormatter.string(from: mtime))
                    }
                    LabeledContent("权限", value: "\(SFTPEntry.symbolicString(for: bits)) (\(SFTPEntry.octalString(for: bits)))")
                } footer: {
                    Text("SFTP 协议只提供修改时间，不提供建立时间；上面显示的是最后修改时间。")
                }
                Section("所有者") {
                    toggleRow(label: "读取", mask: 0o400)
                    toggleRow(label: "写入", mask: 0o200)
                    toggleRow(label: "执行", mask: 0o100)
                }
                Section("群组") {
                    toggleRow(label: "读取", mask: 0o040)
                    toggleRow(label: "写入", mask: 0o020)
                    toggleRow(label: "执行", mask: 0o010)
                }
                Section("其他") {
                    toggleRow(label: "读取", mask: 0o004)
                    toggleRow(label: "写入", mask: 0o002)
                    toggleRow(label: "执行", mask: 0o001)
                }
            }
            .navigationTitle("修改权限")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(bits)
                        dismiss()
                    }
                    .disabled(bits == entry.permissionBits)
                }
            }
        }
    }

    private func toggleRow(label: String, mask: UInt32) -> some View {
        Toggle(label, isOn: Binding(
            get: { bits & mask != 0 },
            set: { on in
                if on { bits |= mask } else { bits &= ~mask }
            }
        ))
    }
}

// MARK: - SFTP 网格格子（U15）

private struct SFTPGridCell: View {
    let entry: SFTPEntry
    let isSelected: Bool
    let onTap: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: SFTPFileKind.of(entry: entry).systemImage)
                    .font(.system(size: 32))
                    .foregroundStyle(entry.isDirectory ? Color.mistAccent : Color.secondary)
                    .frame(height: 44)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.mistAccent)
                        .background(Color.cardBackground, in: Circle())
                }
            }
            Text(entry.name)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            if !entry.isDirectory, let size = entry.size {
                Text(SFTPBrowserView.byteFormatter.string(fromByteCount: Int64(clamping: size)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .mistGlassCard()
        .opacity(isSelected ? 0.85 : 1)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }
}

// MARK: - 分享

private struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ActivityView: UIViewControllerRepresentable {
    let url: URL
    /// 分享框关闭后调（完成/取消都调），调用方在这里删临时文件。
    var onDismiss: (() -> Void)? = nil

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in onDismiss?() }
        return vc
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - v3 U14：把远程文件拖出去（.onDrag）

/// 只有文件可拖出（目录不拖）。拖出时才下载：用 registerFileRepresentation
/// 的异步回调现下到临时文件再交给系统，拖拽开始时不阻塞。
/// 注意：大文件拖出时下载要时间，“文件”App 那边可能等不及而失败，
/// 这是已知限制（v3 CI/真机核对）；拖出前也可先点“下载到本地”再拖本地文件。
private struct RemoteFileDragModifier: ViewModifier {
    let entry: SFTPEntry
    let sftp: SFTPClient?

    func body(content: Content) -> some View {
        if entry.isDirectory {
            content
        } else {
            content.onDrag {
                let provider = NSItemProvider()
                provider.suggestedName = entry.name
                let ext = (entry.name as NSString).pathExtension
                let typeID = UTType(filenameExtension: ext)?.identifier
                    ?? UTType.data.identifier
                provider.registerFileRepresentation(
                    forTypeIdentifier: typeID,
                    visibility: .all
                ) { completion in
                    let progress = Progress(totalUnitCount: 1)
                    Task {
                        guard let sftp else {
                            completion(nil, false, NSError(
                                domain: "me.zzuu.zzuu-ssh",
                                code: -1,
                                userInfo: [NSLocalizedDescriptionKey: "SFTP 未连接"]
                            ))
                            return
                        }
                        do {
                            // 临时文件名加 UUID 前缀：同名文件同时拖出时不互相覆盖
                            //（第 2 轮审计 #7）。
                            let tempURL = FileManager.default.temporaryDirectory
                                .appendingPathComponent(UUID().uuidString + "-" + entry.name)
                            try await sftp.download(remotePath: entry.path, to: tempURL)
                            progress.completedUnitCount = 1
                            completion(tempURL, false, nil)
                        } catch {
                            completion(nil, false, error as NSError)
                        }
                    }
                    return progress
                }
                return provider
            }
        }
    }
}

/// (审计 H2) 待确认覆盖的上传：本地源、远端名、拍下的目标目录。
/// deleteOnCancel：导入/拖入的临时副本取消时删掉；本地窗格的源文件不删。
private struct PendingUpload {
    let localURL: URL
    let remoteName: String
    let destDir: String
    let deleteOnCancel: Bool
}
