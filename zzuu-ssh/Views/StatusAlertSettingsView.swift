//  zzuu-ssh — 状态告警设置（v4）：阈值开关 + 通知授权 + 告警记录
//
//  阈值设置（CPU / 内存 / 磁盘各一个开关 + 数值，默认 90 / 90 / 85）
//  直接写 StatusAlertService.shared（UserDefaults 持久化，见该文件）。
//  后台检查受系统限制，不保证准时——这句写在界面上，不夸大。
//  通知被拒时只在 App 内横条提示：本页顶部读 shared.latestInAppAlert 展示。

import SwiftUI

struct StatusAlertSettingsView: View {
    @Bindable private var alerts = StatusAlertService.shared

    var body: some View {
        Form {
            if let inAppAlert = alerts.latestInAppAlert {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.mistWarning)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(inAppAlert.summary)
                                .font(.subheadline)
                            Text("通知未授权，这条只在 App 内提示，未推送到系统通知。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("知道了") {
                            alerts.dismissInAppAlert()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                } header: {
                    Text("App 内提醒")
                }
            }

            Section {
                thresholdRow(
                    title: "CPU",
                    isOn: $alerts.cpuEnabled,
                    value: $alerts.cpuThreshold
                )
                thresholdRow(
                    title: "内存",
                    isOn: $alerts.memoryEnabled,
                    value: $alerts.memoryThreshold
                )
                thresholdRow(
                    title: "磁盘",
                    isOn: $alerts.diskEnabled,
                    value: $alerts.diskThreshold
                )
            } header: {
                Text("告警阈值")
            } footer: {
                Text("使用率达到阈值时提醒一次；恢复正常后，下一次再超标才再提醒，不会反复刷屏。开关全关时不检查任何服务器。")
            }

            Section {
                HStack {
                    Text("通知权限")
                    Spacer()
                    Text(notificationStatusText)
                        .foregroundStyle(.secondary)
                }
                Button("请求通知权限") {
                    Task {
                        let granted = await alerts.requestNotificationAuthorization()
                        if !granted {
                            // 拒绝了也不再弹：只留 App 内横条提示（见顶部）。
                            // 用户想改去系统设置 → zzuu-ssh → 通知里开。
                        }
                    }
                }
                .disabled(alerts.notificationStatus == .authorized)
                if alerts.notificationStatus == .denied {
                    Text("通知已被拒绝：告警只在 App 内横条提示，不会推送到系统通知。想恢复请去系统设置 → zzuu-ssh → 通知里打开。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("后台检查受系统限制，不保证准时：iOS 后台刷新由系统调度，省电模式、低电量或长时间不用 App 时可能推迟或跳过；App 打开时随状态轮询检查一定会跑。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("通知与后台")
            }

            Section {
                if alerts.history.isEmpty {
                    Text("还没有告警记录。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(alerts.history) { record in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Image(systemName: record.kind == .triggered
                                      ? "exclamationmark.triangle.fill"
                                      : "checkmark.circle.fill")
                                    .foregroundStyle(record.kind == .triggered
                                                     ? Color.mistWarning : Color.mistSuccess)
                                Text(record.summary)
                                    .font(.subheadline)
                            }
                            Text(Self.dateFormatter.string(from: record.date))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button("清空记录", role: .destructive) {
                        alerts.clearHistory()
                    }
                }
            } header: {
                Text("告警记录（最近 50 条）")
            }
        }
        .navigationTitle("状态告警")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await alerts.refreshNotificationStatus()
        }
        .onChange(of: alerts.cpuEnabled) { _, _ in alerts.scheduleBackgroundRefresh() }
        .onChange(of: alerts.memoryEnabled) { _, _ in alerts.scheduleBackgroundRefresh() }
        .onChange(of: alerts.diskEnabled) { _, _ in alerts.scheduleBackgroundRefresh() }
    }

    private var notificationStatusText: String {
        guard let status = alerts.notificationStatus else { return "未查询" }
        switch status {
        case .authorized: return "已授权"
        case .denied: return "已拒绝"
        case .notDetermined: return "未请求"
        case .provisional: return "临时授权"
        case .ephemeral: return "临时"
        @unknown default: return "未知"
        }
    }

    /// 一行阈值设置：开关 + 数值滑块（1–100，步进 1）。
    /// 注意：v3 CI 编译时核对 $alerts.cpuThreshold 这类 @Bindable 绑定
    /// 在 Form 里对 @Observable 单例是否如预期工作；若绑定有问题，
    /// 改成 Binding(get:set:) 手写读写。
    private func thresholdRow(
        title: String,
        isOn: Binding<Bool>,
        value: Binding<Double>
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(title, isOn: isOn)
            HStack(spacing: 12) {
                Slider(value: value, in: 1...100, step: 1) {
                    // (第 16 轮 N02) 滑块补 label 闭包（照设置页字体滑块的写法）。
                    // 名字按行给“CPU 告警阈值”而不是与上面的 Toggle 完全重合的
                    // “CPU”，各读各的才分得清；开关关时滑块是 disabled 的，
                    // label 在禁用时也能读到（SwiftUI 默认如此，真机确认一次）。
                    Text("\(title)告警阈值")
                }
                    .disabled(!isOn.wrappedValue)
                Text("\(Int(value.wrappedValue))%")
                    .font(.subheadline.monospacedDigit())
                    .frame(width: 44, alignment: .trailing)
            }
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter
    }()
}
