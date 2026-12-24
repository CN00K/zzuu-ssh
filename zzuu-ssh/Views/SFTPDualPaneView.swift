//  zzuu-ssh — SFTP 本地/远程双窗格（v3 U13）
//
//  iPhone 屏幕小不并排：顶部用分段切换，远程窗格是原来的 SFTP 列表，
//  本地窗格是手机本地文件（Documents 目录 + 导入）。
//  两个窗格之间传文件：
//  - 本地 → 远程：本地窗格点“上传”，走 SFTPBrowserView 的传输队列上传
//    到当前远程目录；
//  - 远程 → 本地：远程窗格点“下载到本地”，走传输队列下载，完成后移到
//    Documents（见 SFTPBrowserView.downloadToLocal）。
//
//  本地窗格只做浏览 + 导入 + 上传 + 删除，不做预览/编辑/重命名。
//  文件行图标复用 SFTPFileKind（用 SFTPEntry 的公开 init 拼一个本地条目）。
//  列表是 List（懒加载），文件读写（拷文件/列目录）都在后台做，不占主线程。
//
//  注意：本机无 Swift 工具链，未编译过；API 拿不准处已留注释，v3 CI 编译时核对。

import SwiftUI
import UniformTypeIdentifiers

// MARK: - 窗格

enum SFTPPane: String, CaseIterable {
    case remote = "远程"
    case local = "本地"
}

/// 双窗格容器：顶部是 本地/远程 分段切换，远程内容由调用方以闭包传入
///（SFTPBrowserView 原来的列表/网格/批量栏原样包进来，不改 v2 逻辑）。
struct SFTPDualPaneView<RemoteContent: View>: View {
    @Binding var pane: SFTPPane
    /// 本地文件 → 远程：调用方把这个 URL 进传输队列上传。
    var onUploadLocalFile: (URL) -> Void
    @ViewBuilder var remoteContent: () -> RemoteContent

    var body: some View {
        VStack(spacing: 0) {
            Picker("窗格", selection: $pane) {
                Text("远程").tag(SFTPPane.remote)
                Text("本地").tag(SFTPPane.local)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            if pane == .local {
                LocalFilesPaneView(onUploadToServer: onUploadLocalFile)
            } else {
                remoteContent()
            }
        }
    }
}

// MARK: - 本地窗格

/// 手机本地文件窗格：浏览 Documents 目录（可进子目录）、导入文件、
/// 拖进/拖出、删文件、把文件上传到服务器。
struct LocalFilesPaneView: View {
    var onUploadToServer: (URL) -> Void

    @State private var currentDir: URL
    @State private var entries: [SFTPEntry] = []
    @State private var showImporter = false
    @State private var importError: String?
    @State private var deleteError: String? // (第 19 轮 N05) 本地删文件失败的报错位，与 importError 同款写法
    @State private var deletingEntry: SFTPEntry?

    private let documentsRoot: URL = FileManager.default.urls(
        for: .documentDirectory, in: .userDomainMask
    ).first ?? FileManager.default.temporaryDirectory

