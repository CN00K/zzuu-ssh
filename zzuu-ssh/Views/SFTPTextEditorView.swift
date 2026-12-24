//  zzuu-ssh — SFTP 内置文本编辑器（v2 F2）
//
//  流程：点文本文件 → 先下载到临时文件 → 打开编辑 → 保存时上传覆盖原文件。
//  覆盖是不可逆操作：保存前一定弹确认框。
//  大文件（>1MB）打开前先提示“文件较大，编辑可能卡”，用户确认后才下载。
//
//  语法高亮：轻量正则高亮（关键字、字符串、注释、数字），不引第三方库，
//  只对当前打开的单个文件做（大目录列表不做高亮，不占主线程）。
//  高亮计算放后台 Task，UITextView 只在主线程改 attributedText。
//  注意：本机无 Swift 工具链，未编译过；API 拿不准处已留注释，v3 CI 编译时核对。

import SwiftUI
import UIKit

// MARK: - 语言

/// 按扩展名分的几类高亮语言；不认识的按纯文本处理（只有字符串/注释/数字高亮）。
enum EditorLanguage {
    case swift
    case python
    case shell
    case javaScript  // js / ts
    case json
    case plain

    /// 文件扩展名 → 语言。
    static func forExtension(_ ext: String) -> EditorLanguage {
        switch ext.lowercased() {
        case "swift": return .swift
        case "py": return .python
        case "sh", "bash", "zsh": return .shell
        case "js", "ts", "jsx", "tsx", "mjs": return .javaScript
        case "json": return .json
        default: return .plain
        }
    }

    /// 可编辑的文本扩展名（编辑器入口用这个判断）。
    /// 注意：log/conf 等纯文本也算可编辑，走 .plain。
    static let editableExtensions: Set<String> = [
        "txt", "md", "swift", "py", "sh", "bash", "zsh",
        "js", "ts", "jsx", "tsx", "mjs", "json",
        "yaml", "yml", "c", "h", "cpp", "cc", "hpp",
        "conf", "log", "ini", "toml", "xml", "html", "css",
    ]

    var keywords: [String] {
        switch self {
        case .swift:
            return ["import", "let", "var", "func", "class", "struct", "enum",
                    "extension", "protocol", "if", "else", "for", "while", "return",
                    "guard", "switch", "case", "default", "break", "continue",
                    "in", "where", "do", "try", "catch", "throw", "throws",
                    "public", "private", "internal", "static", "final", "override",
                    "self", "Self", "super", "init", "deinit", "async", "await",
                    "true", "false", "nil", "as", "is", "some", "any", "actor"]
        case .python:
            return ["import", "from", "def", "class", "if", "elif", "else",
                    "for", "while", "return", "try", "except", "finally",
                    "with", "as", "pass", "break", "continue", "in", "is",
                    "not", "and", "or", "lambda", "yield", "raise", "global",
                    "True", "False", "None", "self", "async", "await"]
        case .shell:
            return ["if", "then", "else", "elif", "fi", "for", "while", "do",
                    "done", "case", "esac", "function", "return", "echo",
                    "exit", "in", "export", "local", "readonly", "set", "unset"]
        case .javaScript:
            return ["import", "export", "from", "const", "let", "var",
                    "function", "class", "extends", "if", "else", "for",
                    "while", "return", "try", "catch", "finally", "throw",
                    "new", "this", "typeof", "instanceof", "in", "of",
                    "switch", "case", "default", "break", "continue",
                    "async", "await", "true", "false", "null", "undefined"]
        case .json, .plain:
            return []
        }
    }

    /// 单行注释前缀（JSON 没有注释，返回 nil）。
    var lineCommentPrefix: String? {
        switch self {
        case .swift, .javaScript: return "//"
        case .python, .shell: return "#"
        case .json, .plain: return nil
        }
    }
}

// MARK: - 轻量正则高亮

/// 只对单个打开的文件做高亮；调用方负责在后台 Task 里调，别在主线程调大文本。
enum SyntaxHighlighter {

