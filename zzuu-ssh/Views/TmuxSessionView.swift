//  zzuu-ssh — tmux 会话列表页（F20）
//
//  会话列表 + 接入 / 新建 / 删除（删除二次确认）。
//  接入/新建是往当前 shell 发命令，点了就关掉本页回终端看 tmux 接管；
//  杀会话走 exec，杀完刷新列表。
//  注意：本机无 Swift 工具链，未编译过；API 拿不准处已留注释，v3 CI 编译时核对。

import SwiftUI

struct TmuxSessionView: View {
    let server: Server
    let dataSource: any TerminalDataSource

    @State private var sessions: [TmuxSession] = []
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var newSessionName = ""
    @State private var showNewSession = false
    @State private var sessionToKill: TmuxSession?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("正在查 tmux 会话…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadError {
                    ContentUnavailableView(
                        "tmux 会话查不到", systemImage: "exclamationmark.triangle",
                        description: Text(loadError)
                    )
                } else if sessions.isEmpty {
                    ContentUnavailableView(
                        "没有 tmux 会话", systemImage: "rectangle.stack",
                        description: Text("新建一个会话，或先在终端里跑 tmux new。")
                    )
                } else {
                    List {
                        ForEach(sessions) { session in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(session.name)
                                        .foregroundStyle(Color.mistPrimaryText)
                                    HStack(spacing: 8) {
                                        Text("\(session.windows) 个窗口")
                                        if let created = session.createdAt {
                                            Text(created, style: .date)
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("接入") {
                                    TmuxService.attach(sessionName: session.name, dataSource: dataSource)
                                    dismiss()
                                }
                                .buttonStyle(.bordered)
                                .tint(.mistAccent)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    sessionToKill = session
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                .tint(Color.mistDestructiveBackground)
                            }
                        }
                    }
                }
            }
            .navigationTitle("tmux 会话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showNewSession = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    // (第 16 轮 N01) 纯图标按钮补 label。
                    .accessibilityLabel("新建 tmux 会话")
                    .disabled(isLoading)
                }
            }
            .task { await reload() }
            .refreshable { await reload() }
            .alert("新建 tmux 会话", isPresented: $showNewSession) {
                TextField("会话名字（可空）", text: $newSessionName)
                Button("新建并接入") {
                    TmuxService.newSession(name: newSessionName, dataSource: dataSource)
                    newSessionName = ""
                    dismiss()
                }
                Button("取消", role: .cancel) { newSessionName = "" }
            } message: {
                Text("名字可空，空着让 tmux 自己编号。")
            }
            .alert("删除这个 tmux 会话？", isPresented: Binding(
                get: { sessionToKill != nil },
                set: { if !$0 { sessionToKill = nil } }
            )) {
                Button("删除", role: .destructive) {
                    guard let session = sessionToKill else { return }
                    sessionToKill = nil
                    Task {
                        do {
                            try await TmuxService.killSession(name: session.name, server: server)
                            await reload()
                        } catch {
                            loadError = error.localizedDescription
                        }
                    }
                }
                Button("取消", role: .cancel) { sessionToKill = nil }
            } message: {
                Text("会话 \(sessionToKill?.name ?? "") 里的窗口和程序都会停掉，删了找不回来。")
            }
        }
    }

    private func reload() async {
        isLoading = true
        loadError = nil
        do {
            sessions = try await TmuxService.list(server: server)
            isLoading = false
        } catch let error as TmuxError {
            // 没有会话不算错：显示空态 + 新建入口，不弹错误页。
            if case .noSessions = error {
                sessions = []
                loadError = nil
            } else {
                loadError = error.localizedDescription
            }
            isLoading = false
        } catch {
            loadError = error.localizedDescription
            isLoading = false
        }
    }
}
