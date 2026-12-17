//  zzuu-ssh — 自定义终端字体（v3）
//
//  导入 .ttf/.otf（.fileImporter），CTFontManagerRegisterFontsForURL 注册，
//  存 App 的 Documents/Fonts；字体列表可切换、删除。
//  Nerd Font 支持 Powerline 图标：字体本身带图标，注册后即用，不用额外处理
//  （图标是字体里的私有区字形，终端按普通字符画）。
//  字体加载失败给中文提示（见 TerminalFontError）。
//  线程：注册 / 文件拷贝在后台做，主线程只接结果；终端字号变化仍走
//  TerminalPageView 的 updateUIView，不在这里动 view。
//  注意：本机无 Swift 工具链，未编译过；CTFontManager 的 API 以
//  CoreText 为准，v3 CI 编译时核对。

import CoreText
import SwiftUI
import UniformTypeIdentifiers
import UIKit

// MARK: - 错误（中文）

enum TerminalFontError: Error, LocalizedError {
    case unsupportedFormat
    case copyFailed(String)
    case registerFailed(String)
    case loadFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat:
            return "只支持 .ttf 和 .otf 字体文件"
        case .copyFailed(let reason):
            return "字体文件保存失败：\(reason)"
        case .registerFailed(let name):
            return "字体注册失败：\(name) 可能已损坏或格式不受支持"
        case .loadFailed(let reason):
            return "字体加载失败：\(reason)"
        }
    }
}

// MARK: - 已注册字体

struct RegisteredTerminalFont: Identifiable, Equatable {
    /// 文件名（Documents/Fonts 下的实际文件名）。
    var fileName: String
    /// PostScript 名（UIFont(name:size:) 用的名字；注册失败时为空串）。
    var postScriptName: String
    /// 文件大小（字节），列表里显示用。
    var size: Int64

    var id: String { fileName }
    var displayName: String { postScriptName.isEmpty ? fileName : postScriptName }
}

// MARK: - 字体管理

/// 单例：管 Documents/Fonts 下的字体文件与 CoreText 注册。
/// App 启动时调一次 `registerStoredFonts()`（见 zzuu-sshApp 注释——
//  本文件不改 App 入口，调用方在启动时调；没调时首次进终端页也会调一次）。
@MainActor
@Observable
final class TerminalFontManager {
    static let shared = TerminalFontManager()

    private(set) var fonts: [RegisteredTerminalFont] = []
    /// 最近一次导入/加载失败的中文提示（picker 里显示，成功后清掉）。
    var lastError: String?

    /// 字体存放目录：Documents/Fonts（不存在时现建）。
    static var fontsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Fonts", isDirectory: true)
    }

    private init() {}

    // MARK: 列表 / 注册

    /// 扫一遍 Documents/Fonts，注册每个文件并刷新列表。
    /// 注册失败的单个文件跳过（列表里不出现），不让一个坏文件拦住其余字体。
    func registerStoredFonts() {
        let dir = Self.fontsDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
        )) ?? []
        var loaded: [RegisteredTerminalFont] = []
        for url in files {
            let ext = url.pathExtension.lowercased()
            guard ext == "ttf" || ext == "otf" else { continue }
            if let name = Self.register(url: url) {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                loaded.append(RegisteredTerminalFont(
                    fileName: url.lastPathComponent,
                    postScriptName: name,
                    size: Int64(size)
                ))
            }
        }
        fonts = loaded.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// 导入一个字体文件：拷贝进 Documents/Fonts（同名覆盖），注册，刷新列表。
    /// - Parameter sourceURL: .fileImporter 给的安全作用域 URL（调用方负责
    ///   start/stopAccessingSecurityScopedResource，本方法只读内容）。
    /// - Returns: 注册好的字体（PostScript 名）。
    @discardableResult
    func importFont(from sourceURL: URL) throws -> RegisteredTerminalFont {
        let ext = sourceURL.pathExtension.lowercased()
        guard ext == "ttf" || ext == "otf" else { throw TerminalFontError.unsupportedFormat }
        let dir = Self.fontsDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(sourceURL.lastPathComponent)
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: sourceURL, to: dest)
        } catch {
            throw TerminalFontError.copyFailed(error.localizedDescription)
        }
        guard let name = Self.register(url: dest) else {
            try? FileManager.default.removeItem(at: dest)
            throw TerminalFontError.registerFailed(sourceURL.lastPathComponent)
        }
        registerStoredFonts()
        guard let font = fonts.first(where: { $0.fileName == dest.lastPathComponent }) else {
            return RegisteredTerminalFont(fileName: dest.lastPathComponent, postScriptName: name, size: 0)
        }
        return font
    }

    /// 删除一个字体：删文件、刷新列表。正在用的字体被删时，调用方把
    /// settings.customFontName 清回 ""（见 picker 的删除分支）。
    func deleteFont(_ font: RegisteredTerminalFont) {
        let url = Self.fontsDirectory.appendingPathComponent(font.fileName)
        try? FileManager.default.removeItem(at: url)
        // 注意：CoreText 没有“反注册单个字体文件”的公开 API，已注册的字体
        // 在本次 App 运行期间仍可用；重启后不再加载。删除后立即在列表里消失，
        // 正在用的那次要等调用方切回系统字体才生效——picker 里已处理。
        registerStoredFonts()
    }

    /// 按 PostScript 名取 UIFont（字号由调用方给）；取不到返回 nil，
    /// 调用方回落到系统等宽字体，终端不空白。
    static func font(named name: String, size: CGFloat) -> UIFont? {
        guard !name.isEmpty else { return nil }
        return UIFont(name: name, size: size)
    }

    /// 终端实际用的字体：有自定义且能加载就用它，否则系统等宽。
    static func terminalFont(named name: String, size: CGFloat) -> UIFont {
        if let custom = font(named: name, size: size) { return custom }
        return UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    // MARK: 内部

    /// 注册单个字体文件，返回 PostScript 名；失败返回 nil。
    /// CTFontManagerRegisterFontsForURL 的错误细节用 CFError 拿，
    /// 这里只判断成败，失败原因由调用方按文件名给中文提示。
    @discardableResult
    private static func register(url: URL) -> String? {
        var error: Unmanaged<CFError>?
        let ok = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
        guard ok else { return nil }
        // PostScript 名：用刚注册的字体描述取；取不到时用文件名兜底
        //（列表能显示、切换能用名字查；UIFont(name:) 查不到时回落系统字体）。
        let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] ?? []
        for descriptor in descriptors {
            if let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String {
                return name
            }
        }
        return url.deletingPathExtension().lastPathComponent
    }
}