    /// 整段文本 → 带颜色的 NSAttributedString（等宽字体，浅/深色自适应）。
    /// 顺序：先整段上基础色，再按注释 → 字符串 → 数字 → 关键字叠加；
    /// 后叠加的覆盖先叠加的，关键字不会把字符串里的词染上色。
    /// 注意：NSRegularExpression 的 range 用 UTF-16 下标，这里全程用 NSString 桥接，
    /// 不要直接用 String.Index 算 range。
    static func highlighted(_ text: String, language: EditorLanguage) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text)
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        let baseColor = UIColor.label
        let font = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        result.addAttributes(
            [.font: font, .foregroundColor: baseColor],
            range: fullRange)

        // 注释：单行注释 + Swift/JS 的 /* */ 块注释。
        let commentColor = UIColor.systemGreen
        if let prefix = language.lineCommentPrefix {
            let escaped = NSRegularExpression.escapedPattern(for: prefix)
            apply(pattern: escaped + ".*", color: commentColor, in: result, fullRange: fullRange)
        }
        if language == .swift || language == .javaScript {
            apply(pattern: "/\\*[\\s\\S]*?\\*/", color: commentColor, in: result, fullRange: fullRange)
        }

        // 字符串："..." 与 '...'（JSON 只有双引号；转义引号 \" 用 [^"\\] 跳过）。
        let stringColor = UIColor.systemRed
        apply(pattern: "\"(?:[^\"\\\\]|\\\\.)*\"", color: stringColor, in: result, fullRange: fullRange)
        if language != .json {
            apply(pattern: "'(?:[^'\\\\]|\\\\.)*'", color: stringColor, in: result, fullRange: fullRange)
        }

        // 数字：整数 / 小数。
        apply(pattern: "\\b\\d+(?:\\.\\d+)?\\b", color: UIColor.systemOrange,
              in: result, fullRange: fullRange)

        // 关键字：词边界包住，大小写敏感。
        if !language.keywords.isEmpty {
            let pattern = "\\b(" + language.keywords
                .map { NSRegularExpression.escapedPattern(for: $0) }
                .joined(separator: "|") + ")\\b"
            apply(pattern: pattern, color: UIColor(Color.mistAccent), in: result, fullRange: fullRange)
        }

        // JSON：key（冒号前的 "xxx"）染成纸感红橙，值已由字符串规则染过。
        if language == .json {
            apply(pattern: "\"(?:[^\"\\\\]|\\\\.)*\"(?=\\s*:)",
                  color: UIColor(Color.mistPaperRedOrange), in: result, fullRange: fullRange)
        }
        return result
    }

    private static func apply(
        pattern: String, color: UIColor,
        in text: NSMutableAttributedString, fullRange: NSRange
    ) {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return }
        for match in regex.matches(in: text.string, options: [], range: fullRange) {
            text.addAttribute(.foregroundColor, value: color, range: match.range)
        }
    }
}

// MARK: - 编辑器视图

/// SFTP 文本编辑器：下载 → 编辑 → 确认后上传覆盖。
/// - Parameters:
///   - sftp: 已打开的 SFTPClient（调用方持有，编辑器不 close 它）。
///   - entry: 要编辑的远端文件。
///   - onSaved: 保存上传成功后调用（浏览器用它刷新目录）。
struct SFTPTextEditorView: View {
    let sftp: SFTPClient
    let entry: SFTPEntry
    var onSaved: (() -> Void)?

    /// 大文件阈值：>1MB 打开前先提示。
    static let largeFileThreshold: UInt64 = 1 * 1024 * 1024

    @Environment(\.dismiss) private var dismiss

