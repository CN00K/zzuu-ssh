//  zzuu-ssh — SFTP 文件预览（v2）
//
//  点文件时先按类型预览，不能预览的才走原来的下载/分享流程。
//  预览都是只读的：代码走高亮只读、图片可缩放、Markdown 渲染、JSON 格式化后纯文本。
//  预览内容只对当前打开的单个文件做（下载 + 解析都在后台），不占主线程。
//  注意：本机无 Swift 工具链，未编译过；API 拿不准处已留注释，v3 CI 编译时核对。

import SwiftUI
import UIKit

// MARK: - 文件类型（U15 图标、U16 按类型排序、预览分流共用）

/// 按扩展名分的文件类型；文件夹/符号链接由 SFTPEntry 的 flag 决定，不走扩展名。
enum SFTPFileKind {
    case folder
    case image
    case code
    case text
    case markdown
    case json
    case archive
    case audio
    case video
    case document
    case other

    /// 扩展名 → 类型。text 与 code 分开：code 进编辑器/高亮，text 只纯文本显示。
    static func of(entry: SFTPEntry) -> SFTPFileKind {
        if entry.isDirectory { return .folder }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "gif", "heic", "webp", "bmp", "tiff":
            return .image
        case "md", "markdown":
            return .markdown
        case "json":
            return .json
        case "zip", "tar", "gz", "xz", "bz2", "7z", "rar":
            return .archive
        case "mp3", "wav", "flac", "aac", "ogg", "m4a":
            return .audio
        case "mp4", "mov", "mkv", "avi", "webm":
            return .video
        case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key":
            return .document
        case "swift", "py", "sh", "bash", "zsh", "js", "ts", "jsx", "tsx", "mjs",
             "c", "h", "cpp", "cc", "hpp", "css", "html", "xml", "yaml", "yml", "toml":
            return .code
        case "txt", "log", "conf", "ini":
            return .text
        default:
            return .other
        }
    }

    /// U15 类型图标（SF Symbols）。
    var systemImage: String {
        switch self {
        case .folder: return "folder.fill"
        case .image: return "photo"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .text: return "doc.text"
        case .markdown: return "text.quote"
        case .json: return "curlybraces"
        case .archive: return "archivebox"
        case .audio: return "music.note"
        case .video: return "film"
        case .document: return "doc.richtext"
        case .other: return "doc"
        }
    }

    /// 类型排序用的排位（文件夹 0，其余按类型名排，由调用方再按名字排）。
    var sortRank: Int {
        switch self {
        case .folder: return 0
        case .image: return 1
        case .code: return 2
        case .text: return 3
        case .markdown: return 4
        case .json: return 5
        case .archive: return 6
        case .audio: return 7
        case .video: return 8
        case .document: return 9
        case .other: return 10
        }
    }

    /// 能否预览（不能预览的走下载/分享）。
    var isPreviewable: Bool {
        switch self {
        case .image, .code, .text, .markdown, .json: return true
        case .folder, .archive, .audio, .video, .document, .other: return false
        }
    }

    /// 能否进文本编辑器（按扩展名判断，见 SFTPTextEditorView.editableExtensions）。
    var isEditable: Bool {
        switch self {
        case .code, .text, .markdown, .json: return true
        case .folder, .image, .archive, .audio, .video, .document, .other: return false
        }
    }
}

// MARK: - 预览视图

/// 文件预览页（sheet 内用）。
/// - Parameters:
///   - sftp: 已打开的 SFTPClient（调用方持有，预览不 close 它）。
///   - entry: 要预览的文件（已由调用方按类型分流过）。
///   - onEdit: 文本类文件点“编辑”时的回调（浏览器用它打开编辑器）。
///   - onDownloadShare: 不能预览 / 用户点“下载”时的回调（走原来的下载/分享流程）。
struct FilePreviewView: View {
    let sftp: SFTPClient
    let entry: SFTPEntry
    var onEdit: (() -> Void)?
    var onDownloadShare: (() -> Void)?

    /// 预览也怕大文件：>5MB 的文本/JSON 下载前先提示（审计 M3：
    /// 以前是先整文件下载完才提示，大文件流量/磁盘已经花掉了）。
    static let largeTextThreshold: UInt64 = 5 * 1024 * 1024
    /// (审计 M3) 图片预览上限 20MB：超了不下载、不解码，改走下载/分享。
    static let imageThreshold: UInt64 = 20 * 1024 * 1024
    /// (审计 M3) 文本预览硬上限 20MB：确认过“仍要预览”也不整读进内存，
    /// 超了改走下载/分享或编辑器分段看（编辑器另有 1MB 提示）。
    static let textHardThreshold: UInt64 = 20 * 1024 * 1024

    @Environment(\.dismiss) private var dismiss

    @State private var isLoading = true
    @State private var loadError: String?
    @State private var image: UIImage?
    @State private var plainText: String?
    @State private var highlightedText: NSAttributedString?
    @State private var markdownText: AttributedString?
    @State private var tempURL: URL?
    @State private var showLargeTextWarning = false

