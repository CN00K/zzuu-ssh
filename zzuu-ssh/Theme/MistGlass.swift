//  zzuu-ssh — 纸感主题（与 zzuu.me / fx.zzuu.me 同一套）：暖纸底、墨字、
//  鼠尾草强调、红橙只小面积点缀（编号/圆点/箭头/断开描边）、发丝线边框、
//  扁平纸卡（无玻璃、无渐变、无阴影堆砌）。
//  token 名沿用 mist*，避免改动各 View 调用方；语义色（成功/警告/危险）
//  与发行版品牌色保留原色相。
import SwiftUI

extension Color {
    /// 十六进制初始化，例：Color(hex: 0x161B18)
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

    /// 强调色（鼠尾草）：浅色深鼠尾草 #4E6B4A（暖纸底上对比度约 5.5:1，
    /// 纸白字压上去约 5.8:1）/ 深色浅鼠尾草 #A9C6A4（深墨底上约 9.9:1）。
    static var mistAccent: Color { adaptive(light: 0x4E6B4A, dark: 0xA9C6A4) }
    /// 强调色底上的前景：浅色纸白 #FCFBF7 / 深色深墨 #101613
    ///（浅鼠尾草底配纸白字看不见，必须反转）。
    static var mistOnAccent: Color { adaptive(light: 0xFCFBF7, dark: 0x101613) }
    /// 纸感红橙（只小面积：页眉编号/圆点/箭头/断开描边）：
    /// 浅色 #B8431F（#D9532B 的加深版，暖纸底上约 5.0:1，小字也够读）/
    /// 深色 #E06A42（深墨底上约 5.5:1）。
    static var mistPaperRedOrange: Color { adaptive(light: 0xB8431F, dark: 0xE06A42) }
    /// 左滑按钮底色：深墨绿 #2F4633（两模式同值），纸白字对比度约 9.5:1。
    /// 深色全局 tint 是浅鼠尾草，左滑按钮默认拿 tint 当底会浅底白字，
    /// 所以左滑按钮逐个显式 .tint(这个色)，删除按钮用 mistDestructiveBackground。
    static var mistSwipeBackground: Color { adaptive(light: 0x2F4633, dark: 0x2F4633) }
    /// 破坏性按钮底色（左滑删除 / 确认安装）：深红，白字可读；
    /// mistDanger 深色值是提亮的浅红，只适合做前景色、不适合当底。
    static var mistDestructiveBackground: Color { adaptive(light: 0xC0392B, dark: 0xB03A34) }

    /// 页面底色（扁平实色，不做渐变）：浅色暖纸 #F7F6F0 / 深色深墨绿黑 #101613。
    /// pageTop/pageBottom 两名沿用旧调用，取值相同 = 纯色纸面。
    static var pageTop: Color { adaptive(light: 0xF7F6F0, dark: 0x101613) }
    static var pageBottom: Color { adaptive(light: 0xF7F6F0, dark: 0x101613) }

    /// 卡片底色：浅色纸白 #FCFBF7 / 深色 #171D18
    static var cardBackground: Color { adaptive(light: 0xFCFBF7, dark: 0x171D18) }
    /// 次级纸面（胶囊/芯片/输入槽）：浅色 #F1EFE6 / 深色 #1C241E
    static var mistMutedBackground: Color { adaptive(light: 0xF1EFE6, dark: 0x1C241E) }
    /// 发丝线边框：浅色 #D8D2C4 / 深色 #2A332B
    static var mistHairline: Color { adaptive(light: 0xD8D2C4, dark: 0x2A332B) }

    /// 终端底色：#0B0F0C（近黑墨绿；终端始终深底，浅色模式下也一样）
    static var terminalBackground: Color { Color(hex: 0x0B0F0C) }

    /// 主文字：浅色墨字 #161B18 / 深色纸白 #F2F0E9
    static var mistPrimaryText: Color { adaptive(light: 0x161B18, dark: 0xF2F0E9) }
    /// 次级文字：浅色灰墨 #5A655E（暖纸底上约 5.6:1）/
    /// 深色 #A8B3A8（深墨底上约 8.4:1）
    static var mistSecondaryText: Color { adaptive(light: 0x5A655E, dark: 0xA8B3A8) }

