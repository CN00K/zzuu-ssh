//  zzuu-ssh — 本地终端 Tab 页（懒启动 iSH）

import SwiftUI

/// 本地终端 Tab 页。
/// 懒启动：只在 .task（即 onAppear）里启动会话，init 里什么都不做；
/// App 启动时不碰 iSH（ContentView 的 Tab 架子也不做启动重活）。
/// Tab 切走再切回时 .task 会重跑，但 sessionActive 守着，已启动就复用，不重复 boot。
struct LocalTerminalView: View {
    @State private var manager: LocalTerminalManager?
    @State private var phase: LocalPhase = .idle
    @State private var statusText = ""
    @State private var errorMessage: String?
    @State private var pageID = UUID()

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
                            onRestart: { restartSession() }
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
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed:
                    VStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 36))
                            .foregroundStyle(Color.mistWarning)
                        Text("本地终端启动失败")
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
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 会话生命周期

    private func startSession() {
        guard phase != .starting else { return }
        phase = .starting
        errorMessage = nil
        // 启动中的状态文案：读一次 ISHRuntime 当前 phase，不另起定时轮询。
        statusText = phaseText(ISHRuntime.shared.status["phase"] as? String)
        Task {
            do {
                let sessionManager = manager ?? LocalTerminalManager()
                manager = sessionManager
                // 内部先 boot iSH 再开 bash；boot 是幂等的，已启动时直接复用。
                try await sessionManager.startSession()
                phase = .running
            } catch {
                statusText = phaseText(ISHRuntime.shared.status["phase"] as? String)
                errorMessage = error.localizedDescription
                phase = .failed
            }
        }
    }

    /// 停止：关会话 + 停 runtime，回到“已停止”态（可重新启动）。
    private func stopSession() {
        Task {
            manager?.close()
            try? await manager?.stopRuntime()
            phase = .stopped
        }
    }

    /// 重启：关旧会话、开新会话、.id() 换页；不重建 manager。
    private func restartSession() {
        guard let sessionManager = manager else { return }
        phase = .starting
        errorMessage = nil
        statusText = "正在重启 iSH…"
        Task {
            do {
                sessionManager.close()
                try await sessionManager.startSession()
                pageID = UUID()
                phase = .running
            } catch {
                errorMessage = error.localizedDescription
                phase = .failed
            }
        }
    }

    private func phaseText(_ phase: String?) -> String {
        switch phase {
        case "running": return "iSH 运行中…"
        case "booting": return "正在启动 iSH…"
        case "installed": return "正在启动 iSH…"
        case "notInstalled": return "正在准备 rootfs…"
        case "error": return "iSH 启动遇到问题…"
        case nil: return "正在启动 iSH…"
        default: return "正在启动 iSH…（\(phase ?? "")）"
        }
    }
}
