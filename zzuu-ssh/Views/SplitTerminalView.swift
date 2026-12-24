//  zzuu-ssh — 分屏双终端（v3）+ 终端旁挂文件面板（U6）
//
//  关键设计（先读懂再改，别按字面“各挂一个 TerminalPageView”去另建两页）：
//  TerminalPageView 的 onDisappear 会关数据源（见 TerminalPageView.swift），
//  且 TerminalDataSource.output 是单消费的 AsyncStream——同一个会话再挂
//  第二个 TerminalPageView 会让两份 pump 抢同一份输出、退出任一页就断会话。
//  所以分屏不新建 TerminalPageView：两个窗格就是 TerminalContainerView 里
//  常驻挂载的那两页，容器只改它们的布局（左右/上下分、比例、偏移），
//  进出分屏不卸载、不重建，会话不断开。SplitTerminalView 只提供分屏的
//  顶栏（窗格地图/交换/方向/文件面板/缩放/退出）与可拖分隔条、选会话表、
//  以及 U6 的轻量文件面板 SFTPMiniPanelView。
//
//  U21 分屏交互：分隔条可拖改比例；顶栏按钮互换两格；窗格地图是顶栏里
//  两个格子（点一个聚焦该格，放大按钮让它占满，v3 只有两个窗格，不做多格）。
//  U6：顶栏“文件”开关 → 右格（或下格）换成 SFTPMiniPanelView（当前会话
//  服务器的 SFTP 轻量面板：浏览 + 上传/下载），左格仍是终端，不用来回切页。
//
//  120Hz/流畅：分隔条拖动只改一个 CGFloat 比例（布局，不重建页）；
//  传输全在后台 Task，列表是 List 懒加载。
//
//  注意：本机无 Swift 工具链，未编译过；API 拿不准处已留注释，v3 CI 编译时核对。

import SwiftUI
import UniformTypeIdentifiers

// MARK: - 分屏方向

/// horizontal = 左右分（默认），vertical = 上下分。
enum SplitOrientation {
    case horizontal
    case vertical
}

// MARK: - 分屏顶栏（窗格地图 + 操作）

/// 分屏时的顶栏，代替单会话的 tab 条。
/// - titles: 两个窗格的会话标题（顺序 = 左右/上下顺序）。
/// - focusedIndex: 窗格地图里当前聚焦的格子。
struct SplitTopBar: View {
    let titles: [String]
    let focusedIndex: Int
    let isZoomed: Bool
    let orientation: SplitOrientation
    let filePanelOn: Bool
    let onSelectPane: (Int) -> Void
    let onSwap: () -> Void
    let onToggleOrientation: () -> Void
    let onToggleFilePanel: () -> Void
    let onToggleZoom: () -> Void
    let onChangeSessions: () -> Void
    let onExit: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button("退出分屏", action: onExit)
                .font(.subheadline)
                .foregroundStyle(Color.mistAccentOnDark)
                .buttonStyle(.plain)
                .accessibilityLabel("退出分屏，回到单会话")

            // U21 窗格地图：两个格子，点一个聚焦该格（聚焦格描边高亮）。
            HStack(spacing: 4) {
                ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                    Button {
                        onSelectPane(index)
                    } label: {
                        Text(title)
                            .font(.caption)
                            .lineLimit(1)
                            // 第 5 轮 U-12：窗格标题是服务器名（可能很长），
                            // 不封顶会把 7 个按钮挤出屏幕；封 96pt 截断，
                            // 顶栏只留退出/互换/方向/文件面板/缩放/换会话。
                            .frame(maxWidth: 96)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(index == focusedIndex
                                        ? Color.mistAccentOnDark.opacity(0.25)
                                        : Color.mistPaperWhiteOnDark.opacity(0.06))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(
                                        index == focusedIndex
                                            ? Color.mistAccentOnDark : Color.clear,
                                        lineWidth: 1
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.mistPaperWhiteOnDark)
                    .accessibilityLabel("聚焦窗格：\(title)")
                }
            }