    @State private var text = ""
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var isSaving = false
    /// (第 14 轮 N02) 保存进行中退出了编辑器：onDisappear 那时因 isSaving
    /// 跳过了删除；若保存最终失败，saveFile 的失败分支凭这个标志删临时文件
    ///（视图已不在，重试入口不存在，留着也没用）。视图还在时恒为 false。
    @State private var dismissedDuringSave = false
    @State private var saveError: String?
    @State private var showLargeFileWarning = false
    @State private var showSaveConfirm = false
    @State private var hasLoaded = false
    @State private var tempURL: URL?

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
                } else {
                    CodeTextView(text: $text, language: language)
                        .ignoresSafeArea(.keyboard, edges: .bottom)
                }
            }
            .mistBackground()
            .navigationTitle(entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") { showSaveConfirm = true }
                        .disabled(isLoading || loadError != nil || isSaving)
                }
            }
            .task {
                // >1MB 先弹提示，等用户确认后再下载；小文件直接下载。
                if (entry.size ?? 0) > Self.largeFileThreshold {
                    showLargeFileWarning = true
                } else {
                    await loadFile()
                }
            }
            .alert("文件较大", isPresented: $showLargeFileWarning) {
                Button("仍要打开") {
                    Task { await loadFile() }
                }
                Button("取消", role: .cancel) { dismiss() }
            } message: {
                Text("这个文件超过 1MB，编辑时可能会卡。确定要打开吗？")
            }
            .alert("保存并覆盖？", isPresented: $showSaveConfirm) {
                Button("保存并覆盖", role: .destructive) {
                    Task { await saveFile() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会把远端“\(entry.name)”覆盖成当前编辑的内容，此操作不可恢复。")
            }
            .alert("保存失败", isPresented: Binding(
                get: { saveError != nil },
                set: { if !$0 { saveError = nil } }
            )) {
                Button("好", role: .cancel) { saveError = nil }
            } message: {
                Text(saveError ?? "")
            }
            .onDisappear {
                // (第 13 轮 N02) 保存进行中时别删：saveFile 的 write 与 upload
                // 之间有一次 Task 切换，dismiss 恰好落在这个间隙会把 upload
                // 还没打开的临时文件删掉，保存报“无法读取本地文件”。保存成功后
                // saveFile 自己删（见下），这里只删“没在保存”的情况。
                guard !isSaving else {
                    // (第 14 轮 N02) 保存进行中退出：记下来，保存最终失败时
                    // saveFile 的失败分支会删临时文件（视图已不在，保存按钮
                    // 这个重试入口不存在了，留着也没用）。
                    dismissedDuringSave = true
                    return
                }
                // 临时文件随编辑器关闭清理掉（保存成功后也一样删，不留副本）。
                if let tempURL {
                    try? FileManager.default.removeItem(at: tempURL)
                }
            }
        }
    }

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("正在下载…")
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
            Text("打开失败")
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("重试") {
                Task { await loadFile() }
            }
            .buttonStyle(.borderedProminent)
            .tint(.mistAccent)
            .foregroundStyle(Color.mistOnAccent)  // 鼠尾草底配对字：浅色纸白字、深色深墨字
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 下载到临时文件再读成 String。只读一次；读失败（非 UTF-8）直接报错，
    /// 不猜编码——二进制文件本来就不该进编辑器，入口已按扩展名拦过。
    private func loadFile() async {
        guard !hasLoaded else { return }
        isLoading = true
        loadError = nil
        do {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "-" + entry.name)
            try await sftp.download(remotePath: entry.path, to: url)
            // (第 12 轮 R12-N04) 下载成功后立刻记下临时路径（与预览页同款）：
            // 以前是解码成功后才赋值，解码失败（非 UTF-8）时 onDisappear
            // 够不到文件，永久留在 tmp。重试前先清掉上一份，否则新赋值
            // 会丢掉旧指针、旧文件一样泄漏。
            if let old = tempURL { try? FileManager.default.removeItem(at: old) }
            tempURL = url
            // 读文件放后台，不占主线程。
            let content = try await Task.detached(priority: .userInitiated) {
                try String(contentsOf: url, encoding: .utf8)
            }.value
            text = content
            hasLoaded = true
            isLoading = false
        } catch {
            isLoading = false
            loadError = error.localizedDescription
        }
    }

    /// 保存：把当前文本写回临时文件，再上传覆盖原文件。
    private func saveFile() async {
        guard let tempURL else { return }
        isSaving = true
        saveError = nil
        do {
            let content = text
            try await Task.detached(priority: .userInitiated) {
                try content.write(to: tempURL, atomically: true, encoding: .utf8)
            }.value
            try await sftp.upload(localURL: tempURL, to: entry.path)
            isSaving = false
            // (第 13 轮 N02) 保存成功后自己删临时文件并清指针：用户可能在保存
            // 进行中就退出了编辑器，onDisappear 那时因 isSaving 跳过了删除，
            // 之后不会再跑第二次；这里删了就不会漏。失败时不删（临时文件里是
            // 用户未保存的修改，重试保存还要读它）。
            try? FileManager.default.removeItem(at: tempURL)
            self.tempURL = nil
            onSaved?()
            dismiss()
        } catch {
            isSaving = false
            // (第 14 轮 N02) 退出中保存失败：视图已不在，保存按钮这个重试入口
            // 不存在了，临时文件留着也没用，删掉；视图还在时不删（临时文件里是
            // 用户未保存的修改，保存按钮就是重试入口，重写临时文件再上传）。
            // 删了也不影响万一视图又回来的重试：write 会重建文件。
            if dismissedDuringSave {
                try? FileManager.default.removeItem(at: tempURL)
            }
            saveError = error.localizedDescription
        }
    }
}

