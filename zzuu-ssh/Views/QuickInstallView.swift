//  zzuu-ssh — 快捷安装页（v3）
//
//  一键装 Docker / Nginx / Node.js / Python / Git。包管理器按
//  environmentSnapshotJSON 里的发行版自动选（apk / apt / yum / dnf）；
//  发行版无法识别时不猜命令，直接提示先刷新环境检测。
//  流程：选目标 → 看完整命令 → 确认后才跑 → 流式显示输出 → 给结果。
//  exec 与输出追加都在后台，UI 只在主线程更新 outputLog。

import SwiftUI

struct QuickInstallView: View {
    let server: Server

    @State private var snapshot: EnvironmentSnapshot?
    @State private var selectedTarget: QuickInstallTarget?
    @State private var showConfirm = false
    @State private var isInstalling = false
    @State private var outputLog = ""
    @State private var resultMessage: String?

    private var packageManager: PackageManager? {
        snapshot?.packageManager
    }

    /// 待安装的完整命令（确认弹窗与预览区共用同一份，看到的就是跑的）。
    private var pendingScript: String? {
        guard let target = selectedTarget, let manager = packageManager else { return nil }
        return QuickInstallService.script(for: target, packageManager: manager)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                packageManagerSection
                ForEach(QuickInstallTarget.allCases) { target in
                    targetRow(target)
                }
                if selectedTarget != nil {
                    previewSection
                }
                if isInstalling || !outputLog.isEmpty {
                    outputSection
                }
                if let resultMessage {
                    Text(resultMessage)
                        .font(.subheadline)
                        .foregroundStyle(resultMessage.contains("失败") ? Color.mistDanger : Color.mistSuccess)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
        }
        .mistBackground()
        .navigationTitle("快捷安装")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            snapshot = EnvironmentSnapshot.decode(json: server.environmentSnapshotJSON)
        }
        .alert("确认安装", isPresented: $showConfirm) {
            Button("开始安装", role: .destructive) {
                Task { await runInstall() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            if let target = selectedTarget, let script = pendingScript {
                Text("将在“\(server.displayTitle)”上安装 \(target.label)，执行的完整命令是：\n\(script)\n\n安装过程可能要几分钟，请保持本页打开。")
            }
        }
    }

    // MARK: - 包管理器说明

    private var packageManagerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let snapshot {
                Text("系统：\(snapshot.os ?? "未知")\(snapshot.version.map { " \($0)" } ?? "")")
                    .font(.subheadline)
                if let manager = packageManager {
                    Text("包管理器：\(manager.rawValue)（按发行版自动选择）")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text("无法识别这台服务器的发行版（\(snapshot.os ?? "未知")），不能确定安装命令。请回详情页点“重新检测”刷新环境。")
                        .font(.subheadline)
                        .foregroundStyle(Color.mistDanger)
                }
            } else {
                Text("还没有这台服务器的环境检测结果。请回详情页先做一次环境检测，再回来安装。")
                    .font(.subheadline)
                    .foregroundStyle(Color.mistDanger)
            }
            Text("安装以登录用户的权限执行，不加 sudo；非 root 且无安装权限时会失败，错误原文会显示在下面。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .mistGlassCard()
    }

    // MARK: - 目标行

    private func targetRow(_ target: QuickInstallTarget) -> some View {
        let installed = snapshot?.installed[target.installedKey] ?? false
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(target.label)
                            .font(.headline)
                        if installed {
                            Text("已安装")
                                .font(.caption)
                                .foregroundStyle(Color.mistSuccess)
                        }
                    }
                    Text(target.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(installed ? "重装" : "安装") {
                    selectedTarget = target
                    resultMessage = nil
                    outputLog = ""
                }
                .buttonStyle(.borderedProminent)
                .tint(.mistAccent)
                .controlSize(.small)
                .disabled(isInstalling || packageManager == nil)
            }
        }
        .padding()
        .mistGlassCard()
    }

    // MARK: - 命令预览（执行前给用户看完整命令）

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let target = selectedTarget, let script = pendingScript {
                Text("将要执行的命令（\(target.label)）")
                    .font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(script)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
                Button("确认并开始安装") {
                    showConfirm = true
                }
                .buttonStyle(.borderedProminent)
                .tint(.mistDanger)
                .disabled(isInstalling)
                Text("点“确认并开始安装”后才会执行，确认前不会动服务器。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .mistGlassCard()
    }

    // MARK: - 流式输出

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("安装输出")
                    .font(.headline)
                Spacer()
                if isInstalling {
                    ProgressView()
                }
            }
            ScrollView {
                Text(outputLog.isEmpty ? "等待输出…" : outputLog)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 160, maxHeight: 320)
        }
        .padding()
        .mistGlassCard()
    }

    // MARK: - 执行

    private func runInstall() async {
        guard let target = selectedTarget, let manager = packageManager,
              !isInstalling else { return }
        isInstalling = true
        outputLog = ""
        resultMessage = nil
        defer { isInstalling = false }
        // 流式输出：字节先进 StreamingOutputBuffer（后台线程安全），
        // 主线程任务每 0.3 秒读快照刷 UI；装完停掉轮询、最后以完整 output 为准。
        let buffer = StreamingOutputBuffer()
        let poller = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { break }
                outputLog = buffer.snapshot()
            }
        }
        defer { poller.cancel() }
        do {
            let (output, exitCode) = try await QuickInstallService.install(
                server: server,
                target: target,
                packageManager: manager,
                onOutput: buffer.append
            )
            // 流式回调可能丢尾巴：最终 output 为准，补上没显示的部分。
            outputLog = output
            if exitCode == 0 {
                // 再验一次二进制在不在：退出码 0 但命令没装上时也别报成功。
                let verified = await QuickInstallService.verifyInstalled(server: server, target: target)
                if verified {
                    resultMessage = "\(target.label) 安装完成。"
                    ActivityLogStore.shared.append(serverID: server.id, action: "安装 \(target.label)（完成，退出码 0）")
                } else {
                    resultMessage = "\(target.label) 安装失败：命令返回成功，但装完没找到 \(target.binaryName)，请看输出里的错误。"
                    ActivityLogStore.shared.append(serverID: server.id, action: "安装 \(target.label)（失败：验证未通过）")
                }
            } else {
                resultMessage = "\(target.label) 安装失败（退出码 \(exitCode)），请看输出里的错误原文。"
                ActivityLogStore.shared.append(serverID: server.id, action: "安装 \(target.label)（失败，退出码 \(exitCode)）")
            }
        } catch {
            resultMessage = "\(target.label) 安装失败：\(error.localizedDescription)"
            ActivityLogStore.shared.append(serverID: server.id, action: "安装 \(target.label)（失败：\(error.localizedDescription)）")
        }
    }
}
