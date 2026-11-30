//  zzuu-ssh — App 设置：字号与外观，UserDefaults 持久化，由 App 持有注入
import SwiftUI

/// 外观模式
enum Appearance: String, Codable, CaseIterable {
    case system
    case light
    case dark

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// 终端键盘外观（U31）：深色终端配深色键盘
enum TerminalKeyboardAppearance: String, Codable, CaseIterable {
    case system
    case dark
    case light

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .dark: return "深色"
        case .light: return "浅色"
        }
    }
}

/// 终端安全区布局模式（U32）
enum TerminalSafeAreaMode: String, Codable, CaseIterable {
    /// 尊重安全区：灵动岛 / 刘海不遮字
    case fit
    /// 填满全屏：终端铺到屏幕边缘
    case fill

    var label: String {
        switch self {
        case .fit: return "安全适配"
        case .fill: return "填满"
        }
    }
}

/// 光标形状（U4）：闪烁由 cursorBlink 单独控制
enum TerminalCursorShape: String, Codable, CaseIterable {
    case block
    case bar
    case underline

    var label: String {
        switch self {
        case .block: return "块"
        case .bar: return "竖线"
        case .underline: return "下划线"
        }
    }
}

/// 扩展栏按键（F19）：顺序与显示/隐藏可自定义，存 UserDefaults。
/// 注意：SwiftTerm 自带的 TerminalAccessory 是写死布局（setupUI 里硬编码），
/// 没有公开的增删改键 API，所以 v2 用自己的 CustomAccessoryBar 替换
/// inputAccessoryView（TerminalView.inputAccessoryView 是公开可写的）。
enum AccessoryKey: String, Codable, CaseIterable, Identifiable {
    case esc
    case ctrl
    case alt
    case tab
    case tilde
    case pipe
    case slash
    case dash
    case f1
    case f2
    case f3
    case f4
    case f5
    case f6
    case f7
    case f8
    case f9
    case f10
    case left
    case down
    case up
    case right
    /// 打开代码片段选择器
    case snippets
    /// 收起键盘
    case hideKeyboard

    var id: String { rawValue }

    /// 修饰键（U2 粘滞）：点一下锁定，再点一下解锁；Esc 不粘滞
    var isModifier: Bool {
        self == .ctrl || self == .alt
    }

    var title: String {
        switch self {
        case .esc: return "esc"
        case .ctrl: return "ctrl"
        case .alt: return "alt"
        case .tab: return "tab"
        case .tilde: return "~"
        case .pipe: return "|"
        case .slash: return "/"
        case .dash: return "-"
        case .f1: return "F1"
        case .f2: return "F2"
        case .f3: return "F3"
        case .f4: return "F4"
        case .f5: return "F5"
        case .f6: return "F6"
        case .f7: return "F7"
        case .f8: return "F8"
        case .f9: return "F9"
        case .f10: return "F10"
        case .left, .down, .up, .right: return ""
        case .snippets: return "片段"
        case .hideKeyboard: return ""
        }
    }

    /// 方向键 / 收键盘用图标，其余用文字
    var systemImage: String? {
        switch self {
        case .left: return "arrow.left"
        case .down: return "arrow.down"
        case .up: return "arrow.up"
        case .right: return "arrow.right"
        case .hideKeyboard: return "keyboard.chevron.compact.down"
        default: return nil
        }
    }

    /// 默认扩展栏：v1 自带栏的全部按键 + 片段入口（顺序与 v1 一致）
    static var `default`: [AccessoryKey] {
        [.esc, .ctrl, .alt, .tab, .tilde, .pipe, .slash, .dash,
         .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10,
         .left, .down, .up, .right, .snippets]
    }
}

/// 粗体模式（U25）：自动 = 跟终端程序走；强制开/关 = 覆盖程序请求。
enum TerminalBoldMode: String, Codable, CaseIterable {
    case auto
    case forcedOn
    case forcedOff

    var label: String {
        switch self {
        case .auto: return "自动"
        case .forcedOn: return "强制开启"
        case .forcedOff: return "强制关闭"
        }
    }
}