// MARK: - 带高亮的 UITextView

/// UITextView 包装：编辑时实时做正则高亮。
/// 高亮在后台算（防抖 0.3 秒），算好后回主线程只改 attributedText 并恢复光标位置。
/// 注意：改 attributedText 会丢光标，所以每次改完都按字符偏移恢复 selectedRange；
/// 高亮不改变文本内容，只改颜色属性，偏移不会错位。
struct CodeTextView: UIViewRepresentable {
    @Binding var text: String
    let language: EditorLanguage

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, language: language)
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.delegate = context.coordinator
        textView.font = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        textView.backgroundColor = .clear
        textView.autocapitalizationType = .none
        textView.autocorrectionType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.keyboardType = .default
        // iOS 17：UITextView 默认支持中文输入的 marked text（拼音选词），
        // 不用额外处理；高亮更新时跳过 markedTextRange 内的本次计算即可
        // （Coordinator 里有 guard，见下）。
        textView.text = text
        context.coordinator.scheduleHighlight(for: textView)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        // 外部 text 变化（初次加载）才重设；用户自己打字走 delegate，不走这里，
        // 否则光标会被反复重置。
        if textView.text != text {
            textView.text = text
            context.coordinator.scheduleHighlight(for: textView)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        @Binding var text: String
        let language: EditorLanguage
        /// 防抖任务；每次改动取消上一个，只算最后一次。
        private var highlightTask: Task<Void, Never>?
        /// 正在用 attributedText 回填时，delegate 回调要忽略，避免循环。
        private var isApplyingHighlight = false

        init(text: Binding<String>, language: EditorLanguage) {
            _text = text
            self.language = language
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isApplyingHighlight else { return }
            text = textView.text ?? ""
            scheduleHighlight(for: textView)
        }

        func scheduleHighlight(for textView: UITextView) {
            highlightTask?.cancel()
            let language = language
            highlightTask = Task.detached(priority: .userInitiated) { [weak textView] in
                // 防抖：等 0.3 秒没新输入再算。
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                guard let textView else { return }
                // UITextView.text 是 String!，这里显式解成 String 再比较，
                // 不用 guard let 绑 IUO（部分 Swift 版本会报类型错）。
                let current: String = await MainActor.run(body: { textView.text ?? "" })
                // 中文输入选词中（marked text）不刷新高亮，等选词结束再算。
                let isComposing = await MainActor.run(body: { textView.markedTextRange != nil })
                guard !isComposing else { return }
                let highlighted = SyntaxHighlighter.highlighted(current, language: language)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak textView] in
                    guard let textView else { return }
                    // 文本没变才回填（用户又打了字就等下一轮，不抢光标）。
                    guard textView.text == current else { return }
                    let selectedRange = textView.selectedRange
                    self.isApplyingHighlight = true
                    textView.attributedText = highlighted
                    textView.selectedRange = selectedRange
                    self.isApplyingHighlight = false
                }
            }
        }
    }
}
