//  zzuu-ssh — 黑玻璃银白主题（与 App 图标统一）：颜色与卡片/背景样式
//  token 名沿用 mist*，避免改动各 View 调用方；取值已全部换成黑/银白灰阶，
//  语义色（成功/警告/危险）保留原色相，只去掉雾蓝。
import SwiftUI

extension Color {
    /// 十六进制初始化，例：Color(hex: 0x1C1C1F)
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }

    /// 浅色/深色自适应颜色（跟随系统外观实时切换）
    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(Color(hex: dark))
                : UIColor(Color(hex: light))
        })
    }

    /// 强调色：浅色石墨黑 #1C1C1F / 深色银白 #E9E9EE（与图标浮雕同色）
    static var mistAccent: Color { adaptive(light: 0x1C1C1F, dark: 0xE9E9EE) }
    /// 强调色底上的前景：浅色白 / 深色近黑（银白底配白字看不见，必须反转）
    static var mistOnAccent: Color { adaptive(light: 0xFFFFFF, dark: 0x111113) }
    /// 左滑按钮底色：浅色石墨黑 / 深色深灰 #2E2E34，白字可读。
    /// 深色全局 tint 是银白，左滑按钮默认拿 tint 当底会白底白字，
    /// 所以左滑按钮逐个显式 .tint(这个色)，删除按钮用 mistDestructiveBackground。
    static var mistSwipeBackground: Color { adaptive(light: 0x1C1C1F, dark: 0x2E2E34) }
    /// 破坏性按钮底色（左滑删除 / 确认安装）：深红，白字可读；
    /// mistDanger 深色值是提亮的浅红，只适合做前景色、不适合当底。
    static var mistDestructiveBackground: Color { adaptive(light: 0xC0392B, dark: 0xB03A34) }

    /// 页面渐变顶部：深色黑玻璃 #17171A / 浅色银白 #F4F4F6
    static var pageTop: Color { adaptive(light: 0xF4F4F6, dark: 0x17171A) }
    /// 页面渐变底部：深色纯黑 #000000 / 浅色银灰 #E9E9ED
    static var pageBottom: Color { adaptive(light: 0xE9E9ED, dark: 0x000000) }

    /// 卡片底色：深色 #1E1E22 / 浅色 #FAFAFC
    static var cardBackground: Color { adaptive(light: 0xFAFAFC, dark: 0x1E1E22) }

    /// 终端底色：#0B0B0D（近黑玻璃；终端始终深底，浅色模式下也一样）
    static var terminalBackground: Color { Color(hex: 0x0B0B0D) }

    /// 主文字：深色 #F2F2F5 / 浅色 #141416
    static var mistPrimaryText: Color { adaptive(light: 0x141416, dark: 0xF2F2F5) }
    /// 次级文字：深色 #A7A7B0 / 浅色 #5A5A61
    static var mistSecondaryText: Color { adaptive(light: 0x5A5A61, dark: 0xA7A7B0) }

    /// 语义色：成功——浅色 #337250 / 深色提亮 #5CB98A（深色底正文对比度，
    /// 第 5 轮审计 U-02：固定深色调在深底上只有约 2–3:1）。
    static var mistSuccess: Color { adaptive(light: 0x337250, dark: 0x5CB98A) }
    /// 语义色：警告——浅色 #936123 / 深色提亮 #D9A45B
    static var mistWarning: Color { adaptive(light: 0x936123, dark: 0xD9A45B) }
    /// 语义色：危险——浅色 #A54743 / 深色提亮 #D98A86
    static var mistDanger: Color { adaptive(light: 0xA54743, dark: 0xD98A86) }
    /// 语义色：信息——银灰，浅色 #5A5A61 / 深色 #C7C7CF（原雾蓝信息色已去蓝）
    static var mistInfo: Color { adaptive(light: 0x5A5A61, dark: 0xC7C7CF) }

    // MARK: 固定深底专用（第 9 轮对比度 H02/M02）
    // 终端铬（顶栏/横条/选区条/扩展栏）底色固定近黑、不随系统外观变，
    // 不能用 adaptive 的 mistAccent/mistDanger/mistWarning：浅色模式下
    // 它们是石墨黑/深红/深棕，压在 #0B0B0D 上对比度只有约 1.2–3.7:1。
    // 下面三个是固定提亮值（不分浅深），对 #0B0B0D 对比度均 >7:1；
    // 只许用在固定深底上，普通页面仍用 adaptive 版。
    /// 深底强调前景：银白 #E9E9EE（与 mistAccent 深色值同色，固定不翻转）
    static var mistAccentOnDark: Color { Color(hex: 0xE9E9EE) }
    /// 深底危险前景：提亮红 #E88F89（只做前景；当底仍用 mistDestructiveBackground）
    static var mistDangerOnDark: Color { Color(hex: 0xE88F89) }
    /// 深底警告前景：提亮琥珀 #E3B76B
    static var mistWarningOnDark: Color { Color(hex: 0xE3B76B) }

}

extension View {
    /// 黑玻璃卡片：squircle continuous 圆角 16、近黑实色底（cardBackground）
    /// + 银白发丝描边 + 轻阴影。与预览图对齐：以前用 ultraThinMaterial，
    /// 在纯黑页面上会被系统材质提亮成灰色扁平卡，与黑玻璃预览不符，
    /// 所以改实色近黑底，描边提亮到 0.14 勾出玻璃边缘。
    func mistGlassCard() -> some View {
        self
            .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 2)
    }

    /// 页面背景：pageTop → pageBottom 竖向渐变铺满全屏
    func mistBackground() -> some View {
        self.background {
            LinearGradient(
                colors: [Color.pageTop, Color.pageBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        }
    }
}
