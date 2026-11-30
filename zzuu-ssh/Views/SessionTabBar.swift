//  zzuu-ssh — 会话 tab 条：各会话标题 + 关闭按钮 + 返回列表
//
//  手势归属（v2 定好的分工）：切会话的左右滑手势只挂在这条 tab 条上，
//  终端页内的滑动手势归终端功能工人；容器不在终端区域上加任何手势，
//  两边不抢。条上没有 ScrollView：横向滚动的手势会跟切 tab 的滑动冲突，
//  tab 多了先挤一挤（标题截断），滚动以后再说。
import SwiftUI

struct SessionTabBar: View {
    @Environment(TerminalSessionStore.self) private var store

    /// 正在重连的会话 id（容器传进来，tab 上显示转圈）。
    var connectingID: UUID?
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
                .foregroundStyle(Color.mistAccent)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回服务器列表")

            HStack(spacing: 6) {
                ForEach(store.sessions) { session in
                    tabItem(session)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(hex: 0x1C1F28))
        .simultaneousGesture(swipeGesture)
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
                    if connectingID == session.id {
                        ProgressView()
                            .scaleEffect(0.6)
                            .tint(.white)
                    } else if isDisconnected {
                        Image(systemName: "wifi.slash")
                            .font(.caption2)
                            .foregroundStyle(Color.mistWarning)
                    }
                    Text(session.title)
                        .font(.subheadline)
                        .lineLimit(1)
                        .foregroundStyle(isActive ? Color.white : Color.white.opacity(0.55))
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isDisconnected ? "\(session.title)，已断开" : session.title)

            Button {
                store.close(id: session.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(Color.white.opacity(0.55))
                    .padding(4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭 \(session.title)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isActive ? Color.white.opacity(0.12) : Color.white.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isActive ? Color.mistAccent.opacity(0.6) : Color.clear,
                    lineWidth: 1
                )
        )
    }

    // MARK: - 左右滑切会话（只在 tab 条上，终端区域不挂手势）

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
