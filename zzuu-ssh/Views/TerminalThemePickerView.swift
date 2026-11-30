//  zzuu-ssh — 终端主题选择器（v3，终端页内用，不放设置页）
//
//  一页里管四件事：配色主题切换（立即生效）、样式预设（U23，一键切换 +
//  导出分享 JSON）、粗体模式（U25，三档 + 粗体当亮色）、内边距（U24，0–16pt）。
//  注意：本机无 Swift 工具链，未编译过；API 拿不准处已留注释，v3 CI 编译时核对。

import SwiftUI
import UniformTypeIdentifiers

struct TerminalThemePickerView: View {
    @Environment(AppSettings.self) private var settings
    @State private var presetStore = TerminalStylePresetStore.shared
    @State private var newPresetName = ""
    @State private var showSavePreset = false
    @State private var showFontPicker = false
    @State private var exportPreset: TerminalStylePreset?
    @State private var exportURL: URL?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("配色主题") {
                    ForEach(TerminalThemeService.builtins) { theme in
                        Button {
                            settings.terminalThemeID = theme.id
                        } label: {
                            HStack(spacing: 12) {
                                // 主题色板小样：背景块 + 前景字 + 亮色点。
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(theme.backgroundColor)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5)
                                    )
                                    .frame(width: 44, height: 28)
                                    .overlay(
                                        Text("Aa")
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundStyle(theme.foregroundColor)
                                    )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(theme.name)
                                        .foregroundStyle(Color.mistPrimaryText)
                                    Text(theme.isLight ? "浅色 · 白底终端" : "深色")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if settings.terminalThemeID == theme.id {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.mistAccent)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section("样式预设（U23）") {
                    ForEach(presetStore.allPresets) { preset in
                        HStack {
                            Button {
                                presetStore.apply(preset, to: settings)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preset.name)
                                        .foregroundStyle(Color.mistPrimaryText)
                                    Text("\(TerminalThemeService.theme(id: preset.themeID).name) · \(Int(preset.fontSize))pt")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            Spacer()
                            if settings.stylePresetID == preset.id {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.mistAccent)
                            }
                            Menu {
                                Button("导出分享（JSON）") {
                                    exportPreset = preset
                                    exportURL = Self.makeExportURL(for: preset)
                                }
                                if preset.isCustom {
                                    Button("删除", role: .destructive) {
                                        presetStore.deletePreset(id: preset.id)
                                        if settings.stylePresetID == preset.id {
                                            settings.stylePresetID = "default"
                                        }
                                    }
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .foregroundStyle(.secondary)
                            }
                            // (第 16 轮 N01) Menu 的 label 加在 Menu 本体上，里面的
                            // 条目本来就有文字，不再加。
                            .accessibilityLabel("预设菜单")
                            .buttonStyle(.plain)
                        }
                    }
                    Button {
                        showSavePreset = true
                    } label: {
                        Label("把当前样式存为预设", systemImage: "plus")
                    }
                }

                Section("字体") {
                    Button {
                        showFontPicker = true
                    } label: {
                        HStack {
                            Text("终端字体")
                                .foregroundStyle(Color.mistPrimaryText)
                            Spacer()
                            Text(settings.customFontName.isEmpty ? "系统等宽" : settings.customFontName)
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }

                Section("粗体（U25）") {
                    Picker("粗体模式", selection: Binding(
                        get: { settings.terminalBoldMode },
                        set: { settings.terminalBoldMode = $0 }
                    )) {
                        ForEach(TerminalBoldMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    Toggle("粗体当亮色", isOn: Binding(
                        get: { settings.boldAsBright },
                        set: { settings.boldAsBright = $0 }
                    ))
                    Text("粗体开关依赖 SwiftTerm 的公开 API，v3 CI 核对后再接线；亮色已放进主题调色板（8–15 位）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("内边距（U24）") {
                    HStack {
                        Text("文字离屏幕边的留白")
                        Spacer()
                        Text("\(Int(settings.terminalPadding))pt")
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: Binding(
                        get: { settings.terminalPadding },
                        set: { settings.terminalPadding = $0 }
                    ), in: 0...16, step: 1) {
                        // (第 16 轮 N02) 滑块补 label 闭包（照设置页字体滑块的写法）。
                        Text("终端内边距")
                    }
                }
            }
            .navigationTitle("终端样式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert("存为预设", isPresented: $showSavePreset) {
                TextField("预设名字", text: $newPresetName)
                Button("保存") {
                    let name = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    let preset = presetStore.saveCurrentAsPreset(name: name, settings: settings)
                    settings.stylePresetID = preset.id
                    newPresetName = ""
                }
                Button("取消", role: .cancel) { newPresetName = "" }
            } message: {
                Text("把当前主题、字体、字号、光标打包成一个命名样式。")
            }
            .sheet(isPresented: $showFontPicker) {
                TerminalFontPickerView()
            }
            .sheet(item: $exportPreset) { preset in
                // ShareLink 要一个文件 URL：导出文件写进临时目录，分享完由系统清理。
                // 注意：sheet(item:) 要求 Identifiable，TerminalStylePreset 已是。
                if let url = exportURL {
                    ShareSheetView(activityItems: [url])
                } else {
                    Text("导出失败：写不出 JSON 文件")
                }
            }
        }
    }

    /// 预设导出文件：写临时目录，文件名带预设名（非法字符换成 _）。
    private static func makeExportURL(for preset: TerminalStylePreset) -> URL? {
        guard let data = preset.exportJSON() else { return nil }
        let safeName = preset.name
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined(separator: "_")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("zzuu-ssh-style-\(safeName).json")
        do {
            try data.write(to: url, options: [.atomic])
            return url
        } catch {
            return nil
        }
    }
}

// MARK: - 分享 sheet（UIActivityViewController 包装）

/// ShareLink 只能分享 URL / 文本等少数类型；这里直接用
/// UIActivityViewController，JSON 文件 URL 分享最稳。
/// 注意：UIViewControllerRepresentable 的 make/update 签名以 UIKit 为准，
/// v3 CI 编译时核对。
/// 回放页也用它，所以不标 private（同一模块内共享）。
struct ShareSheetView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