    /// 语义色：成功——浅色 #337250 / 深色提亮 #5CB98A。
    static var mistSuccess: Color { adaptive(light: 0x337250, dark: 0x5CB98A) }
    /// 语义色：警告——浅色 #936123 / 深色提亮 #D9A45B
    static var mistWarning: Color { adaptive(light: 0x936123, dark: 0xD9A45B) }
    /// 语义色：危险——浅色 #A54743 / 深色提亮 #D98A86
    static var mistDanger: Color { adaptive(light: 0xA54743, dark: 0xD98A86) }
    /// 语义色：信息——灰墨，浅色 #5A655E / 深色 #A8B3A8（与次级文字同色）
    static var mistInfo: Color { adaptive(light: 0x5A655E, dark: 0xA8B3A8) }

    // MARK: 固定深底专用（终端铬/横条/选区条/扩展栏）
    // 终端铬底色固定近黑墨绿、不随系统外观变，不能用 adaptive 的
    // mistAccent/mistDanger/mistWarning：浅色模式下它们是深鼠尾草/深红/深棕，
    // 压在 #0B0F0C 上对比度不够。下面是固定提亮值（不分浅深），
    // 对 #0B0F0C 对比度均 >5.5:1；只许用在固定深底上，普通页面仍用 adaptive 版。
    /// 深底强调前景：浅鼠尾草 #A9C6A4（与 mistAccent 深色值同色，固定不翻转）
    static var mistAccentOnDark: Color { Color(hex: 0xA9C6A4) }
    /// 深底红橙前景：#E06A42（断开描边/编号，固定不翻转）
    static var mistPaperRedOrangeOnDark: Color { Color(hex: 0xE06A42) }
    /// 深底危险前景：提亮红 #E88F89（只做前景；当底仍用 mistDestructiveBackground）
    static var mistDangerOnDark: Color { Color(hex: 0xE88F89) }
    /// 深底警告前景：提亮琥珀 #E3B76B
    static var mistWarningOnDark: Color { Color(hex: 0xE3B76B) }
    /// 深底纸白字：#F2F0E9（固定不翻转）
    static var mistPaperWhiteOnDark: Color { Color(hex: 0xF2F0E9) }
}

extension Font {
    /// 纸感衬线标题（编辑式大标题/服务器名）。
    static func paperSerif(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }
    /// 编辑式等宽小标签（页眉/小节英文标签，调用方配 tracking 拉开字距）。
    static func paperMonoLabel(_ size: CGFloat = 11) -> Font {
        .system(size: size, weight: .medium, design: .monospaced)
    }
}

/// 编辑式页眉：等宽大写小标签「ZZUU-SSH / SERVERS」+ 右侧红橙编号 + 发丝线。
/// onDark = true 时用固定深底配色（终端页），否则跟随系统外观（列表页）。
struct PaperMasthead: View {
    let label: String
    let number: String
    var onDark: Bool = false

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(.paperMonoLabel(12))
                    .tracking(2)
                    .foregroundStyle(onDark ? Color.mistPaperWhiteOnDark.opacity(0.85)
                                            : Color.mistPrimaryText)
                Spacer()
                Text(number)
                    .font(.paperMonoLabel(13))
                    .tracking(1)
                    .foregroundStyle(onDark ? Color.mistPaperRedOrangeOnDark
                                            : Color.mistPaperRedOrange)
            }
            Rectangle()
                .fill(onDark ? Color.mistPaperWhiteOnDark.opacity(0.22)
                             : Color.mistHairline)
                .frame(height: 0.5)
        }
        .accessibilityHidden(true)
    }
}

/// 小节头：英文等宽小标签在上、中文衬线标题在下，左侧红橙短线；
/// 右侧内容（胶囊/全部入口等）由调用方放进 trailing。
struct PaperSectionHeader<Trailing: View>: View {
    let english: String
    let chinese: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(english)
                    .font(.paperMonoLabel(10))
                    .tracking(2)
                    .foregroundStyle(Color.mistSecondaryText)
                Text(chinese)
                    .font(.paperSerif(22))
                    .foregroundStyle(Color.mistPrimaryText)
                Rectangle()
                    .fill(Color.mistPaperRedOrange)
                    .frame(width: 26, height: 2)
            }
            Spacer()
            trailing()
        }
    }
}

extension View {
    /// 纸感卡片：continuous 圆角 14、纸面实色底（cardBackground）
    /// + 发丝线描边，扁平无玻璃、无渐变、无阴影。
    func mistGlassCard() -> some View {
        self
            .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.mistHairline, lineWidth: 0.5)
            )
    }

    /// 页面背景：暖纸/深墨实色铺满全屏（纸面不做渐变）。
    func mistBackground() -> some View {
        self.background {
            Color.pageTop
                .ignoresSafeArea()
        }
    }
}
