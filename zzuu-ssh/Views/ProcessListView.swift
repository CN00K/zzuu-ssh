//  zzuu-ssh — 进程列表 + Docker 容器列表（v3 F5）
//
//  top 进程：`ps aux --sort=-%cpu | head`，BusyBox ps 不支持 --sort 时
//  退到 `ps aux`，再在本地按 CPU% 排（结果一样，兼容性更好）。
//  容器：`docker ps -a`（含已停止的，这样“启动”才有意义；只看运行中
//  的话启动按钮永远点不到）。没装 Docker 或 daemon 没起来时显示提示，
//  不把 docker 的报错当成空列表。容器启停（docker start/stop）二次确认。
//  列表只在打开 / 手动刷新时拉一次，不轮询；exec 在后台跑。

import SwiftUI

// MARK: - 数据

struct ProcessInfoItem: Identifiable {
    var id: String { "\(pid)-\(command)" }
    var pid: String
    var user: String
    var cpuPercent: Double
    var memoryPercent: Double
    var command: String
}

struct DockerContainerItem: Identifiable {
    var id: String
    var image: String
    var status: String
    var name: String

    /// docker ps 的 Status 以 "Up" 开头即运行中。
    var isRunning: Bool {
        status.hasPrefix("Up")
    }
}

// MARK: - 页面

struct ProcessListView: View {
    let server: Server

    @State private var processes: [ProcessInfoItem] = []
    @State private var containers: [DockerContainerItem] = []
    /// nil = 还没查过；false = 没装 Docker 或 daemon 没起来。
    @State private var dockerAvailable: Bool?
    @State private var dockerMessage: String?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var pendingContainer: DockerContainerItem?
    @State private var pendingContainerStart: Bool = true
    @State private var containerResult: String?

