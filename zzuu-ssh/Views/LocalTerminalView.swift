//  zzuu-ssh — 本地终端 Tab 页（懒启动 iSH）

import SwiftUI

/// 本地终端 Tab 页。
/// 懒启动：只在 .task（即 onAppear）里启动会话，init 里什么都不做；
/// App 启动时不碰 iSH（ContentView 的 Tab 架子也不做启动重活）。
/// Tab 切走再切回时 .task 会重跑，但 phase 守着（.task 里 if phase == .idle 才启动，已启动就复用，不重复 boot）。
struct LocalTerminalView: View {
    @State private var manager: LocalTerminalManager?
    @State private var phase: LocalPhase = .idle
    @State private var statusText = ""
    @State private var errorMessage: String?
    @State private var pageID = UUID()
    // (第 6 轮审计 I-08) 失败页标题：启动失败与停止失败共用失败页，标题区分。
    @State private var failureTitle = "本地终端启动失败"
    // (第 6 轮审计 I-08) 停止会杀掉容器里全部本地终端，先弹确认框。
    @State private var showStopConfirm = false
    // (第 6 轮审计 I-01) 失败页的“重置本地环境”确认框。
    @State private var showResetConfirm = false
    // (第 6 轮审计 I-08) stop/restart 共用进行中标志，撞车时另一方直接返回。
    @State private var stopRestartBusy = false
    // (第 6 轮审计 I-17) 正在进行的启动 Task，取消按钮用它取消启动。
    @State private var startTask: Task<Void, Never>?

    private enum LocalPhase {
        case idle       // 还没启动过
        case starting   // 正在 boot iSH + 开 bash
        case running    // 会话在跑
        case stopped    // 用户点了停止
        case failed     // 启动失败
    }

