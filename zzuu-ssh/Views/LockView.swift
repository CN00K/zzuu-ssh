//  zzuu-ssh — 锁屏页（v2 安全部分）：无参，纸感风格
//
// 接线约定：会话工人在 `BiometricLock.shared.isEnabled && !isUnlocked` 时
// 把 LockView() 盖在 App 入口上；解锁成功后 isUnlocked 翻 true，入口撤掉本页。
// 本页自己不判断开关、不跳页面，只调 unlock()。
import SwiftUI

struct LockView: View {
    @State private var lock = BiometricLock.shared

    var body: some View {
        VStack(spacing: 28) {
            Spacer()

            Image(systemName: "lock.fill")
                .font(.system(size: 56))
                .foregroundStyle(Color.mistAccent)
                .padding(28)
                .mistGlassCard()

            VStack(spacing: 8) {
                Text("zzuu-ssh 已锁定")
                    .font(.title2.bold())
                    .foregroundStyle(Color.mistPrimaryText)
                Text("使用\(lock.biometryLabel)解锁后继续")
                    .font(.subheadline)
                    .foregroundStyle(Color.mistSecondaryText)
            }

            Button {
                Task { await lock.unlock() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: lock.biometryIconName)
                    Text(lock.isUnlocking ? "正在识别…" : "轻触解锁")
                }
                .font(.headline)
                .frame(maxWidth: 280)
                .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(.mistAccent)
            .foregroundStyle(Color.mistOnAccent)  // 鼠尾草底配对字：浅色纸白字、深色深墨字
            .disabled(lock.isUnlocking)

            if lock.isUnlocking {
                ProgressView()
                    // 第 5 轮 U-26：解锁转圈补 label。
                    .accessibilityLabel("正在解锁")
            }

            if let message = lock.lastErrorMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(Color.mistDanger)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            Spacer()

            Text("识别失败不会退到密码解锁：\n请重试，或在系统设置里检查面容 / 指纹。")
                .font(.caption)
                .foregroundStyle(Color.mistSecondaryText)
                .multilineTextAlignment(.center)
                .padding(.bottom, 24)
        }
        .padding(.horizontal, 24)
        .mistBackground()
    }
}