    var body: some View {
        List {
            Section("进程（按 CPU% 排序）") {
                if isLoading && processes.isEmpty {
                    ProgressView("正在读取进程…")
                } else if processes.isEmpty {
                    Text("没有读到进程，请检查连接后点右上角刷新。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(processes) { process in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(process.command)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Text("PID \(process.pid) · \(process.user)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(String(format: "CPU %.1f%%", process.cpuPercent))
                                    .font(.caption.monospacedDigit())
                                Text(String(format: "内存 %.1f%%", process.memoryPercent))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            Section("Docker 容器") {
                switch dockerAvailable {
                case nil:
                    if isLoading {
                        ProgressView("正在读取容器…")
                    } else {
                        Text("尚未读取容器列表。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                case false:
                    Text(dockerMessage ?? "这台服务器上没有安装 Docker，或 Docker 服务没有运行。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                case true:
                    if containers.isEmpty {
                        Text("没有容器（docker ps -a 为空）。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(containers) { container in
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(container.isRunning ? Color.mistSuccess : Color.mistSecondaryText)
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(container.name)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                    Text(container.image)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Text(container.status)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button(container.isRunning ? "停止" : "启动") {
                                    pendingContainer = container
                                    pendingContainerStart = !container.isRunning
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .tint(container.isRunning ? Color.mistDanger : Color.mistAccent)
                            }
                        }
                    }
                }
            }
            if let containerResult {
                Section {
                    Text(containerResult)
                        .font(.subheadline)
                }
            }
            if let errorMessage {
                Section {
                    Text("读取失败：\(errorMessage)")
                        .font(.caption)
                        .foregroundStyle(Color.mistDanger)
                }
            }
        }
        .navigationTitle("进程与容器")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isLoading)
                .accessibilityLabel("刷新")
            }
        }
        .task {
            await refresh()
        }
        .alert(
            pendingContainerStart ? "启动容器" : "停止容器",
            isPresented: Binding(
                get: { pendingContainer != nil },
                set: { if !$0 { pendingContainer = nil } }
            )
        ) {
            Button(pendingContainerStart ? "启动" : "停止", role: .destructive) {
                if let container = pendingContainer {
                    pendingContainer = nil
                    Task { await runContainerAction(container: container, start: pendingContainerStart) }
                }
            }
            Button("取消", role: .cancel) { pendingContainer = nil }
        } message: {
            if let container = pendingContainer {
                if pendingContainerStart {
                    Text("启动容器“\(container.name)”（\(container.image)）？容器里的服务会开始运行。")
                } else {
                    Text("停止容器“\(container.name)”（\(container.image)）？容器里的服务会立即中断，数据卷里的文件不受影响。")
                }
            }
        }
    }

    // MARK: - 拉取

    private func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let (psOutput, psExit) = try await SSHConnectionManager.shared.exec(
                server: server,
                // BusyBox ps 不认 --sort：第一条失败时退到 plain ps aux，
                // 再在本地按 CPU% 排序（见 parseProcesses）。
                command: "{ ps aux --sort=-%cpu 2>/dev/null || ps aux 2>/dev/null; } | head -n 16"
            )
            if psExit == 0 {
                processes = Self.parseProcesses(psOutput)
            }
            let (dockerOutput, dockerExit) = try await SSHConnectionManager.shared.exec(
                server: server,
                command: "docker ps -a --format '{{.ID}}|{{.Image}}|{{.Status}}|{{.Names}}' 2>&1"
            )
            if dockerExit == 0 {
                dockerAvailable = true
                dockerMessage = nil
                containers = Self.parseDockerPs(dockerOutput)
            } else {
                dockerAvailable = false
                containers = []
                dockerMessage = Self.dockerUnavailableMessage(dockerOutput)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - 容器启停

    private func runContainerAction(container: DockerContainerItem, start: Bool) async {
        let verb = start ? "docker start" : "docker stop"
        do {
            let (_, exitCode) = try await SSHConnectionManager.shared.exec(
                server: server,
                // (第 10 轮 N-02) 容器 ID 来自服务端 docker ps 输出，未转义拼进
                // shell；docker ID 本身是 hex、现实中不可注入，但与 TmuxService
                // “会话名一律 shellEscape”的口径不一致，补齐（单引号包裹）。
                command: "\(verb) \(TmuxService.shellEscape(container.id))"
            )
            if exitCode == 0 {
                containerResult = start ? "容器“\(container.name)”已启动。" : "容器“\(container.name)”已停止。"
                ActivityLogStore.shared.append(
                    serverID: server.id,
                    action: "\(start ? "启动" : "停止")容器 \(container.name)（完成）"
                )
            } else {
                containerResult = "容器“\(container.name)”\(start ? "启动" : "停止")失败（退出码 \(exitCode)）。"
                ActivityLogStore.shared.append(
                    serverID: server.id,
                    action: "\(start ? "启动" : "停止")容器 \(container.name)（失败，退出码 \(exitCode)）"
                )
            }
            await refresh()
        } catch {
            containerResult = "容器“\(container.name)”\(start ? "启动" : "停止")失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 解析（纯函数）

    /// ps aux：跳过首行表头；USER PID %CPU %MEM VSZ RSS TTY STAT START TIME COMMAND，
    /// COMMAND 是第 11 列起的剩余部分（maxSplits: 10）。
    /// 注意：这是 procps 的列格式；BusyBox ps（极简 Alpine 镜像）的列
    /// 不一样，行会解析失败、列表为空——那时请在终端里手动跑 ps 看，
    /// v3 不为 BusyBox 另写一套解析。
    static func parseProcesses(_ output: String) -> [ProcessInfoItem] {
        var items: [ProcessInfoItem] = []
        for line in output.components(separatedBy: "\n") {
            let fields = line.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: true)
            guard fields.count == 11, fields[0] != "USER",
                  let cpu = Double(fields[2]), let mem = Double(fields[3]) else { continue }
            items.append(ProcessInfoItem(
                pid: String(fields[1]),
                user: String(fields[0]),
                cpuPercent: cpu,
                memoryPercent: mem,
                command: String(fields[10])
            ))
        }
        // --sort 在远端没生效时本地再按 CPU% 排一次；已排好的再排一次结果不变。
        return items.sorted { $0.cpuPercent > $1.cpuPercent }
    }

    /// docker ps -a --format '{{.ID}}|{{.Image}}|{{.Status}}|{{.Names}}'：
    /// 每行 4 段，竖线分隔。
    static func parseDockerPs(_ output: String) -> [DockerContainerItem] {
        var items: [DockerContainerItem] = []
        for line in output.components(separatedBy: "\n") {
            let parts = line.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count == 4, !parts[0].isEmpty else { continue }
            items.append(DockerContainerItem(
                id: String(parts[0]),
                image: String(parts[1]),
                status: String(parts[2]),
                name: String(parts[3])
            ))
        }
        return items
    }

    /// docker 不可用时的中文提示：区分“没装”与“daemon 没起来”。
    static func dockerUnavailableMessage(_ output: String) -> String {
        let lower = output.lowercased()
        if lower.contains("not found") || lower.contains("no such file") {
            return "这台服务器上没有安装 Docker。需要时可以在详情页用“快捷安装”装一个。"
        }
        if lower.contains("cannot connect to the docker daemon") || lower.contains("is the docker daemon running") {
            return "Docker 已安装，但服务没有运行（连不上 daemon）。请先在服务器上启动 Docker 服务。"
        }
        if lower.contains("permission denied") {
            return "Docker 已安装，但当前登录用户没有权限访问 Docker（需要 root 或 docker 组）。"
        }
        return "读不到容器列表：\(output.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
}
