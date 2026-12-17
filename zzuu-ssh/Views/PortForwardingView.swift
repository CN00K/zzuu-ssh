//  zzuu-ssh — 端口转发：规则列表 + 新建 / 删除 / 开关
//
//  规则存在 PortForwardingService（UserDefaults JSON），独立于 ServerStore。
//  行内 Toggle 启停；运行中 / 已停止 / 错误状态直接显示在行里。

import SwiftUI
import SwiftData

/// 端口转发规则列表。
struct PortForwardingView: View {

    private let service = PortForwardingService.shared

    @Query(sort: [SortDescriptor(\Server.group), SortDescriptor(\Server.name)])
    private var servers: [Server]

    @State private var showAddSheet = false

    var body: some View {
        List {
            ForEach(service.rules) { rule in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rule.displayName)
                        Text(statusText(for: rule))
                            .font(.caption)
                            .foregroundStyle(statusColor(for: rule))
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { rule.isEnabled },
                        set: { _ in service.toggle(rule) }
                    ))
                    .labelsHidden()
                    // 第 5 轮 U-14：空 label 的 Toggle 读屏只读得出“开关”，
                    // 补规则名。
                    .accessibilityLabel("启用 \(rule.displayName)")
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        service.deleteRule(id: rule.id)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                    .tint(Color.mistDestructiveBackground)
                }
            }
        }
        .navigationTitle("端口转发")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showAddSheet = true
                } label: {
                    Label("新建规则", systemImage: "plus")
                }
                .disabled(servers.isEmpty)
            }
        }
        .overlay {
            if service.rules.isEmpty {
                ContentUnavailableView(
                    "还没有转发规则",
                    systemImage: "arrow.left.arrow.right",
                    description: Text(servers.isEmpty
                        ? "先添加一台服务器，再建转发规则。"
                        : "点右上角 + 新建一条：本地端口转发到服务器那边的地址。"))
            }
        }
        .sheet(isPresented: $showAddSheet) {
            AddPortForwardRuleView(servers: servers)
        }
    }

    private func statusText(for rule: PortForwardRule) -> String {
        if let error = service.lastErrors[rule.id] {
            return error
        }
        if service.runningIDs.contains(rule.id) {
            return "运行中"
        }
        return rule.isEnabled ? "已停止" : "已关闭"
    }

    private func statusColor(for rule: PortForwardRule) -> Color {
        if service.lastErrors[rule.id] != nil {
            // 第 5 轮 U-21：裸 .red/.green 改语义色 token。
            return .mistDanger
        }
        if service.runningIDs.contains(rule.id) {
            return .mistSuccess
        }
        return .secondary
    }
}

/// 新建转发规则表单：服务器 Picker、本地端口、远端地址（默认 localhost）、
/// 远端端口、名称可选。校验：端口 1–65535、远端地址非空、必选服务器。
/// 新建规则默认启用（建完即启动，失败时错误显示在列表行里）。
private struct AddPortForwardRuleView: View {

    let servers: [Server]

    @Environment(\.dismiss) private var dismiss

    @State private var serverID: UUID?
    @State private var localPortText = ""
    @State private var remoteHost = "localhost"
    @State private var remotePortText = ""
    @State private var name = ""
    @State private var errorMessage: String?
    /// 第 5 轮 U-07：两个 numberPad 端口字段共用一个焦点状态，
    /// 键盘工具栏“完成”收起键盘（两字段任一聚焦时都出现）。
    @FocusState private var portFieldFocused: Bool

    private var localPort: Int? {
        guard let value = Int(localPortText.trimmingCharacters(in: .whitespaces)),
              (1...65_535).contains(value) else { return nil }
        return value
    }

    private var remotePort: Int? {
        guard let value = Int(remotePortText.trimmingCharacters(in: .whitespaces)),
              (1...65_535).contains(value) else { return nil }
        return value
    }

    private var isValid: Bool {
        serverID != nil && localPort != nil && remotePort != nil
            && !remoteHost.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("服务器", selection: $serverID) {
                        Text("请选择").tag(nil as UUID?)
                        ForEach(servers) { server in
                            Text(server.displayTitle).tag(server.id as UUID?)
                        }
                    }
                    TextField("名称（可选）", text: $name)
                }

                Section("本地") {
                    TextField("本地端口", text: $localPortText)
                        .keyboardType(.numberPad)
                        .focused($portFieldFocused)
                    Text("只监听 127.0.0.1，不对外暴露。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("远端") {
                    TextField("远端地址", text: $remoteHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("远端端口", text: $remotePortText)
                        .keyboardType(.numberPad)
                        .focused($portFieldFocused)
                    Text("远端地址相对 SSH 服务器解析：填 localhost 就是服务器本机。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(Color.mistDanger)
                    }
                }
            }
            .navigationTitle("新建转发规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(!isValid)
                }
                // 第 5 轮 U-07：numberPad 收起入口。
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { portFieldFocused = false }
                }
            }
        }
    }

    private func save() {
        guard let serverID, let localPort, let remotePort else {
            errorMessage = "请检查服务器与端口（端口须为 1–65535）。"
            return
        }
        let host = remoteHost.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else {
            errorMessage = "远端地址不能为空。"
            return
        }
        let rule = PortForwardRule(
            serverID: serverID,
            name: name.trimmingCharacters(in: .whitespaces),
            localPort: localPort,
            remoteHost: host,
            remotePort: remotePort,
            isEnabled: true
        )
        PortForwardingService.shared.addRule(rule)
        dismiss()
    }
}