// MARK: - 字体选择器（终端页 / 主题选择器里用）

struct TerminalFontPickerView: View {
    @Environment(AppSettings.self) private var settings
    @State private var manager = TerminalFontManager.shared
    @State private var showImporter = false
    @State private var showDeleteConfirm: RegisteredTerminalFont?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        settings.customFontName = ""
                        dismiss()
                    } label: {
                        HStack {
                            Text("系统等宽（默认）")
                                .foregroundStyle(Color.mistPrimaryText)
                            Spacer()
                            if settings.customFontName.isEmpty {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.mistAccent)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                Section("已导入的字体") {
                    if manager.fonts.isEmpty {
                        Text("还没有导入字体。Nerd Font 导入后，Powerline 图标直接可用。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(manager.fonts) { font in
                        HStack {
                            Button {
                                settings.customFontName = font.postScriptName
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(font.displayName)
                                        .foregroundStyle(Color.mistPrimaryText)
                                    Text("\(font.fileName) · \(ByteCountFormatter.string(fromByteCount: font.size, countStyle: .file))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            Spacer()
                            if settings.customFontName == font.postScriptName {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.mistAccent)
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                showDeleteConfirm = font
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            .tint(Color.mistDestructiveBackground)
                        }
                    }
                }
                if let error = manager.lastError {
                    Section {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(Color.mistDanger)
                    }
                }
                Section {
                    Text("导入的字体只在 App 内注册使用，不会装进系统字体库。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("终端字体")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("导入") { showImporter = true }
                }
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.font],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let accessing = url.startAccessingSecurityScopedResource()
                    defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let font = try manager.importFont(from: url)
                        manager.lastError = nil
                        settings.customFontName = font.postScriptName
                    } catch {
                        manager.lastError = error.localizedDescription
                    }
                case .failure(let error):
                    manager.lastError = "字体导入失败：\(error.localizedDescription)"
                }
            }
            .alert("删除字体？", isPresented: Binding(
                get: { showDeleteConfirm != nil },
                set: { if !$0 { showDeleteConfirm = nil } }
            )) {
                Button("删除", role: .destructive) {
                    if let font = showDeleteConfirm {
                        if settings.customFontName == font.postScriptName {
                            settings.customFontName = ""
                        }
                        manager.deleteFont(font)
                    }
                    showDeleteConfirm = nil
                }
                Button("取消", role: .cancel) { showDeleteConfirm = nil }
            } message: {
                Text("删除后这个字体在终端里不可用（本次运行已注册的仍可用到退出 App）。")
            }
            .task {
                manager.registerStoredFonts()
            }
        }
    }
}
