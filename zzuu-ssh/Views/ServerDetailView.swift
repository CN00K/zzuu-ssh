//  zzuu-ssh — 服务器详情页（v3）
//
//  一页看完一台服务器：状态一览（10 秒轮询）、环境检测、快捷操作
//  （重启/更新）、快捷安装与进程/容器入口、活动时间线、样式选择（U10）。
//  打开时开始轮询、离开时停掉（.task 起、.onDisappear 停；.task 取消时
//  也会停，见 ServerStatusService.stopPolling）。
//  exec 与解析都在后台线程（见 ServerStatusService / EnvironmentDetector），
//  主线程只做 UI；危险操作一律二次确认，写明后果。

import SwiftUI

struct ServerDetailView: View {
    @Environment(ServerStore.self) private var store

    /// 前台/后台感知（第 9 轮 H-02）：同卡片墙，共用 scenePhase 信号。
    @Environment(\.scenePhase) private var scenePhase

    let server: Server

    @State private var statusService = ServerStatusService()
    @State private var snapshot: EnvironmentSnapshot?
    @State private var isDetecting = false
    @State private var detectError: String?
    @State private var styleSelection: ServerStyle
    @State private var activityEntries: [ActivityLogEntry] = []
    @State private var showRebootConfirm = false
    @State private var showUpdateConfirm = false
    @State private var isRunningDangerAction = false
    @State private var actionMessage: String?
    @State private var showQuickInstall = false
    @State private var showProcesses = false

    init(server: Server) {
        self.server = server
        _styleSelection = State(initialValue: ServerStyle.from(server.styleName))
    }

