//  zzuu-ssh — 终端配色主题 + 样式预设（v3）
//
//  主题：背景 / 前景 / 光标 / 选中 / 16 色调色板。
//  U26：浅色主题必须有白底终端（mist-light / solarized-light 都是白底）。
//  U23：样式预设 = 主题 + 字体 + 字号 + 光标打包成一个命名样式，一键切换，
//  可导出分享（JSON）。
//  U25：粗体模式与“粗体当亮色”只是设置项（见 AppSettings.terminalBoldMode /
//  boldAsBright）——SwiftTerm 未见公开的粗体开关 API，本文件只把亮色放进
//  调色板（palette[8...15]）供以后接线；没有则该设置仅存档、
//  不假装生效。选中颜色已接线：SwiftTerm 有公开 API
//  selectedTextBackgroundColor（iOSTerminalView.swift），
//  在 TerminalPageView 的创建处与 applyTheme 里接上。
//  注意：本机无 Swift 工具链，未编译过；API 拿不准处已留注释，v3 CI 编译时核对。

import SwiftUI
import UIKit

// MARK: - 主题

/// 一个终端配色主题。颜色都存 6 位十六进制串（可带 #），方便 JSON 导出/导入。
struct TerminalTheme: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    /// true = 浅色主题（U26：浅色必须白底）。
    var isLight: Bool
    var backgroundHex: String
    var foregroundHex: String
    var cursorHex: String
    var selectionHex: String
    /// 16 色：0-7 正常色，8-15 亮色（U25 粗体当亮色时粗体用 8-15）。
    var palette: [String]

    var backgroundColor: Color { Color(hexString: backgroundHex) }
    var foregroundColor: Color { Color(hexString: foregroundHex) }
    var cursorColor: Color { Color(hexString: cursorHex) }
    var backgroundUIColor: UIColor { UIColor(Color(hexString: backgroundHex)) }
    var foregroundUIColor: UIColor { UIColor(Color(hexString: foregroundHex)) }
    var cursorUIColor: UIColor { UIColor(Color(hexString: cursorHex)) }
    var selectionUIColor: UIColor { UIColor(Color(hexString: selectionHex)) }

    /// 亮色（palette[8...15]），粗体当亮色时用。
    var brightPalette: [String] { Array(palette.dropFirst(8).prefix(8)) }
}

extension Color {
    /// "#RRGGBB" / "RRGGBB" → Color，非法时回落到白色。
    init(hexString: String) {
        let cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        let value = UInt32(cleaned, radix: 16) ?? 0xFFFFFF
        self.init(hex: value)
    }
}

enum TerminalThemeService {
    /// 内置主题：深色 4 套 + 浅色 2 套（浅色均为白底，U26）。
    static let builtins: [TerminalTheme] = [
        TerminalTheme(
            id: "mist-dark", name: "黑玻璃深色", isLight: false,
            backgroundHex: "0B0B0D", foregroundHex: "F2F2F5",
            cursorHex: "E9E9EE", selectionHex: "3A3A40",
            palette: ["0B0B0D", "A54743", "337250", "936123", "9A9AA3", "7A5EA8",
                      "8E8E96", "A7A7B0", "5A5A61", "D98A86", "6FA98C", "C49A5C",
                      "E9E9EE", "A88CC4", "C7C7CF", "F2F2F5"]
        ),
        TerminalTheme(
            id: "dracula", name: "Dracula", isLight: false,
            backgroundHex: "282A36", foregroundHex: "F8F8F2",
            cursorHex: "F8F8F2", selectionHex: "44475A",
            palette: ["21222C", "FF5555", "50FA7B", "F1FA8C", "BD93F9", "FF79C6",
                      "8BE9FD", "F8F8F2", "6272A4", "FF6E6E", "69FF94", "FFFFA5",
                      "D6ACFF", "FF92DF", "A4FFFF", "FFFFFF"]
        ),
        TerminalTheme(
            id: "solarized-dark", name: "Solarized 深色", isLight: false,
            backgroundHex: "002B36", foregroundHex: "839496",
            cursorHex: "93A1A1", selectionHex: "073642",
            palette: ["073642", "DC322F", "859900", "B58900", "268BD2", "D33682",
                      "2AA198", "EEE8D5", "002B36", "CB4B16", "586E75", "657B83",
                      "839496", "6C71C4", "93A1A1", "FDF6E3"]
        ),
        TerminalTheme(
            id: "gruvbox-dark", name: "Gruvbox 深色", isLight: false,
            backgroundHex: "282828", foregroundHex: "EBDBB2",
            cursorHex: "EBDBB2", selectionHex: "504945",
            palette: ["282828", "CC241D", "98971A", "D79921", "458588", "B16286",
                      "689D6A", "A89984", "928374", "FB4934", "B8BB26", "FABD2F",
                      "83A598", "D3869B", "8EC07C", "EBDBB2"]
        ),
        TerminalTheme(
            id: "mist-light", name: "银白浅色", isLight: true,
            backgroundHex: "FFFFFF", foregroundHex: "141416",
            cursorHex: "1C1C1F", selectionHex: "D8D8DE",
            palette: ["FFFFFF", "A54743", "337250", "936123", "5A5A61", "7A5EA8",
                      "6E6E76", "5A5A61", "8A8A92", "C96A65", "4E9A6E", "B98A3E",
                      "1C1C1F", "6B4E92", "3A3A40", "141416"]
        ),
        TerminalTheme(
            id: "solarized-light", name: "Solarized 浅色", isLight: true,
            backgroundHex: "FDF6E3", foregroundHex: "657B83",
            cursorHex: "586E75", selectionHex: "EEE8D5",
            palette: ["073642", "DC322F", "859900", "B58900", "268BD2", "D33682",
                      "2AA198", "EEE8D5", "002B36", "CB4B16", "586E75", "657B83",
                      "839496", "6C71C4", "93A1A1", "FDF6E3"]
        ),
    ]