    init(onUploadToServer: @escaping (URL) -> Void) {
        self.onUploadToServer = onUploadToServer
        _currentDir = State(initialValue: FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory)
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter
    }()

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        // (第 12 轮 R12-N05) 固定格式加 en_US_POSIX（与 R11-N08 同款）。
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            localBreadcrumbBar
            Divider()
            if entries.isEmpty {
                emptyState
            } else {
                List {
                    ForEach(entries, id: \.path) { entry in
                        localRow(entry)
                            .listRowSeparator(.hidden)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button("删除", role: .destructive) {
                                    deletingEntry = entry
                                }
                                .tint(Color.mistDestructiveBackground)
                            }
                            // U14 拖出：本地文件直接给文件 URL，拖到“文件”App 即复制。
                            .modifier(LocalFileDragModifier(entry: entry))
                    }
                }
                .listStyle(.plain)
                // U14 拖入：从“文件”App 把文件拖进来，拷到当前本地目录。
                .onDrop(of: [UTType.fileURL], isTargeted: nil, perform: handleDrop)
            }
        }
        .toolbar {
            // 注意：调用方（SFTPBrowserView）已有自己的 toolbar，这里加的
            // 是同一个导航栏的额外项；v3 CI 核对位置是否拥挤。
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { showImporter = true } label: {
                    Image(systemName: "square.and.arrow.down")
                }
                .accessibilityLabel("导入文件到本地")
            }
        }
        .task {
            await loadCurrentDirectory()
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                importFile(url)
            case .failure(let error):
                importError = error.localizedDescription
            }
        }
        // (审计 M8) 文件/文件夹文案区分：删文件夹是连里面全部内容一起删
        //（removeItem 递归），确认框必须明说，不能只写“删除本地文件”。
        .alert(deletingEntry?.isDirectory == true ? "删除本地文件夹" : "删除本地文件", isPresented: Binding(
            get: { deletingEntry != nil },
            set: { if !$0 { deletingEntry = nil } }
        )) {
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
                    ? "确定删除本地文件夹“\(entry.name)”及其全部内容吗？此操作不可恢复。"
                    : "确定删除本地文件“\(entry.name)”吗？此操作不可恢复。")
            }
        }
        .alert("导入失败", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("好", role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? "")
        }
        .alert("删除失败", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("好", role: .cancel) { deleteError = nil }
        } message: {
            Text(deleteError ?? "")
        }
    }

    // MARK: - 面包屑（本地路径 + 回上级）

    private var localBreadcrumbBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "iphone")
                .foregroundStyle(Color.mistAccent)
            Text("本地")
                .fontWeight(.semibold)
            Text(currentDir.lastPathComponent)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            if currentDir.path != documentsRoot.path {
                Button("上级") {
                    currentDir = currentDir.deletingLastPathComponent()
                    Task { await loadCurrentDirectory() }
                }
                .foregroundStyle(Color.mistAccent)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        // 第 5 轮 U-22：白 4% 底色在浅色下几乎不可见，改自适应主色 4%。
        .background(Color.primary.opacity(0.04))
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("本地文件夹为空")
                .font(.headline)
            Text("右上角导入，或从“文件”App 把文件拖进来")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 行

    private func localRow(_ entry: SFTPEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: SFTPFileKind.of(entry: entry).systemImage)
                .foregroundStyle(entry.isDirectory ? Color.mistAccent : Color.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.body)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    if !entry.isDirectory, let size = entry.size {
                        Text(Self.byteFormatter.string(fromByteCount: Int64(clamping: size)))
                    }
                    if let mtime = entry.mtime {
                        Text(Self.dateFormatter.string(from: mtime))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if entry.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button("上传") {
                    onUploadToServer(URL(fileURLWithPath: entry.path))
                }
                .font(.subheadline)
                .foregroundStyle(Color.mistAccent)
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            if entry.isDirectory {
                currentDir = URL(fileURLWithPath: entry.path)
                Task { await loadCurrentDirectory() }
            }
        }
    }

    // MARK: - 本地目录读写（后台做，不占主线程）

    private func loadCurrentDirectory() async {
        let dir = currentDir
        let urls = await Task.detached(priority: .utility) {
            (try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )) ?? []
        }.value
        // 第 4 轮审计 C-13：本地读虽快，快速切目录仍可能旧结果后回，
        // 核对目录没变才写 entries。
        guard dir == currentDir else { return }
        entries = urls.map { entry(for: $0) }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// 本地 URL → 复用 SFTPFileKind 图标的合成条目（只用于显示，不走 SFTP）。
    private func entry(for url: URL) -> SFTPEntry {
        let values = try? url.resourceValues(forKeys: [
            .isDirectoryKey, .fileSizeKey, .contentModificationDateKey,
        ])
        return SFTPEntry(
            name: url.lastPathComponent,
            path: url.path,
            isDirectory: values?.isDirectory ?? false,
            isSymlink: false,
            size: values?.fileSize.map { UInt64(clamping: $0) },
            mtime: values?.contentModificationDate,
            permissions: 0
        )
    }

    /// 导入：fileImporter 的 URL 是 security-scoped 的，先拷到当前本地目录。
    /// 注意：startAccessing 必须在拷文件的 Task 里面开关，出了作用域就读不了
    ///（与 SFTPBrowserView.uploadFile 同样的写法）。
    private func importFile(_ url: URL) {
        let dest = uniqueURL(in: currentDir, name: url.lastPathComponent)
        Task {
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing { url.stopAccessingSecurityScopedResource() }
            }
            do {
                try await Task.detached(priority: .utility) {
                    try FileManager.default.copyItem(at: url, to: dest)
                }.value
                await loadCurrentDirectory()
            } catch {
                importError = error.localizedDescription
            }
        }
    }

    /// U14 拖入：从“文件”App 拖进来的文件同样先拷到当前本地目录。
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else {
                continue
            }
            handled = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let url = item as? URL else { return }
                Task { @MainActor in
                    self.importFile(url)
                }
            }
        }
        return handled
    }

    private func deleteEntry(_ entry: SFTPEntry) {
        Task {
            // (第 19 轮 N05) 删失败要报错：以前 try? 静默吞掉，文件还在、用户以为删掉了。
            // 不复用 importError——它绑的弹框标题是“导入失败”，文案会对不上；另起一个
            // 同款的 deleteError 位 + “删除失败”弹框（与本页已有的两个弹框同一写法）。
            do {
                try await Task.detached(priority: .utility) {
                    try FileManager.default.removeItem(atPath: entry.path)
                }.value
            } catch {
                deleteError = error.localizedDescription
            }
            await loadCurrentDirectory()
        }
    }

    /// 同名文件不覆盖：加 -1、-2 后缀。
    private func uniqueURL(in dir: URL, name: String) -> URL {
        var dest = dir.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: dest.path) else { return dest }
        let base = dest.deletingPathExtension().lastPathComponent
        let ext = dest.pathExtension
        var index = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            let newName = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
            dest = dir.appendingPathComponent(newName)
            index += 1
        }
        return dest
    }
}

// MARK: - 本地文件拖出（U14）

/// 只有文件可拖出（目录不拖）；拖到“文件”App 即复制一份过去。
private struct LocalFileDragModifier: ViewModifier {
    let entry: SFTPEntry

    func body(content: Content) -> some View {
        if entry.isDirectory {
            content
        } else {
            content.onDrag {
                NSItemProvider(contentsOf: URL(fileURLWithPath: entry.path))
                    ?? NSItemProvider(object: entry.name as NSString)
            }
        }
    }
}