    private var packageManager: PackageManager? {
        snapshot?.packageManager
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                headerCard
                statusCard
                environmentCard
                quickActionsCard
                navigationCard
                activityCard
            }
            .padding()
        }
        .mistBackground()
        .navigationTitle(server.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await refreshEnvironment() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isDetecting)
                .accessibilityLabel("刷新环境检测")
            }
        }
        .task {
            snapshot = EnvironmentSnapshot.decode(json: server.environmentSnapshotJSON)
            activityEntries = ActivityLogStore.shared.entries(for: server.id)
            // (第 9 轮 H-02) 只在前台启动轮询（同卡片墙；后台启动时不跑）。
            if scenePhase == .active {
                statusService.startPolling(server: server, intervalSeconds: 3)
            }
            // 没检测过才自动跑一次；有缓存就不重复跑，手动点右上角刷新。
            if snapshot == nil {
                await refreshEnvironment()
            }
        }
        // v4 状态告警 + 小组件缓存：每次轮询拿到新快照就判断一次阈值
        // （只做比较，不另起轮询），并把快照写进 App Groups 共享缓存供小组件读。
        .onChange(of: statusService.status) { _, newStatus in
            // 轮询合并出的系统识别写在 server 缓存里，同步回头部快照，
            // 旧快照缺 id/prettyName 时不用退出重进就能更新图标。
            if let decoded = EnvironmentSnapshot.decode(json: server.environmentSnapshotJSON),
               decoded != snapshot {
                snapshot = decoded
            }
            if let newStatus {
                StatusAlertService.shared.evaluate(server: server, status: newStatus)
                WidgetServerCache.record(WidgetServerSnapshot(
                    id: server.id, name: server.displayTitle,
                    host: server.host, port: server.port,
                    reachable: server.lastKnownReachable,
                    cpuPercent: newStatus.cpuPercent,
                    memoryPercent: newStatus.memoryPercent,
                    memoryUsedMB: newStatus.memoryUsedMB,
                    memoryTotalMB: newStatus.memoryTotalMB,
                    diskPercent: newStatus.diskPercentComputed,
                    diskUsedGB: newStatus.diskUsedGB,
                    diskTotalGB: newStatus.diskTotalGB,
                    updatedAt: newStatus.updatedAt))
            }
        }
        // (第 8 轮 M-01) 轮询失败时 status 不变、上面的 onChange 不触发，
        // 小组件会一直显示“在线 + 旧数值”；errorMessage 变化时记一笔离线。
        // 代次安全：fetchOnce 里 errorMessage 的写本身已被 C-04 的代次守卫
        // 管着，旧代的失败到不了这里。
        .onChange(of: statusService.errorMessage) { _, newError in
            if newError != nil {
                WidgetServerCache.recordOffline(serverID: server.id, name: server.displayTitle, host: server.host, port: server.port)
            }
        }
        .onDisappear {
            statusService.stopPolling()
        }
        // push 到子页再 pop 回来时 .task 不一定重跑，onAppear 补起轮询；
        // startPolling 有 pollTask 守卫，重复调用无副作用。
        .onAppear {
            if scenePhase == .active {
                statusService.startPolling(server: server, intervalSeconds: 3)
            }
        }
        .onChange(of: scenePhase) { _, phase in handleScenePhase(phase) }
        .onChange(of: styleSelection) { _, newStyle in handleStyleSelection(newStyle) }
        .alert("重启服务器", isPresented: $showRebootConfirm) {
            Button("重启", role: .destructive) {
                Task { await runDangerAction(kind: .reboot) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("“\(server.displayTitle)”会立即重启，正在运行的服务会中断，当前 SSH 连接会断开。重启后需要等服务器重新上线才能再连。")
        }
        .alert("更新系统", isPresented: $showUpdateConfirm) {
            Button("开始更新", role: .destructive) {
                Task { await runDangerAction(kind: .update) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会在“\(server.displayTitle)”上更新全部系统软件包（\(packageManager.map(\.rawValue) ?? "未知包管理器")）。更新过程可能要几分钟，个别服务可能需要重启才能生效；更新失败时请看输出里的错误原文。")
        }
        .alert("提示", isPresented: Binding(
            get: { actionMessage != nil },
            set: { if !$0 { actionMessage = nil } }
        )) {
            Button("好", role: .cancel) { actionMessage = nil }
        } message: {
            Text(actionMessage ?? "")
        }
        .navigationDestination(isPresented: $showQuickInstall) {
            QuickInstallView(server: server)
        }
        .navigationDestination(isPresented: $showProcesses) {
            ProcessListView(server: server)
        }
    }

    /// 场景切换处理（第 17 轮：从 body 抽出，缓解类型推断超时）。
    private func handleScenePhase(_ phase: ScenePhase) {
        // (第 9 轮 H-02) 切后台即停、回前台即启，同卡片墙。
        if phase == .background {
            statusService.stopPolling()
        } else if phase == .active {
            statusService.startPolling(server: server, intervalSeconds: 3)
        }
    }

    private func handleStyleSelection(_ newStyle: ServerStyle) {
        server.styleName = newStyle.rawValue
        store.update(server: server)
        log("样式改为“\(newStyle.label)”")
    }

    // MARK: - 头部：logo + 地址 + 样式（U10）

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                DistroIconView(snapshot: snapshot, size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(server.displayTitle)
                        .font(.title3.bold())
                        .lineLimit(1)
                    Text(headerSubtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if let flag = server.flagEmoji {
                    Text(flag).font(.title3)
                }
            }
            if let location = server.location, !location.isEmpty {
                Text(location)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let lastConnectedAt = server.lastConnectedAt {
                Text("上次连接 \(lastConnectedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            // U10：样式选择。只存字段 + 给入口；终端顶栏的红/蓝呈现
            // 由终端工人按 server.styleName 做（production 红、testing 蓝）。
            Picker("服务器样式", selection: $styleSelection) {
                ForEach(ServerStyle.allCases, id: \.self) { style in
                    Text(style.label).tag(style)
                }
            }
            .pickerStyle(.segmented)
            Text(styleSelection.hint)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .mistGlassCard()
    }

    /// 头部副标题：地址 · 系统版本 · 在线时长（缺哪项跳哪项）。
    private var headerSubtitle: String {
        var parts = [server.displayAddress]
        if let distro = snapshot?.distroDisplayText { parts.append(distro) }
        if let uptime = statusService.status?.uptimeSeconds {
            let days = Int(uptime) / 86400
            let hours = (Int(uptime) % 86400) / 3600
            parts.append(days > 0 ? "在线 \(days) 天 \(hours) 小时" : "在线 \(hours) 小时")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 状态一览

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("状态")
                .font(.headline)
            ServerStatusView(
                status: statusService.status,
                history: statusService.history,
                isLoading: statusService.isLoading,
                errorMessage: statusService.errorMessage
            )
            Text("每 3 秒刷新一次，失败或低电量时自动放慢；离开本页自动停止。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .mistGlassCard()
    }

    // MARK: - 环境检测

    private var environmentCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("环境")
                    .font(.headline)
                Spacer()
                Button(isDetecting ? "检测中…" : "重新检测") {
                    Task { await refreshEnvironment() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isDetecting)
            }
            if let snapshot {
                environmentRows(snapshot: snapshot)
                if let updatedAt = server.environmentUpdatedAt {
                    Text("检测于 \(updatedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("尚未检测过这台服务器的环境。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let detectError {
                Text("检测失败：\(detectError)")
                    .font(.caption)
                    .foregroundStyle(Color.mistDanger)
            }
        }
        .padding()
        .mistGlassCard()
    }

    private func environmentRows(snapshot: EnvironmentSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            environmentRow(label: "系统", value: snapshot.distroDisplayText)
            environmentRow(label: "CPU", value: snapshot.cpu)
            environmentRow(label: "内存", value: snapshot.memoryMB.map { "\($0) MB" })
            environmentRow(label: "磁盘", value: snapshot.diskGB.map { String(format: "%.1f GB", $0) })
            environmentRow(label: "架构", value: snapshot.architecture)
            environmentRow(label: "包管理器", value: snapshot.packageManager?.rawValue ?? "无法识别")
            Divider()
            Text("已装软件")
                .font(.subheadline)
            // 五个常用软件：装了打勾，没装打叉；没检测到一律按“未装”显示。
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 90))], spacing: 8) {
                ForEach(EnvironmentDetector.toolKeys, id: \.self) { key in
                    HStack(spacing: 4) {
                        Image(systemName: (snapshot.installed[key] ?? false) ? "checkmark.circle.fill" : "xmark.circle")
                            .foregroundStyle((snapshot.installed[key] ?? false) ? Color.mistSuccess : Color.secondary)
                        Text(installedLabel(for: key))
                            .font(.caption)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func installedLabel(for key: String) -> String {
        switch key {
        case "docker": return "Docker"
        case "nginx": return "Nginx"
        case "node": return "Node.js"
        case "python": return "Python"
        case "git": return "Git"
        default: return key
        }
    }

    private func environmentRow(label: String, value: String?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text((value?.isEmpty == false) ? value! : "未知")
                .font(.subheadline)
                .lineLimit(2)
            Spacer()
        }
    }

    // MARK: - 快捷操作（危险操作二次确认）

    private var quickActionsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("快捷操作")
                .font(.headline)
            HStack(spacing: 12) {
                Button {
                    showRebootConfirm = true
                } label: {
                    Label("重启", systemImage: "power")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.mistDanger)
                .disabled(isRunningDangerAction)
                Button {
                    if packageManager == nil {
                        actionMessage = "无法识别这台服务器的发行版，请先点“重新检测”刷新环境，再更新系统。"
                    } else {
                        showUpdateConfirm = true
                    }
                } label: {
                    Label("更新系统", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(isRunningDangerAction)
            }
            if isRunningDangerAction {
                ProgressView("正在执行…")
            }
            Text("重启与更新是危险操作，执行前会再次确认；更新按发行版走 \(packageManager?.rawValue ?? "未知包管理器")。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .mistGlassCard()
    }

    // MARK: - 快捷安装 / 进程入口

    private var navigationCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                showQuickInstall = true
            } label: {
                HStack {
                    Label("快捷安装", systemImage: "square.and.arrow.down")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .padding(.vertical, 6)
            Divider()
            Button {
                showProcesses = true
            } label: {
                HStack {
                    Label("进程与容器", systemImage: "list.bullet.rectangle")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .padding(.vertical, 6)
        }
        .padding(.horizontal)
        .mistGlassCard()
    }

    // MARK: - U9 活动时间线

    private var activityCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("活动")
                .font(.headline)
            if activityEntries.isEmpty {
                Text("还没有记录。在本页做的快捷操作、快捷安装、容器启停会记在这里；连接记录以后再接。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(activityEntries) { entry in
                    HStack(alignment: .top, spacing: 10) {
                        Circle()
                            .fill(Color.mistAccent)
                            .frame(width: 8, height: 8)
                            .padding(.top, 5)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.action)
                                .font(.subheadline)
                            Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    if entry.id != activityEntries.last?.id {
                        Divider()
                    }
                }
            }
        }
        .padding()
        .mistGlassCard()
    }

    // MARK: - 动作

    private enum DangerActionKind {
        case reboot
        case update
    }

    /// 环境检测：跑一次，写回 Server.environmentSnapshotJSON +
    /// environmentUpdatedAt 并落盘（ServerStore.update）。
    private func refreshEnvironment() async {
        guard !isDetecting else { return }
        isDetecting = true
        detectError = nil
        defer { isDetecting = false }
        do {
            let detected = try await EnvironmentDetector.detect(server: server)
            snapshot = detected
            server.environmentSnapshotJSON = detected.encode()
            server.environmentUpdatedAt = Date()
            store.update(server: server)
            log("刷新环境检测：\(detected.os ?? "未知系统")\(detected.version.map { " \($0)" } ?? "")")
        } catch {
            detectError = error.localizedDescription
        }
    }

    /// 重启 / 更新：exec 在后台跑，主线程只改 UI 状态。
    /// 重启命令用 `(sleep 1; reboot) &` 脱离 exec 会话：reboot 会立刻
    /// 断掉 SSH，exec 若等通道关闭会报连接断开——先回显 OK 再重启，
    /// 收到 OK 就算指令已送达，不把“连接断开”当失败报。
    private func runDangerAction(kind: DangerActionKind) async {
        guard !isRunningDangerAction else { return }
        isRunningDangerAction = true
        defer { isRunningDangerAction = false }
        switch kind {
        case .reboot:
            do {
                let (output, _) = try await SSHConnectionManager.shared.exec(
                    server: server,
                    command: "(sleep 1; reboot) >/dev/null 2>&1 & echo OK"
                )
                if output.contains("OK") {
                    log("重启服务器（指令已发送）")
                    actionMessage = "重启指令已发送，服务器正在重启，稍等片刻再重新连接。"
                } else {
                    log("重启服务器（未确认回显）")
                    actionMessage = "重启指令已发送，但没有收到确认回显，请稍后检查服务器是否已重启。"
                }
            } catch {
                // reboot 瞬间断连也可能走到这里：指令大概率已发出，
                // 按“已发送”报，不按失败报；用户可稍后看服务器是否上线验证。
                log("重启服务器（指令已发送，连接随即断开）")
                actionMessage = "重启指令已发送（发送后连接随即断开是正常的），服务器正在重启，稍等片刻再重新连接。"
            }
        case .update:
            guard let manager = packageManager else {
                actionMessage = "无法识别这台服务器的发行版，请先刷新环境检测。"
                return
            }
            do {
                let (output, exitCode) = try await SSHConnectionManager.shared.exec(
                    server: server,
                    command: manager.updateCommand
                )
                if exitCode == 0 {
                    log("更新系统（完成，退出码 0）")
                    actionMessage = "系统更新完成。"
                } else {
                    log("更新系统（失败，退出码 \(exitCode)）")
                    actionMessage = "系统更新失败（退出码 \(exitCode)）。请在终端里手动跑更新命令，看输出里的错误原文。"
                    _ = output
                }
            } catch {
                log("更新系统（失败：\(error.localizedDescription)）")
                actionMessage = "系统更新失败：\(error.localizedDescription)"
            }
        }
    }

    private func log(_ action: String) {
        ActivityLogStore.shared.append(serverID: server.id, action: action)
        activityEntries = ActivityLogStore.shared.entries(for: server.id)
    }
}

// MARK: - U10 样式（Server.styleName 的值）

/// 值与 Server.styleName 的 rawValue 一一对应：""=默认、"production"=生产、
//  "testing"=测试。终端工人按此读：production 红色警示顶栏、testing 蓝色。
enum ServerStyle: String, CaseIterable {
    case `default` = ""
    case production
    case testing

    var label: String {
        switch self {
        case .default: return "默认"
        case .production: return "生产"
        case .testing: return "测试"
        }
    }

    /// 详情页样式行下的说明。
    var hint: String {
        switch self {
        case .default: return "默认样式，终端顶栏无特殊标记。"
        case .production: return "生产服务器：终端顶栏会显示红色警示，小心操作。"
        case .testing: return "测试服务器：终端顶栏会显示蓝色标记。"
        }
    }

    static func from(_ raw: String) -> ServerStyle {
        ServerStyle(rawValue: raw) ?? .default
    }
}