    var body: some View {
        NavigationStack {
            Group {
                switch phase {
                case .running:
                    if let manager {
                        TerminalPageView(
                            dataSource: manager,
                            title: "本地 · iSH",
                            isLocal: true,
                            server: nil,
                            onClose: { stopSession() },
                            onRestart: { restartSession() },
                            // (第 17 轮 M01) Tab 切走时视图消失、onDisappear 会跑，
                            // 但会话没结束：传 false，别在切走时杀 bash。manager
                            // 的生命周期由本页管（停止走 doStopSession、重启走
                            // restartSession、取消走 cancelStart）。
                            closeOnDisappear: false
                        )
                        .id(pageID)
                    }
                case .starting:
                    VStack(spacing: 16) {
                        ProgressView()
                        Text(statusText.isEmpty ? "正在启动 iSH…" : statusText)
                            .font(.subheadline)
                        Text("首次启动需要准备 rootfs，可能需要一点时间")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        // (第 6 轮审计 I-17) boot 没有上层超时时用户除了杀 App
                        // 没有任何操作；取消按钮让启动可中止。
                        Button("取消启动") { cancelStart() }
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed:
                    VStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 36))
                            .foregroundStyle(Color.mistWarning)
                        Text(failureTitle)
                            .font(.headline)
                        if let errorMessage {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 32)
                        }
                        Button("重试") { startSession() }
                            .buttonStyle(.borderedProminent)
                            .tint(.mistAccent)
                            .foregroundStyle(Color.mistOnAccent)  // 鼠尾草底配对字：浅色纸白字、深色深墨字
                        // (第 6 轮审计 I-01) rootfs 升级或损坏到自愈修不好时，
                        // 失败页只有“重试”，会原样再抛同一个错，本地终端永久
                        // 死机。这里给重置入口：删 rootfs，下次启动重装。
                        Button("重置本地环境") { showResetConfirm = true }
                            .buttonStyle(.bordered)
                            .tint(.mistDanger)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .alert("重置本地环境？", isPresented: $showResetConfirm) {
                        Button("重置", role: .destructive) { resetLocalEnvironment() }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("删除 rootfs，下次启动时重新安装；/root 会先备份，下次启动时恢复。正在运行的本地终端会停掉。")
                    }
                case .stopped:
                    stoppedView(buttonTitle: "重新启动")
                case .idle:
                    stoppedView(buttonTitle: "启动本地终端")
                }
            }
            .mistBackground()
            .navigationTitle("本地终端")
            .task {
                // 只在第一次出现时自动启动；切走再切回时 phase 已是 .running/.stopped，
                // 不会重复 boot。
                if phase == .idle {
                    startSession()
                }
            }
            // (第 6 轮审计 I-08) 停止确认：停止会杀掉容器里全部本地终端
            // （两处 LocalTerminalManager 共用一个 guest 内核），不是只关
            // 当前页。确认框挂在 NavigationStack 层，running 态的终端页
            // 点“停止”时也能弹出来。
            .alert("停止本地环境？", isPresented: $showStopConfirm) {
                Button("停止", role: .destructive) { doStopSession() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会停掉全部本地终端，容器里正在跑的任务都会被杀掉。")
            }
        }
    }

    private func stoppedView(buttonTitle: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "terminal")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("本地 · iSH")
                .font(.headline)
            Text("Alpine 3.21")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button(buttonTitle) { startSession() }
                .buttonStyle(.borderedProminent)
                .tint(.mistAccent)
                .foregroundStyle(Color.mistOnAccent)  // 鼠尾草底配对字：浅色纸白字、深色深墨字
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 会话生命周期

    private func startSession() {
        guard phase != .starting else { return }
        phase = .starting
        errorMessage = nil
        failureTitle = "本地终端启动失败"
        // 启动中的状态文案：读一次 ISHRuntime 当前 phase，不另起定时轮询。
        statusText = phaseText(ISHRuntime.shared.status["phase"] as? String)
        startTask = Task {
            beginRuntimeProgress()
            defer { endRuntimeProgress() }
            do {
                let sessionManager = manager ?? LocalTerminalManager()
                manager = sessionManager
                // 内部先 boot iSH 再开 bash；boot 是幂等的，已启动时直接复用。
                try await sessionManager.startSession()
                phase = .running
            } catch is CancellationError {
                // (第 6 轮审计 I-17) 取消启动回 idle，不是失败。
                phase = .idle
            } catch {
                statusText = phaseText(ISHRuntime.shared.status["phase"] as? String)
                errorMessage = error.localizedDescription
                phase = .failed
            }
        }
    }

    /// 停止：先弹确认框（第 6 轮审计 I-08），确认后走 doStopSession。
    private func stopSession() {
        guard !stopRestartBusy else { return }
        showStopConfirm = true
    }

    /// 真正的停止：关会话 + 停 runtime，回到“已停止”态（可重新启动）。
    /// stopRuntime 的错误不再 try? 吞掉（第 6 轮审计 I-08）：失败时进
    /// failed 页，标题写明是停止失败。
    private func doStopSession() {
        stopRestartBusy = true
        Task {
            defer { stopRestartBusy = false }
            let sessionManager = manager
            sessionManager?.close()
            // manager 是单次使用的：close 后输出流已结束，不能再启动；
            // 置 nil，下次启动时 startSession() 会建新的（第 2 轮审计 #1）。
            manager = nil
            do {
                try await sessionManager?.stopRuntime()
                phase = .stopped
            } catch {
                failureTitle = "停止本地环境失败"
                errorMessage = error.localizedDescription
                phase = .failed
            }
        }
    }

    /// 重启：关旧会话、换新 manager、开新会话、.id() 换页。
    /// 注意：旧 manager 已 close，不能复用（单次使用，见 #1）——必须建新的，
    /// 否则新会话的输出进了一条已结束的流，终端一片空白。
    /// (第 6 轮审计 I-08) 与停止共用进行中标志，撞车时直接返回；
    /// (第 6 轮审计 I-07) 重启也订阅启动进度。
    private func restartSession() {
        guard !stopRestartBusy else { return }
        stopRestartBusy = true
        phase = .starting
        errorMessage = nil
        failureTitle = "本地终端启动失败"
        statusText = "正在重启 iSH…"
        startTask = Task {
            beginRuntimeProgress()
            defer {
                endRuntimeProgress()
                stopRestartBusy = false
            }
            do {
                manager?.close()
                let sessionManager = LocalTerminalManager()
                manager = sessionManager
                try await sessionManager.startSession()
                pageID = UUID()
                phase = .running
            } catch is CancellationError {
                phase = .stopped
            } catch {
                errorMessage = error.localizedDescription
                phase = .failed
            }
        }
    }

    /// (第 6 轮审计 I-01) 重置本地环境：删 rootfs，下次启动重装。
    /// ISHRuntime.reset(keepUserData: true) 会先备份 /root（第 6 轮 I-06：
    /// 备份失败时 reset 直接失败，不会静默丢数据）。成功后回 idle 等下次
    /// 启动；失败则把错误写进 errorMessage，留在 failed 页。
    private func resetLocalEnvironment() {
        Task {
            do {
                try await ISHRuntime.shared.reset(keepUserData: true)
                manager = nil
                errorMessage = nil
                phase = .idle
            } catch {
                failureTitle = "重置本地环境失败"
                errorMessage = error.localizedDescription
                phase = .failed
            }
        }
    }

    /// (第 6 轮审计 I-17) 取消正在进行的启动：取消 Task + 关掉刚建好的
    /// manager（boot 本身不响应取消，仍在后台继续跑，下次重试幂等复用）。
    private func cancelStart() {
        startTask?.cancel()
        startTask = nil
        manager?.close()
        manager = nil
    }

    /// (第 6 轮审计 I-07) 启动期间订阅 ISHRuntime 的状态与日志：首次安装
    /// （167MB zip，数分钟）以前全程只有一个静态 spinner。只在 starting
    /// 态订阅，启动结束（成功/失败/取消）就取消；全仓没有其他订阅者。
    private func beginRuntimeProgress() {
        ISHRuntime.shared.onStatusChange = { status in
            guard let phase = status["phase"] as? String else { return }
            self.statusText = self.phaseText(phase)
        }
        ISHRuntime.shared.onLogEntry = { entry in
            guard let line = entry["line"] as? String,
                  line.hasPrefix("rootfs 安装进度") else { return }
            self.statusText = line
        }
    }

    private func endRuntimeProgress() {
        ISHRuntime.shared.onStatusChange = nil
        ISHRuntime.shared.onLogEntry = nil
    }

    private func phaseText(_ phase: String?) -> String {
        switch phase {
        case "running": return "iSH 运行中…"
        case "booting": return "正在启动 iSH…"
        case "installed": return "正在启动 iSH…"
        case "installing": return "正在安装 rootfs…"
        case "notInstalled": return "正在准备 rootfs…"
        case "stopping": return "正在停止 iSH…"
        case "stopped": return "iSH 已停止"
        case "stopBlocked": return "停止失败：仍有残留进程"
        case "error": return "iSH 启动遇到问题…"
        case nil: return "正在启动 iSH…"
        default: return "正在启动 iSH…（\(phase ?? "")）"
        }
    }
}
