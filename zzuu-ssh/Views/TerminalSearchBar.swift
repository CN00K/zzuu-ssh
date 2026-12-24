//  zzuu-ssh — 终端内搜索条（F6）：放终端顶部，可收起
//
// 搜索走 SwiftTerm 原生 API（已核实，main 分支 TerminalViewSearch.swift）：
// TerminalView.findNext(_:options:scrollToResult:) / findPrevious /
// searchMatchSummary(_:options:limit:) / clearSearch()，
// 匹配行自动选区 + 滚动到可见，highlightsAllSearchMatches 全量高亮。
// 不用自己 tee 输出缓冲；匹配计数由 TerminalPageView 调 bridge 拿。
import SwiftUI

/// 纯展示的搜索条：状态归 TerminalPageView，动作全部回调出去。
struct TerminalSearchBar: View {
    @Binding var query: String
    @Binding var caseSensitive: Bool
    /// 当前匹配序号（1-based，0 = 无当前匹配）、总数；总数超 1000 时显示 1000+
    var matchIndex: Int
    var matchTotal: Int
    var totalCapped: Bool
    var onNext: () -> Void
    var onPrevious: () -> Void
    var onQueryChanged: () -> Void
    var onClose: () -> Void

    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.6))
            TextField("搜索终端内容", text: $query)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .foregroundColor(Color.mistPaperWhiteOnDark)
                .focused($fieldFocused)
                .onChange(of: query) { onQueryChanged() }
                .onSubmit { onNext() }
            if !query.isEmpty {
                Button {
                    query = ""
                    onQueryChanged()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.5))
                }
                .buttonStyle(.plain)
                // 第 5 轮 U-15：清空按钮补 label。
                .accessibilityLabel("清空搜索")
            }
            Text(countText)
                .font(.caption)
                .foregroundStyle(matchIndex == 0 ? Color.mistWarningOnDark : Color.mistPaperWhiteOnDark.opacity(0.7))
                .monospacedDigit()
                .lineLimit(1)
            Button("Aa", action: { caseSensitive.toggle(); onQueryChanged() })
                .font(.subheadline.weight(caseSensitive ? .bold : .regular))
                .foregroundStyle(caseSensitive ? Color.mistAccentOnDark : Color.mistPaperWhiteOnDark.opacity(0.7))
                .buttonStyle(.plain)
                .accessibilityLabel(caseSensitive ? "区分大小写：开" : "区分大小写：关")
            Button(action: onPrevious) {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.mistPaperWhiteOnDark)
            .disabled(query.isEmpty)
            // 第 5 轮 U-15：上/下一条/关闭补 label。
            .accessibilityLabel("上一个匹配")
            Button(action: onNext) {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.mistPaperWhiteOnDark)
            .disabled(query.isEmpty)
            .accessibilityLabel("下一个匹配")
            Button(action: onClose) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.7))
            .accessibilityLabel("关闭搜索")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        // 纸感搜索条：固定深墨卡底 + 发丝线，浅色终端主题下纸白字仍成立。
        .background(Color(hex: 0x171D18))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(hex: 0x2A332B)).frame(height: 0.5)
        }
        .onAppear { fieldFocused = true }
    }

    private var countText: String {
        if query.isEmpty { return "" }
        if matchTotal == 0 { return "无匹配" }
        return "\(matchIndex)/\(matchTotal)\(totalCapped ? "+" : "")"
    }
}