    /// 按 id 取主题，找不到回落到黑玻璃深色（不 crash、不返回 nil）。
    static func theme(id: String) -> TerminalTheme {
        builtins.first(where: { $0.id == id }) ?? builtins[0]
    }
}

// MARK: - 样式预设（U23）

/// 样式预设：主题 + 字体 + 字号 + 光标形状/闪烁/颜色，打包成一个命名样式。
struct TerminalStylePreset: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var themeID: String
    /// 自定义字体 PostScript 名，"" = 系统等宽默认字体。
    var fontName: String
    var fontSize: Double
    var cursorShape: TerminalCursorShape
    var cursorBlink: Bool
    var cursorColorHex: String
    /// true = 用户自建的预设（可删）；false = 内置（不可删）。
    var isCustom: Bool

    /// 导出分享用的 JSON（pretty printed，文件名由调用方定）。
    func exportJSON() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(self)
    }

    static func importJSON(_ data: Data) -> TerminalStylePreset? {
        try? JSONDecoder().decode(TerminalStylePreset.self, from: data)
    }
}

/// 预设仓库：内置“默认 / 演示”+ 用户自建（UserDefaults JSON 存）。
/// 注意：本类不持有 AppSettings；应用预设时由调用方把字段写回 settings
///（见 apply(_:to:)），这样预设与设置页互不耦合。
@Observable
final class TerminalStylePresetStore {
    static let shared = TerminalStylePresetStore()

    private static let customPresetsKey = "zzuu-ssh.stylePresets.custom"

    private(set) var customPresets: [TerminalStylePreset] = []

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.customPresetsKey),
           let decoded = try? JSONDecoder().decode([TerminalStylePreset].self, from: data) {
            customPresets = decoded
        }
    }

    /// 内置预设：默认（黑玻璃深色 + 系统字体 14）与演示（银白浅色白底 + 16 号字）。
    static var builtins: [TerminalStylePreset] {
        [
            TerminalStylePreset(
                id: "default", name: "默认", themeID: "mist-dark",
                fontName: "", fontSize: 14,
                cursorShape: .block, cursorBlink: true, cursorColorHex: "",
                isCustom: false
            ),
            TerminalStylePreset(
                id: "demo", name: "演示", themeID: "mist-light",
                fontName: "", fontSize: 16,
                cursorShape: .block, cursorBlink: true, cursorColorHex: "",
                isCustom: false
            ),
        ]
    }

    var allPresets: [TerminalStylePreset] { Self.builtins + customPresets }

    func preset(id: String) -> TerminalStylePreset? {
        allPresets.first(where: { $0.id == id })
    }

    /// 把当前设置存成一个自定义预设（名字由调用方给）。
    @discardableResult
    func saveCurrentAsPreset(name: String, settings: AppSettings) -> TerminalStylePreset {
        let preset = TerminalStylePreset(
            id: UUID().uuidString, name: name,
            themeID: settings.terminalThemeID,
            fontName: settings.customFontName,
            fontSize: settings.fontSize,
            cursorShape: settings.cursorShape,
            cursorBlink: settings.cursorBlink,
            cursorColorHex: settings.cursorColorHex,
            isCustom: true
        )
        customPresets.append(preset)
        persist()
        return preset
    }

    /// 导入一个 JSON 预设（导入后 id 换新，避免与已有预设撞 id）。
    func importPreset(_ preset: TerminalStylePreset) {
        var copy = preset
        copy.id = UUID().uuidString
        copy.isCustom = true
        customPresets.append(copy)
        persist()
    }

    func deletePreset(id: String) {
        customPresets.removeAll(where: { $0.id == id })
        persist()
    }

    /// 一键应用预设：主题 / 字体 / 字号 / 光标一次性写回 settings，
    /// TerminalPageView 的 updateUIView 下一帧即生效（改 TerminalView 颜色属性）。
    func apply(_ preset: TerminalStylePreset, to settings: AppSettings) {
        settings.terminalThemeID = preset.themeID
        settings.customFontName = preset.fontName
        settings.fontSize = preset.fontSize
        settings.cursorShape = preset.cursorShape
        settings.cursorBlink = preset.cursorBlink
        settings.cursorColorHex = preset.cursorColorHex
        settings.stylePresetID = preset.id
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(customPresets) {
            UserDefaults.standard.set(data, forKey: Self.customPresetsKey)
        }
    }
}