    private var kind: SFTPFileKind { SFTPFileKind.of(entry: entry) }
    private var language: EditorLanguage {
        EditorLanguage.forExtension((entry.name as NSString).pathExtension)
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    loadingState
                } else if let loadError {
                    errorState(message: loadError)
                } else if kind == .image, let image {
                    ZoomableImageView(image: image)
                } else if kind == .markdown, let markdownText {
                    ScrollView {
                        Text(markdownText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                } else if let highlightedText {
                    ScrollView {
                        // NSAttributedString → SwiftUI Text：
                        // iOS 15+ 有 Text(AttributedString)，这里先转 AttributedString；
                        // 注意：NSAttributedString 里的前景色是 UIColor，暗色模式下
                        // 用了 .label 等动态色才自适应——高亮器用的正是动态系统色。
                        Text(AttributedString(highlightedText))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                } else if let plainText {
                    ScrollView {
                        Text(plainText)
                            .font(.system(.body, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .textSelection(.enabled)
                    }
                } else {
                    cannotPreviewState
                }
            }
            .mistBackground()
            .navigationTitle(entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 16) {
                        if kind.isEditable {
                            Button("编辑") {
                                dismiss()
                                onEdit?()
                            }
                        }
                        Button {
                            dismiss()
                            onDownloadShare?()
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                        }
                    }
                }
            }
            .task {
                await loadPreview()
            }
            .alert("文件较大", isPresented: $showLargeTextWarning) {
                Button("仍要预览") {
                    Task {
                        // 还没下载（下载前提示）就带 force 走完整加载；
                        // 已下载（实际大小复核时提示）直接读已下的那份。
                        if tempURL != nil {
                            await loadTextPreview(force: true)
                        } else {
                            await loadPreview(forceLargeText: true)
                        }
                    }
                }
                Button("取消", role: .cancel) { dismiss() }
            } message: {
                Text("这个文件超过 5MB，预览可能要等一会儿。确定要打开吗？")
            }
            .onDisappear {
                if let tempURL {
                    try? FileManager.default.removeItem(at: tempURL)
                }
            }
        }
    }

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("正在下载预览…")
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
            Text("预览失败")
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("改为下载") {
                dismiss()
                onDownloadShare?()
            }
            .buttonStyle(.borderedProminent)
            .tint(.mistAccent)
            .foregroundStyle(Color.mistOnAccent)  // 鼠尾草底配对字：浅色纸白字、深色深墨字
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var cannotPreviewState: some View {
        VStack(spacing: 12) {
            Image(systemName: kind.systemImage)
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("这种文件不能预览")
                .font(.headline)
            Text("可以下载到手机后再用其他应用打开")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("下载/分享") {
                dismiss()
                onDownloadShare?()
            }
            .buttonStyle(.borderedProminent)
            .tint(.mistAccent)
            .foregroundStyle(Color.mistOnAccent)  // 鼠尾草底配对字：浅色纸白字、深色深墨字
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 加载

    private func loadPreview(forceLargeText: Bool = false) async {
        isLoading = true
        loadError = nil
        // (审计 M3) 下载前先按 entry.size 判断：图片 >20MB、文本 >20MB
        // 直接不下；文本 5–20MB 先提示、确认后才下载（以前先下完才提示）。
        // size 为 nil（服务器没报）时放行下载，下载后按实际大小复核。
        if let size = entry.size {
            if kind == .image, size > Self.imageThreshold {
                isLoading = false
                loadError = "图片约 \(size / 1024 / 1024)MB，超过 20MB 预览上限。可以下载到手机后再看。"
                return
            }
            if kind.isEditable, size > Self.textHardThreshold {
                isLoading = false
                loadError = "文件约 \(size / 1024 / 1024)MB，超过 20MB 预览上限。可以下载到手机后再看。"
                return
            }
            if kind.isEditable, size > Self.largeTextThreshold, !forceLargeText {
                isLoading = false
                showLargeTextWarning = true
                return
            }
        }
        do {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "-" + entry.name)
            try await sftp.download(remotePath: entry.path, to: url)
            tempURL = url
            // (审计 M3) 读入内存前按实际落盘大小复核：entry.size 可能
            // 没报或报小了，实际文件才是要读进内存的那份。
            if let actual = Self.fileSize(of: url) {
                if kind == .image, actual > Self.imageThreshold {
                    throw SFTPError.message("图片约 \(actual / 1024 / 1024)MB，超过 20MB 预览上限。可以下载到手机后再看。")
                }
                if kind.isEditable, actual > Self.textHardThreshold {
                    throw SFTPError.message("文件约 \(actual / 1024 / 1024)MB，超过 20MB 预览上限。可以下载到手机后再看。")
                }
                if kind.isEditable, actual > Self.largeTextThreshold, !forceLargeText {
                    isLoading = false
                    showLargeTextWarning = true
                    return
                }
            }
            switch kind {
            case .image:
                // 第 5 轮 U-10：读盘 + 解码放后台做（.task 在主 actor 上，
                // 大图点开会冻一瞬）；与文本分支的 loadTextPreview 同款写法。
                let decoded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                    guard let data = try? Data(contentsOf: url) else { return nil }
                    return UIImage(data: data)
                }.value
                guard let uiImage = decoded else {
                    throw SFTPError.message("图片打不开，文件可能已损坏")
                }
                image = uiImage
                isLoading = false
            case .code, .text, .markdown, .json:
                await loadTextPreview(force: true)
            default:
                // 调用方已按类型分流，理论上走不到这里；万一走到就显示“不能预览”。
                isLoading = false
            }
        } catch {
            isLoading = false
            loadError = error.localizedDescription
        }
    }

