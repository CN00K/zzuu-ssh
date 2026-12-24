//  zzuu-ssh — 会话 tab 条：各会话标题 + 关闭按钮 + 返回列表
//
//  手势归属（v2 定好的分工）：切会话的左右滑手势挂在单个 tab 项上，
//  终端页内的滑动手势归终端功能工人；容器不在终端区域上加任何手势，
//  两边不抢。第 5 轮审计 U-05：tab 行原来是裸 HStack，多会话/大字号下
//  末尾 tab 被挤出屏幕点不到；改成横向 ScrollView（活动 tab 自动滚到
//  可见），左右滑手势随之移到单个 tab 项上——滚动与切 tab 会抢横向拖动，
//  这是已知取舍：短拖动走滚动，长滑（>60pt）走切 tab。
import SwiftUI

struct SessionTabBar: View {
    @Environment(TerminalSessionStore.self) private var store

    /// 正在重连的会话 id 集合（容器传进来，tab 上显示转圈）。
    var connectingIDs: Set<UUID> = []
    /// 回服务器列表：只把容器滑下去，不卸载、不关会话。
    var onBack: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onBack) {
                HStack(spacing: 2) {
                    Image(systemName: "chevron.left")
                    Text("服务器")
                }
                .font(.subheadline)
                .foregroundStyle(Color.mistAccentOnDark)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回服务器列表")

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(store.sessions) { session in
                            tabItem(session)
                                .id(session.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: store.activeSessionID) { _, id in
                    if let id {
                        withAnimation { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.terminalBackground)
    }

    // MARK: - 单个 tab：标题区点按切换，× 关 tab（两个独立按钮，不嵌套）

    private func tabItem(_ session: TerminalSessionStore.TerminalSession) -> some View {
        let isActive = session.id == store.activeSessionID
        let isDisconnected = session.dataSource == nil
        return HStack(spacing: 4) {
            Button {
                store.activate(id: session.id)
            } label: {
                HStack(spacing: 4) {
                    if connectingIDs.contains(session.id) {
                        ProgressView()
                            .scaleEffect(0.6)
                            .tint(Color.mistPaperWhiteOnDark)
                            // 第 5 轮 U-26：行内转圈补 label（旁边没有文字说明）。
                            .accessibilityLabel("正在重连")
                    } else if isDisconnected {
                        Image(systemName: "wifi.slash")
                            .font(.caption2)
                            .foregroundStyle(Color.mistWarningOnDark)
                    }
                    Text(session.title)
                        .font(.subheadline)
                        .lineLimit(1)
                        .foregroundStyle(isActive ? Color.mistPaperWhiteOnDark : Color.mistPaperWhiteOnDark.opacity(0.55))
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isDisconnected ? "\(session.title)，已断开" : session.title)

            Button {
                store.close(id: session.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(Color.mistPaperWhiteOnDark.opacity(0.55))
                    .padding(4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭 \(session.title)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isActive ? Color.mistAccentOnDark.opacity(0.18) : Color.mistPaperWhiteOnDark.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isActive ? Color.mistAccentOnDark.opacity(0.6) : Color.clear,
                    lineWidth: 1
                )
        )
        // 第 5 轮 U-05：左右滑切会话改挂单个 tab 项（原先挂整条 tab 条，
        // 与横向 ScrollView 的滚动抢手势，整条挂法已不可用）。
        .simultaneousGesture(swipeGesture)
    }

    // MARK: - 左右滑切会话（只在 tab 项上，终端区域不挂手势）

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 30, coordinateSpace: .local)
            .onEnded { value in
                // 只认横滑（纵向分量大的是误触，不管）。
                guard abs(value.translation.width) > 60,
                      abs(value.translation.width) > abs(value.translation.height)
                else { return }
                if value.translation.width < 0 {
                    store.activateNext()
                } else {
                    store.activatePrevious()
                }
            }
    }
}
