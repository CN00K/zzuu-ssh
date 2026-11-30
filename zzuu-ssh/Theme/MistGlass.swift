//  zzuu-ssh — dsh-go 雾蓝玻璃主题：颜色与卡片/背景样式
import SwiftUI

extension Color {
    /// 十六进制初始化，例：Color(hex: 0x4B67B4)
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

    /// 强调色雾蓝：浅色 #4B67B4 / 深色 #97B1F0
    static var mistAccent: Color { adaptive(light: 0x4B67B4, dark: 0x97B1F0) }

    /// 页面渐变顶部：深色 #1D222C / 浅色 #EBF1FE
    static var pageTop: Color { adaptive(light: 0xEBF1FE, dark: 0x1D222C) }
    /// 页面渐变底部：深色 #1B1C23 / 浅色 #F6F7FC
    static var pageBottom: Color { adaptive(light: 0xF6F7FC, dark: 0x1B1C23) }

    /// 卡片底色：深色 #272C36 / 浅色 #EEF1F9
    static var cardBackground: Color { adaptive(light: 0xEEF1F9, dark: 0x272C36) }

    /// 终端底色：#1C1F28（不纯黑；终端始终深底，浅色模式下也一样）
    static var terminalBackground: Color { Color(hex: 0x1C1F28) }

    /// 主文字：深色 #E9EBF1 / 浅色 #1E232E
    static var mistPrimaryText: Color { adaptive(light: 0x1E232E, dark: 0xE9EBF1) }
    /// 次级文字：深色 #A7ADBA / 浅色 #4F5562
    static var mistSecondaryText: Color { adaptive(light: 0x4F5562, dark: 0xA7ADBA) }

    /// 语义色：成功——浅色 #337250 / 深色提亮 #5CB98A（深色底正文对比度，
    /// 第 5 轮审计 U-02：固定深色调在深底上只有约 2–3:1）。
    static var mistSuccess: Color { adaptive(light: 0x337250, dark: 0x5CB98A) }
    /// 语义色：警告——浅色 #936123 / 深色提亮 #D9A45B
    static var mistWarning: Color { adaptive(light: 0x936123, dark: 0xD9A45B) }
    /// 语义色：危险——浅色 #A54743 / 深色提亮 #D98A86
    static var mistDanger: Color { adaptive(light: 0xA54743, dark: 0xD98A86) }
    /// 语义色：信息——浅色 #2971A7 / 深色提亮 #6FA8C9
    static var mistInfo: Color { adaptive(light: 0x2971A7, dark: 0x6FA8C9) }
}

extension View {
    /// 雾蓝玻璃卡片：squircle continuous 圆角 16、玻璃质感 ultraThinMaterial +
    /// 发丝描边 + 轻阴影
    func mistGlassCard() -> some View {
        self
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(0.08), radius: 8, x: 0, y: 2)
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