    /// 本地文件实际字节数（读不到时 nil，调用方按未知处理）。
    private static func fileSize(of url: URL) -> UInt64? {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber
        return size.map { UInt64(clamping: $0.int64Value) }
    }
    /// 文本类预览：读文件 → 按类型处理（Markdown 渲染 / JSON 格式化 / 代码高亮 / 纯文本）。
    /// 解析放后台 Task，主线程只接结果。
    private func loadTextPreview(force: Bool) async {
        guard let tempURL else { return }
        // (审计 M3) 读入前最后一道复核（与 loadPreview 同款上限）：
        // 任何路径进来，>20MB 都不整读进内存。
        if let actual = Self.fileSize(of: tempURL), actual > Self.textHardThreshold {
            isLoading = false
            loadError = "文件约 \(actual / 1024 / 1024)MB，超过 20MB 预览上限。可以下载到手机后再看。"
            return
        }
        isLoading = true
        loadError = nil
        do {
            let content = try await Task.detached(priority: .userInitiated) {
                try String(contentsOf: tempURL, encoding: .utf8)
            }.value
            switch kind {
            case .markdown:
                // iOS 15+：AttributedString(markdown:) 直接渲染 Markdown。
                // 注意：如果这行在 v3 CI 编译不过（API 变动），改用 Text(markdown:)——
                // Text(markdown:) 是 iOS 15+ 的 String 渲染接口，同样可用。
                if let rendered = try? AttributedString(markdown: content) {
                    markdownText = rendered
                } else {
                    plainText = content
                }
            case .json:
                // JSON 格式化后纯文本显示：解析失败就显示原文，不报错。
                plainText = Self.prettyPrintedJSON(content) ?? content
            case .code:
                // 代码走只读高亮：后台算，算完回主线程。
                let language = language
                let highlighted = await Task.detached(priority: .userInitiated) {
                    SyntaxHighlighter.highlighted(content, language: language)
                }.value
                highlightedText = highlighted
            case .text:
                plainText = content
            default:
                plainText = content
            }
            isLoading = false
        } catch {
            isLoading = false
            loadError = error.localizedDescription
        }
    }

    /// JSON 格式化：能解析就 prettyPrinted 输出，否则返回 nil（调用方显示原文）。
    private static func prettyPrintedJSON(_ text: String) -> String? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys]
              ),
              let result = String(data: pretty, encoding: .utf8) else {
            return nil
        }
        return result
    }
}

// MARK: - 可缩放的图片

/// 双指缩放 + 拖动看图：MagnificationGesture 改 scale，DragGesture 改 offset。
/// 注意：这是最简实现（没有惯性/双击放大/缩放后居中），够预览用；要更顺滑以后再换 UIScrollView 包装。
private struct ZoomableImageView: View {
    let image: UIImage

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geometry in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: geometry.size.width, height: geometry.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            scale = max(1, min(5, lastScale * value))
                        }
                        .onEnded { _ in
                            lastScale = scale
                            if scale <= 1 {
                                // 缩回 1 倍时把偏移清掉，图片回到居中。
                                offset = .zero
                                lastOffset = .zero
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { value in
                            guard scale > 1 else { return }
                            offset = CGSize(
                                width: lastOffset.width + value.translation.width,
                                height: lastOffset.height + value.translation.height)
                        }
                        .onEnded { _ in
                            lastOffset = offset
                        }
                )
                .onTapGesture(count: 2) {
                    // 双击：1 倍 ↔ 2 倍切换。
                    withAnimation(.easeInOut(duration: 0.2)) {
                        scale = scale > 1 ? 1 : 2
                        lastScale = scale
                        if scale == 1 {
                            offset = .zero
                            lastOffset = .zero
                        }
                    }
                }
        }
        // 第 5 轮 U-13：缩放只有手势（双指/双击），VoiceOver 用户够不到；
        // 底部加三个按钮版（放大/缩小/复位），与手势同一套状态。
        .overlay(alignment: .bottom) {
            HStack(spacing: 16) {
                Button {
                    scale = max(1, scale - 0.5)
                    lastScale = scale
                    if scale == 1 {
                        offset = .zero
                        lastOffset = .zero
                    }
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .accessibilityLabel("缩小")
                Button {
                    scale = 1
                    lastScale = 1
                    offset = .zero
                    lastOffset = .zero
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .accessibilityLabel("复位")
                Button {
                    scale = min(5, scale + 0.5)
                    lastScale = scale
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .accessibilityLabel("放大")
            }
            .font(.title3)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.cardBackground, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.mistHairline, lineWidth: 0.5))
            .padding(.bottom, 16)
        }
    }
}