            Spacer()

            // 互换两格
            Button(action: onSwap) {
                Image(systemName: "arrow.left.arrow.right")
            }
            .accessibilityLabel("交换两个窗格")
            // 左右/上下切换
            Button(action: onToggleOrientation) {
                Image(systemName: orientation == .horizontal
                    ? "rectangle.split.2x1" : "rectangle.split.1x2")
            }
            .accessibilityLabel(orientation == .horizontal ? "改成上下分屏" : "改成左右分屏")
            // U6 文件面板开关
            Button(action: onToggleFilePanel) {
                Image(systemName: filePanelOn ? "sidebar.right" : "folder")
            }
            .accessibilityLabel(filePanelOn ? "关闭文件面板" : "打开文件面板")
            // 聚焦格放大/还原
            Button(action: onToggleZoom) {
                Image(systemName: isZoomed
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right")
            }
            .accessibilityLabel(isZoomed ? "还原分屏" : "放大聚焦的窗格")
            // 换一对会话
            Button(action: onChangeSessions) {
                Image(systemName: "rectangle.stack")
            }
            .accessibilityLabel("换一对分屏会话")
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.85))
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.terminalBackground)
    }
}

// MARK: - 可拖分隔条（U21）

/// 分屏边界上的分隔条：28pt 宽（高）的热区可拖，中间 3pt 的亮线 + 抓点。
/// 拖动只改 ratio（0.25...0.75），按容器尺寸换算，不重建终端页。
struct SplitDividerHandle: View {
    let orientation: SplitOrientation
    @Binding var ratio: CGFloat
    let containerSize: CGSize

    @State private var dragStartRatio: CGFloat?

    private var isHorizontal: Bool { orientation == .horizontal }

    var body: some View {
        ZStack {
            // 可见的线 + 抓点。
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Color.mistAccentOnDark.opacity(0.6))
                .frame(
                    width: isHorizontal ? 3 : 44,
                    height: isHorizontal ? 44 : 3
                )
            // 三个抓点（方向跟着分屏方向走）。
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle()
                        .fill(Color.mistPaperWhiteOnDark.opacity(0.7))
                        .frame(width: 3, height: 3)
                }
            }
            .rotationEffect(.degrees(isHorizontal ? 90 : 0))
        }
        // 热区：横向分屏时占满高、28pt 宽；纵向反之。
        .frame(
            width: isHorizontal ? 28 : containerSize.width,
            height: isHorizontal ? containerSize.height : 28
        )
        .offset(
            x: isHorizontal ? containerSize.width * (ratio - 0.5) : 0,
            y: isHorizontal ? 0 : containerSize.height * (ratio - 0.5)
        )
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 4)
                .onChanged { value in
                    if dragStartRatio == nil {
                        dragStartRatio = ratio
                    }
                    guard let start = dragStartRatio else { return }
                    let delta = isHorizontal
                        ? value.translation.width / containerSize.width
                        : value.translation.height / containerSize.height
                    ratio = min(0.75, max(0.25, start + delta))
                }
                .onEnded { _ in
                    dragStartRatio = nil
                }
        )
        .accessibilityLabel("拖动调整分屏比例")
        // 第 5 轮 U-13：分隔条只有拖动手势，VoiceOver 用户够不到；
        // 加可调动作（上下滑动改比例，步进 5%），读出当前比例。
        .accessibilityValue("分屏比例 \(Int(ratio * 100))%")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                ratio = min(0.75, ratio + 0.05)
            case .decrement:
                ratio = max(0.25, ratio - 0.05)
            @unknown default:
                break
            }
        }
    }
}

// MARK: - 分屏选会话