/// 终端样式预设（U23）只是 id 串，预设本体在 TerminalThemeService.swift
/// 的 TerminalStylePresetStore 里；这里只存当前选中的预设 id。
/// 只有两个轻量 UserDefaults 读操作，启动路径上无重活。
@Observable
final class AppSettings {
    private static let fontSizeKey = "zzuu-ssh.fontSize"
    private static let appearanceKey = "zzuu-ssh.appearance"
    private static let fullscreenKey = "zzuu-ssh.terminalFullscreen"
    private static let keyboardAppearanceKey = "zzuu-ssh.keyboardAppearance"
    private static let safeAreaModeKey = "zzuu-ssh.terminalSafeArea"
    private static let cursorShapeKey = "zzuu-ssh.cursorShape"
    private static let cursorBlinkKey = "zzuu-ssh.cursorBlink"
    private static let cursorColorKey = "zzuu-ssh.cursorColorHex"
    private static let accessoryKeysKey = "zzuu-ssh.accessoryKeys"
    // v3（终端工人加，只加新项，不动现有逻辑）
    private static let terminalThemeIDKey = "zzuu-ssh.terminalThemeID"
    private static let stylePresetIDKey = "zzuu-ssh.stylePresetID"
    private static let boldModeKey = "zzuu-ssh.terminalBoldMode"
    private static let boldAsBrightKey = "zzuu-ssh.terminalBoldAsBright"
    private static let terminalPaddingKey = "zzuu-ssh.terminalPadding"
    private static let customFontNameKey = "zzuu-ssh.terminalFontName"
    private static let anonymizeScreenshotsKey = "zzuu-ssh.anonymizeScreenshots"
    /// 远端剪贴板（OSC 52）：默认关（第 3 轮审计 S-01/S-02）。
    private static let allowRemoteClipboardKey = "zzuu-ssh.allowRemoteClipboard"

    /// 终端字号，默认 14，范围 10...24
    var fontSize: Double {
        didSet {
            // 夹到 10...24 再存（只在越界时回写一次，不会无限递归）
            let clamped = min(24, max(10, fontSize))
            if clamped != fontSize {
                fontSize = clamped
                return
            }
            UserDefaults.standard.set(fontSize, forKey: Self.fontSizeKey)
        }
    }

