//  zzuu-ssh — 设置页

import SwiftUI

/// 设置页：字体大小（Slider 10–24，步进 1，实时预览）、外观三选一、
/// 安全（生物识别解锁开关、密钥管理入口）、关于。
/// 外观只写 AppSettings.appearance，真正换肤由 App 入口读该值后
/// 挂 .preferredColorScheme 实现，不在这里改。
struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    // (第 6 轮审计 I-01) 本地环境重置：确认框 + 结果文案。
    @State private var showResetConfirm = false
    @State private var resetMessage: String?

    var body: some View {
        // @Bindable 才能拿到 $settings.fontSize 这种绑定。
        @Bindable var settings = settings
        @Bindable var biometricLock = BiometricLock.shared
        // v3 iCloud 同步：单例 @Observable，开关 / 状态 / 手动同步都走它。
        @Bindable var sync = CloudSyncService.shared
        Form {
            Section("终端字体") {
                Slider(value: $settings.fontSize, in: 10...24, step: 1) {
                    Text("字体大小")
                }
                // 实时预览：等宽示例文字，跟着 Slider 走。
                Text("The quick brown fox jumps over the lazy dog 0123456789")
                    .font(.system(size: CGFloat(settings.fontSize), design: .monospaced))
                    .lineLimit(2)
                Text("当前：\(Int(settings.fontSize)) pt")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // v2：终端显示（U1 全屏、U4 光标、U31 键盘外观、U32 安全区）。
            // 值只写 AppSettings，应用由 TerminalPageView 读（已接线）。
            Section("终端") {
                Toggle("全屏沉浸", isOn: $settings.isTerminalFullscreen)
                Picker("光标形状", selection: $settings.cursorShape) {
                    ForEach(TerminalCursorShape.allCases, id: \.self) { shape in
                        Text(shape.label).tag(shape)
                    }
                }
                Toggle("光标闪烁", isOn: $settings.cursorBlink)
                Picker("光标颜色", selection: $settings.cursorColorHex) {
                    Text("跟随前景").tag("")
                    Text("白").tag("#FFFFFF")
                    Text("纸白").tag("#F2F0E9")
                    Text("鼠尾草").tag("#A9C6A4")
                    Text("绿").tag("#4ADE80")
                    Text("琥珀").tag("#FBBF24")
                }
                Picker("键盘外观", selection: $settings.keyboardAppearance) {
                    ForEach(TerminalKeyboardAppearance.allCases, id: \.self) { item in
                        Text(item.label).tag(item)
                    }
                }
                Picker("安全区布局", selection: $settings.safeAreaMode) {
                    ForEach(TerminalSafeAreaMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                Text("安全区选“填满”时终端铺到屏幕边缘，灵动岛 / 刘海可能遮住第一行。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("外观") {
                appearanceRow(title: "跟随系统", selected: settings.appearance == .system) {
                    settings.appearance = .system
                }
                appearanceRow(title: "浅色", selected: settings.appearance == .light) {
                    settings.appearance = .light
                }
                appearanceRow(title: "深色", selected: settings.appearance == .dark) {
                    settings.appearance = .dark
                }
            }

            Section("安全") {
                Toggle(isOn: $biometricLock.isEnabled) {
                    Label("\(biometricLock.biometryLabel)解锁", systemImage: biometricLock.biometryIconName)
                }
                .disabled(!biometricLock.canUseBiometrics)
                if !biometricLock.canUseBiometrics {
                    Text("此设备未设置面容 ID / 触控 ID，请先在系统设置里录入。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if biometricLock.isEnabled {
                    Text("打开后，下次启动 App 需要\(biometricLock.biometryLabel)解锁；识别失败不会退到密码解锁。生物锁只锁界面，不锁后台同步/状态检查（后台任务仍可读钥匙串，第 3 轮审计 S-07）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("允许远端读写剪贴板（OSC 52）", isOn: $settings.allowRemoteClipboard)
                Text("打开后，连接的服务器可通过 OSC 52 读写本机剪贴板；关闭时远端既读不到也写不进。默认关闭。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                NavigationLink {
                    KeyManagementView()
                } label: {
                    Label("密钥管理", systemImage: "key.fill")
                }
            }

            Section("连接") {
                NavigationLink {
                    JumpHostPickerView()
                } label: {
                    Label("跳板机", systemImage: "server.rack")
                }
                NavigationLink {
                    PortForwardingView()
                } label: {
                    Label("端口转发", systemImage: "arrow.left.arrow.right")
                }
            }

            Section("同步") {
                Toggle(isOn: Binding(
                    get: { sync.isEnabled },
                    // 不直接绑 $sync.isEnabled：开 / 关要先查 iCloud 可用性、
                    // 可用才拉 + 推，走 setEnabled 统一处理。
                    set: { newValue in
                        Task { await CloudSyncService.shared.setEnabled(newValue) }
                    }
                )) {
                    Label("iCloud 同步", systemImage: "icloud")
                }

                // 状态行：可用 / 不可用 / 上次同步时间（见 statusSummary）。
                HStack {
                    Text("状态")
                    Spacer()
                    Text(sync.statusSummary)
                        .foregroundStyle(sync.availability == .available ? .secondary : Color.mistWarning)
                        .multilineTextAlignment(.trailing)
                }

                // 手动刷新：立即拉 + 推一次；同步中或 iCloud 不可用时禁用。
                Button {
                    Task { await CloudSyncService.shared.syncNow() }
                } label: {
                    HStack {
                        Text("立即同步")
                        Spacer()
                        if sync.isSyncing {
                            ProgressView()
                        }
                    }
                }
                .disabled(!sync.isEnabled || sync.isSyncing || sync.availability != .available)

                // 中文提示：成功 / 失败都写这里，不弹 alert、不阻塞本地使用。
                if let message = sync.lastMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                // (第 6 轮 L03) 文案如实：同步密钥优先经 iCloud 钥匙串
                // 同步到同 Apple ID 的其他设备（这正是新设备能解密的
                // 前提），不能再写“不出本机钥匙串”；它不随服务器记录
                // 上传到 CloudKit，云端只有密文。
                Text("服务器列表与密码/私钥同步到 iCloud（私有库，仅自己可见）；密码/私钥先用同步密钥加密再上传，云端只有密文。同步密钥存钥匙串，并优先经 iCloud 钥匙串同步到同一 Apple ID 的其他设备（不随记录上传到 CloudKit）；iCloud 钥匙串未开启时同步密钥只在本机，新设备需重新输入密码。关闭后只留本地数据，不删除云端记录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if sync.isEnabled && !sync.isSyncKeyShared {
                    Text("同步密钥未进 iCloud 钥匙串：其他设备解不开本设备上传的云端密码，新设备上需重新输入密码。请在各设备系统设置里开启 iCloud 钥匙串。")
                        .font(.caption)
                        .foregroundStyle(Color.mistWarning)
                }
                Text("同步走默认 iCloud 容器（跟当前签名 bundle id 走）；当前签名不支持时显示不可用，只留本地使用，不影响其他功能。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("状态告警") {
                NavigationLink {
                    StatusAlertSettingsView()
                } label: {
                    Label("状态告警", systemImage: "bell.badge")
                }
                Text("CPU / 内存 / 磁盘超过阈值时提醒。后台检查受系统限制，不保证准时；App 打开时随状态轮询检查。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("本地终端") {
                // (第 6 轮审计 I-01) rootfs 升级或损坏到自愈修不好时，
                // 本地终端永久死机：失败页只有“重试”，会原样再抛同一个错。
                // 这里给重置入口：删 rootfs，下次启动时重新安装。
                Button(role: .destructive) {
                    showResetConfirm = true
                } label: {
                    Label("重置本地环境（rootfs）", systemImage: "trash")
                }
                Text("删除 rootfs，下次启动本地终端时重新安装；/root 会先备份，下次启动时恢复；正在运行的本地终端会停掉。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let resetMessage {
                    Text(resetMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .alert("重置本地环境？", isPresented: $showResetConfirm) {
                Button("重置", role: .destructive) { resetLocalEnvironment() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除 rootfs，下次启动时重新安装；/root 会先备份，下次启动时恢复。正在运行的本地终端会停掉。")
            }

            Section("关于") {
                aboutRow(label: "名称", value: "zzuu-ssh")
                aboutRow(label: "版本", value: "v1")
                aboutRow(label: "作者", value: "南辰")
                aboutRow(label: "邮箱", value: "wwwzzuume@gmail.com")
                aboutRow(label: "仓库", value: "github.com/CN00K/zzuu-ssh")
                aboutRow(label: "许可证", value: "GPLv3 开源")
                // 证书重签核对（2026-12-20）：运行时实际 bundle id 与推导的
                // 小组件扩展 ID，签名后在这里对一眼扩展有没有跟上。
                Text("主 App bundle ID: \(WidgetServerCache.mainAppBundleID)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("小组件扩展 ID (推导): \(WidgetServerCache.widgetExtensionBundleID)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                // (第 7/10 轮 M02) 实际选用的 App Group + 容器是否可用：
                // 签名后在这里对一眼小组件共享区有没有真生效。
                Text("App Group: \(WidgetServerCache.appGroupDiagnosticSummary)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("设置")
    }

    /// (第 6 轮审计 I-01) 重置本地环境：删 rootfs，下次启动重装。
    /// ISHRuntime.reset(keepUserData: true) 会先备份 /root（第 6 轮 I-06：
    /// 备份失败时 reset 直接失败，不会静默丢数据）。结果写在 Section 里，
    /// 不弹 alert、不阻塞本地使用。
    private func resetLocalEnvironment() {
        Task {
            do {
                try await ISHRuntime.shared.reset(keepUserData: true)
                resetMessage = "已重置本地环境，下次启动本地终端时重新安装 rootfs。"
            } catch {
                resetMessage = "重置失败：\(error.localizedDescription)"
            }
        }
    }

    private func appearanceRow(
        title: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.mistAccent)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func aboutRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
        }
    }
}