/// 选哪两个会话进分屏：列表里点选，最多两个；“完成”要正好两个才可用。
/// 换对时容器不卸载任何页（只改布局），会话不断开。
struct SplitSessionPickerSheet: View {
    @Environment(TerminalSessionStore.self) private var store
    @Binding var selectedIDs: [UUID]
    var onDone: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("点选两个会话进分屏；已断开的会话进分屏后仍可点重连。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(store.sessions) { session in
                    Button {
                        toggle(session.id)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(session.title)
                                    .foregroundStyle(Color.mistPrimaryText)
                                Text(session.isLocal
                                    ? "本地 · iSH"
                                    : (session.server?.name ?? ""))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selectedIDs.contains(session.id) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Color.mistAccent)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle("选择两个会话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onDone)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成", action: onDone)
                        .disabled(selectedIDs.count != 2)
                }
            }
        }
    }

    private func toggle(_ id: UUID) {
        if let index = selectedIDs.firstIndex(of: id) {
            selectedIDs.remove(at: index)
        } else if selectedIDs.count < 2 {
            selectedIDs.append(id)
        }
    }
}

// MARK: - U6 终端旁挂文件面板（轻量 SFTP 面板）

/// 轻量 SFTP 面板：只做当前目录浏览 + 上传/下载两个操作，不做预览、
/// 编辑、排序、多选（那些在整页 SFTPBrowserView 里）。
/// 自己新开一条 SFTP 连接（与终端会话无关），面板收起/退出分屏时
/// onDisappear 关掉它，不影响终端会话。
struct SFTPMiniPanelView: View {
    let server: Server