    /// 外观，默认跟随系统
    var appearance: Appearance {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: Self.appearanceKey)
        }
    }

    /// 终端全屏沉浸（U1）：true 时终端页藏自己的顶栏；
    /// Tab 栏的隐藏由会话容器读这个值做（见 TerminalPageView 的约定）。
    var isTerminalFullscreen: Bool {
        didSet {
            UserDefaults.standard.set(isTerminalFullscreen, forKey: Self.fullscreenKey)
        }
    }

    /// 键盘外观（U31），默认跟随系统
    var keyboardAppearance: TerminalKeyboardAppearance {
        didSet {
            UserDefaults.standard.set(keyboardAppearance.rawValue, forKey: Self.keyboardAppearanceKey)
        }
    }

    /// 终端安全区布局（U32），默认安全适配
    var safeAreaMode: TerminalSafeAreaMode {
        didSet {
            UserDefaults.standard.set(safeAreaMode.rawValue, forKey: Self.safeAreaModeKey)
        }
    }

    /// 光标形状（U4），默认块
    var cursorShape: TerminalCursorShape {
        didSet {
            UserDefaults.standard.set(cursorShape.rawValue, forKey: Self.cursorShapeKey)
        }
    }

    /// 光标闪烁（U4），默认开
    var cursorBlink: Bool {
        didSet {
            UserDefaults.standard.set(cursorBlink, forKey: Self.cursorBlinkKey)
        }
    }

    /// 光标颜色 16 进制（U4），"" = 跟随终端前景色（默认白）
    var cursorColorHex: String {
        didSet {
            UserDefaults.standard.set(cursorColorHex, forKey: Self.cursorColorKey)
        }
    }

    /// 扩展栏按键（F19）：顺序 + 显示/隐藏，JSON 存 UserDefaults
    var accessoryKeys: [AccessoryKey] {
        didSet {
            if let data = try? JSONEncoder().encode(accessoryKeys) {
                UserDefaults.standard.set(data, forKey: Self.accessoryKeysKey)
            }
        }
    }

    // MARK: - v3 终端主题 / 字体 / 样式（只加新项）

    /// 当前终端配色主题 id（TerminalThemeService.builtins 里的 id，默认 mist-dark）。
    var terminalThemeID: String {
        didSet { UserDefaults.standard.set(terminalThemeID, forKey: Self.terminalThemeIDKey) }
    }

    /// 当前样式预设 id（U23，默认 "default"）。
    var stylePresetID: String {
        didSet { UserDefaults.standard.set(stylePresetID, forKey: Self.stylePresetIDKey) }
    }

    /// 粗体模式（U25），默认自动。
    var terminalBoldMode: TerminalBoldMode {
        didSet { UserDefaults.standard.set(terminalBoldMode.rawValue, forKey: Self.boldModeKey) }
    }

    /// 粗体当亮色（U25）：粗体文字用调色板的亮色画，默认开。
    var boldAsBright: Bool {
        didSet { UserDefaults.standard.set(boldAsBright, forKey: Self.boldAsBrightKey) }
    }

    /// 终端内边距（U24）：文字离屏幕边的留白，0...16pt，默认 0（保持 v2 布局不变）。
    var terminalPadding: Double {
        didSet {
            let clamped = min(16, max(0, terminalPadding))
            if clamped != terminalPadding { terminalPadding = clamped; return }
            UserDefaults.standard.set(terminalPadding, forKey: Self.terminalPaddingKey)
        }
    }

    /// 自定义终端字体（PostScript 名，"" = 系统等宽默认字体）。
    /// 字体文件本身由 TerminalFontManager 管（Documents/Fonts）。
    var customFontName: String {
        didSet { UserDefaults.standard.set(customFontName, forKey: Self.customFontNameKey) }
    }

    /// 截图匿名化（U28）：开时 App 内分享终端内容/截图文本把主机名、
    /// 用户名替换成 ***。默认开（第 3 轮审计 S-10：录制文件是明文，
    /// 输出里常带令牌/连接串，分享前默认先匿名化一次）。
    /// 限制：系统截屏（电源键+音量键）拦截不到，只能处理 App 内分享流程，
    /// 见 ScreenshotAnonymizer 的注释；且只替换主机名/用户名，
    /// 输出里的令牌/API 密钥仍会原样分享，分享前请自行检查。
    var anonymizeScreenshots: Bool {
        didSet { UserDefaults.standard.set(anonymizeScreenshots, forKey: Self.anonymizeScreenshotsKey) }
    }

    /// 远端剪贴板（OSC 52）：开时连接的服务器可通过 OSC 52 读写本机剪贴板；
    /// 关时远端既读不到也写不进。默认关（第 3 轮审计 S-01/S-02：远端静默读
    /// 剪贴板可偷走密码/令牌，是高危；写剪贴板也可能被利用来投毒）。
    var allowRemoteClipboard: Bool {
        didSet { UserDefaults.standard.set(allowRemoteClipboard, forKey: Self.allowRemoteClipboardKey) }
    }

    init() {
        let savedSize = UserDefaults.standard.double(forKey: Self.fontSizeKey)
        // double(forKey:) 取不到时返回 0，用 0 区分“没存过”
        self.fontSize = savedSize == 0 ? 14 : min(24, max(10, savedSize))
        let savedAppearance = UserDefaults.standard.string(forKey: Self.appearanceKey)
        self.appearance = Appearance(rawValue: savedAppearance ?? "") ?? .system
        self.isTerminalFullscreen = UserDefaults.standard.bool(forKey: Self.fullscreenKey)
        let savedKeyboard = UserDefaults.standard.string(forKey: Self.keyboardAppearanceKey)
        self.keyboardAppearance = TerminalKeyboardAppearance(rawValue: savedKeyboard ?? "") ?? .system
        let savedSafeArea = UserDefaults.standard.string(forKey: Self.safeAreaModeKey)
        self.safeAreaMode = TerminalSafeAreaMode(rawValue: savedSafeArea ?? "") ?? .fit
        let savedShape = UserDefaults.standard.string(forKey: Self.cursorShapeKey)
        self.cursorShape = TerminalCursorShape(rawValue: savedShape ?? "") ?? .block
        // bool(forKey:) 取不到时返回 false，用 object 检查是否存过
        self.cursorBlink = UserDefaults.standard.object(forKey: Self.cursorBlinkKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: Self.cursorBlinkKey)
        self.cursorColorHex = UserDefaults.standard.string(forKey: Self.cursorColorKey) ?? ""
        if let data = UserDefaults.standard.data(forKey: Self.accessoryKeysKey),
           let decoded = try? JSONDecoder().decode([AccessoryKey].self, from: data),
           !decoded.isEmpty {
            self.accessoryKeys = decoded
        } else {
            self.accessoryKeys = AccessoryKey.default
        }
        // v3 新项：读不到就用默认值。
        self.terminalThemeID = UserDefaults.standard.string(forKey: Self.terminalThemeIDKey) ?? "mist-dark"
        self.stylePresetID = UserDefaults.standard.string(forKey: Self.stylePresetIDKey) ?? "default"
        let savedBold = UserDefaults.standard.string(forKey: Self.boldModeKey)
        self.terminalBoldMode = TerminalBoldMode(rawValue: savedBold ?? "") ?? .auto
        self.boldAsBright = UserDefaults.standard.object(forKey: Self.boldAsBrightKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: Self.boldAsBrightKey)
        let savedPadding = UserDefaults.standard.double(forKey: Self.terminalPaddingKey)
        self.terminalPadding = min(16, max(0, savedPadding))
        self.customFontName = UserDefaults.standard.string(forKey: Self.customFontNameKey) ?? ""
        // 第 3 轮审计 S-10：默认开。bool(forKey:) 取不到返回 false，
        // 区分不了“没存过”和“显式关”，这里用 object(forKey:) 判：
        // 没存过 → 默认开；存过 → 按存的值来。
        self.anonymizeScreenshots = UserDefaults.standard.object(forKey: Self.anonymizeScreenshotsKey) as? Bool ?? true
        self.allowRemoteClipboard = UserDefaults.standard.bool(forKey: Self.allowRemoteClipboardKey)
    }

    /// 映射到 SwiftUI .colorScheme：跟随系统时为 nil
    var colorScheme: ColorScheme? {
        switch appearance {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}