    @State private var sftp: SFTPClient?
    @State private var currentPath = "/"
    @State private var entries: [SFTPEntry] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var queue = TransferQueue()
    @State private var showImporter = false
    @State private var uploadError: String?

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if queue.activeCount > 0 {
                queueStrip
                Divider()
            }
            Group {
                if isLoading {
                    ProgressView()
                        .tint(Color.mistPaperWhiteOnDark)
                        // 第 5 轮 U-26：文件面板转圈补 label。
                        .accessibilityLabel("正在加载")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(Color.mistWarningOnDark)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.6))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                        Button("重试") {
                            Task { await openAndLoad() }
                        }
                        .font(.caption)
                        .foregroundStyle(Color.mistAccentOnDark)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if entries.isEmpty {
                    Text("文件夹为空")
                        .font(.subheadline)
                        .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.6))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // List 懒加载：大目录不一次全量进视图层级。
                    List {
                        ForEach(entries, id: \.path) { entry in
                            miniRow(entry)
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .refreshable { await loadCurrentDirectory() }
                }
            }
        }
        .background(Color.terminalBackground)
        .task {
            await openAndLoad()
        }
        .onDisappear {
            // 只关自己的 SFTP 连接与队列引用，不碰终端会话。
            // 第 4 轮审计 C-05：sftp 引用本身也要清掉（同 SFTPBrowserView）。
            queue.sftpClient = nil
            sftp?.close()
            sftp = nil
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                uploadFile(url)
            case .failure(let error):
                uploadError = error.localizedDescription
            }
        }
        .alert("上传失败", isPresented: Binding(
            get: { uploadError != nil },
            set: { if !$0 { uploadError = nil } }
        )) {
            Button("好", role: .cancel) { uploadError = nil }
        } message: {
            Text(uploadError ?? "")
        }
    }

    // MARK: - 头栏 / 队列条

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder")
                .foregroundStyle(Color.mistAccentOnDark)
            Text(server.displayTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.mistPaperWhiteOnDark)
                .lineLimit(1)
            Spacer()
            if currentPath != "/" {
                Button("上级") {
                    currentPath = parentPath(of: currentPath)
                    Task { await loadCurrentDirectory() }
                }
                .font(.caption)
                .foregroundStyle(Color.mistAccentOnDark)
            }
            Button {
                showImporter = true
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .foregroundStyle(Color.mistAccentOnDark)
            .disabled(sftp == nil)
            .accessibilityLabel("上传文件到当前目录")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// 进行中的传输：每条一行小进度（总字节未知时走不确定样式）。
    private var queueStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(queue.tasks.filter { $0.isActive }) { task in
                HStack(spacing: 8) {
                    Text(task.fileName)
                        .font(.caption)
                        .foregroundStyle(Color.mistPaperWhiteOnDark)
                        .lineLimit(1)
                    Spacer()
                    if let progress = task.progress {
                        ProgressView(value: progress)
                            .tint(Color.mistAccentOnDark)
                            .frame(width: 72)
                    } else {
                        ProgressView()
                            .tint(Color.mistAccentOnDark)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - 行

    private func miniRow(_ entry: SFTPEntry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: SFTPFileKind.of(entry: entry).systemImage)
                .foregroundStyle(entry.isDirectory ? Color.mistAccentOnDark : Color.mistPaperWhiteOnDark.opacity(0.6))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.subheadline)
                    .foregroundStyle(Color.mistPaperWhiteOnDark)
                    .lineLimit(1)
                if !entry.isDirectory, let size = entry.size {
                    Text(Self.byteFormatter.string(fromByteCount: Int64(size)))
                        .font(.caption)
                        .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.6))
                }
            }
            Spacer()
            if entry.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.6))
            } else {
                Button("下载") {
                    queue.enqueueDownload(entry: entry)
                }
                .font(.caption)
                .foregroundStyle(Color.mistAccentOnDark)
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            if entry.isDirectory {
                currentPath = entry.path
                Task { await loadCurrentDirectory() }
            }
        }
    }

    // MARK: - 连接与加载（与 SFTPBrowserView 同款流程，减掉主机指纹弹窗）

    private func openAndLoad() async {
        isLoading = true
        errorMessage = nil
        do {
            let client = try await SSHConnectionManager.shared.openSFTP(server: server)
            // 第 4 轮审计 C-05：同 SFTPBrowserView，取消后关连接、重入关多余连接。
            guard !Task.isCancelled else {
                client.close()
                return
            }
            if sftp != nil {
                client.close()
                return
            }
            sftp = client
            queue.sftpClient = client
            // 默认进根目录 /（与整页 SFTP 一致，不用家目录）。
            currentPath = "/"
            await loadCurrentDirectory()
        } catch {
            // 主机指纹未信任也会落到这里：提示用户先去整页 SFTP 里信任一次，
            // 本面板不另做指纹弹窗（v3 CI 核对文案是否够清楚）。
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    private func loadCurrentDirectory() async {
        guard let sftp else { return }
        // 第 4 轮审计 C-13：同 SFTPBrowserView，请求时的 path 与返回后核对，
        // 旧加载过期直接丢弃。
        let requestedPath = currentPath
        isLoading = true
        errorMessage = nil
        do {
            let loaded = try await sftp.listDirectory(requestedPath)
            guard requestedPath == currentPath else { return }
            entries = loaded
            isLoading = false
        } catch {
            guard requestedPath == currentPath else { return }
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    /// 上传：与 SFTPBrowserView.uploadFile 同样处理——security-scoped 的 URL
    /// 先拷到临时目录再进队列，出了作用域就读不了。
    private func uploadFile(_ url: URL) {
        guard sftp != nil else { return }
        Task {
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
                try await Task.detached(priority: .utility) {
                    try FileManager.default.copyItem(at: url, to: tempURL)
                }.value
                queue.enqueueUpload(
                    localURL: tempURL,
                    remotePath: joinPath(currentPath, url.lastPathComponent)
                )
            } catch {
                uploadError = error.localizedDescription
            }
        }
    }

    private func parentPath(of path: String) -> String {
        guard path != "/" else { return "/" }
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    private func joinPath(_ base: String, _ name: String) -> String {
        base == "/" ? "/" + name : base + "/" + name
    }
}
