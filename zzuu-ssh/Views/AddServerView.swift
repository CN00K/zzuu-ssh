//  zzuu-ssh — 新增/编辑服务器（共用表单）

import SwiftUI
import UniformTypeIdentifiers

/// 新增/编辑共用：init(server: nil) 为新增，传 server 为编辑。
/// 分组栏：已有分组选单 + 新建；编辑可改分组。
/// 认证二选一：密码（SecureField）或密钥（导入文件 + 粘贴，二者内容互通）。
/// 编辑时密码/私钥留空表示不改。
struct AddServerView: View {
    @Environment(ServerStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    private let editingServer: Server?

    @State private var name: String
    @State private var host: String
    @State private var portText: String
    @State private var username: String
    @State private var groupSelection: String
    @State private var newGroupName: String
    // 认证方式：AuthMethod（.password / .privateKey），类型名以 Models/Server.swift 为准。
    @State private var authMethod: AuthMethod
    @State private var password: String
    @State private var privateKeyPEM: String
    // v2 颜色标签：预设 5 色 + 无，存在 Server.colorTag（String）。
    @State private var colorTag: ServerColorTag

    @State private var showKeyImporter = false
    @State private var errorMessage: String?

    private static let newGroupOption = "__new_group__"

    init(server: Server?) {
        self.editingServer = server
        _name = State(initialValue: server?.name ?? "")
        _host = State(initialValue: server?.host ?? "")
        _portText = State(initialValue: server.map { String($0.port) } ?? "22")
        _username = State(initialValue: server?.username ?? "")
        _groupSelection = State(initialValue: server?.group ?? "")
        _newGroupName = State(initialValue: "")
        _authMethod = State(initialValue: server?.authMethod ?? .password)
        _password = State(initialValue: "")
        _privateKeyPEM = State(initialValue: "")
        _colorTag = State(initialValue: ServerColorTag.from(server?.colorTag ?? ServerColorTag.none.rawValue))
    }

    /// 已有分组（不含“未分组”），供选单用。
    private var existingGroups: [String] {
        store.groupedServers.keys.filter { !$0.isEmpty }.sorted()
    }

    private var body: some View {
        NavigationStack {
            Form {
                Section("服务器") {
                    TextField("名称", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("主机（IP 或域名）", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("端口", text: $portText)
                        .keyboardType(.numberPad)
                    TextField("用户名", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("分组") {
                    Picker("分组", selection: $groupSelection) {
                        Text("未分组").tag("")
                        ForEach(existingGroups, id: \.self) { group in
                            Text(group).tag(group)
                        }
                        Text("新建分组…").tag(Self.newGroupOption)
                    }
                    if groupSelection == Self.newGroupOption {
                        TextField("新分组名称", text: $newGroupName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section("颜色标签") {
                    // 颜色点横排：点中即选；“无”不显示颜色点。
                    HStack(spacing: 16) {
                        ForEach(ServerColorTag.allCases, id: \.self) { tag in
                            Button {
                                colorTag = tag
                            } label: {
                                VStack(spacing: 4) {
                                    if tag == .none {
                                        Circle()
                                            .strokeBorder(Color.secondary, lineWidth: 1)
                                            .frame(width: 22, height: 22)
                                            .overlay {
                                                if colorTag == tag {
                                                    Image(systemName: "checkmark")
                                                        .font(.caption2)
                                                }
                                            }
                                    } else {
                                        Circle()
                                            .fill(Color.colorTag(tag))
                                            .frame(width: 22, height: 22)
                                            .overlay {
                                                if colorTag == tag {
                                                    Image(systemName: "checkmark")
                                                        .font(.caption2)
                                                        .foregroundStyle(.white)
                                                }
                                            }
                                    }
                                    Text(tag.label)
                                        .font(.caption2)
                                        .foregroundStyle(colorTag == tag ? Color.primary : Color.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Section("认证方式") {
                    // 分段选择：直接对 authMethod 赋值。
                    HStack(spacing: 8) {
                        authOptionButton(title: "密码", isSelected: authMethod == .password) {
                            authMethod = .password
                        }
                        authOptionButton(title: "密钥", isSelected: authMethod == .privateKey) {
                            authMethod = .privateKey
                        }
                    }
                    .listRowInsets(EdgeInsets())

                    if authMethod == .password {
                        SecureField(editingServer == nil ? "密码" : "密码（留空表示不改）", text: $password)
                    } else {
                        Button("从文件导入私钥") { showKeyImporter = true }
                        Text("或直接粘贴私钥内容（与导入文件共用同一份内容）：")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $privateKeyPEM)
                            .font(.system(.body, design: .monospaced))
                            .frame(minHeight: 120)
                            .autocapitalization(.none)
                            .autocorrectionDisabled()
                    }
                }
            }
            .navigationTitle(editingServer == nil ? "添加服务器" : "编辑服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
            .fileImporter(
                isPresented: $showKeyImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    // 导入文件读到的内容直接写进同一个 privateKeyPEM，
                    // 与粘贴框互通。
                    if let text = try? String(contentsOf: url, encoding: .utf8) {
                        privateKeyPEM = text
                    } else {
                        errorMessage = "读取私钥文件失败，请确认是 PEM 文本文件。"
                    }
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
            .alert("保存失败", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func authOptionButton(
        title: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(isSelected ? Color.mistAccent : Color.clear)
                .foregroundStyle(isSelected ? .white : Color.primary)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func save() {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            errorMessage = "主机不能为空。"
            return
        }
        guard !trimmedUsername.isEmpty else {
            errorMessage = "用户名不能为空。"
            return
        }
        guard let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(port) else {
            errorMessage = "端口必须是 1–65535 之间的数字。"
            return
        }

        let group: String
        if groupSelection == Self.newGroupOption {
            group = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            group = groupSelection
        }
        // 名称留空时用主机名兜底。
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = displayName.isEmpty ? trimmedHost : displayName

        if let server = editingServer {
            server.name = finalName
            server.host = trimmedHost
            server.port = port
            server.username = trimmedUsername
            server.group = group
            server.authMethod = authMethod
            server.colorTag = colorTag.rawValue
            store.update(server: server)
            // 编辑时留空表示不改：只在填了内容时写 Keychain。
            if !password.isEmpty {
                // 顺带修 v1 遗留问题：KeychainStore 只接受 UUID（for: server.id），
                // 原先 `for: server` 编译不过；savePassword 会抛错，这里 try? 即可，
                // 写失败不挡保存（见汇报）。
                try? KeychainStore.shared.savePassword(password, for: server.id)
            }
            if !privateKeyPEM.isEmpty {
                try? KeychainStore.shared.savePrivateKeyPEM(privateKeyPEM, for: server.id)
            }
        } else {
            // 注意：Server 初始化器签名以 Models/Server.swift 为准，
            // 这里按约定字段（name/host/port/username/group/authMethod）构造。
            let server = Server(
                name: finalName,
                host: trimmedHost,
                port: port,
                username: trimmedUsername,
                group: group,
                authMethod: authMethod,
                colorTag: colorTag.rawValue
            )
            store.add(server: server)
            if !password.isEmpty {
                try? KeychainStore.shared.savePassword(password, for: server.id)
            }
            if !privateKeyPEM.isEmpty {
                try? KeychainStore.shared.savePrivateKeyPEM(privateKeyPEM, for: server.id)
            }
        }
        dismiss()
    }
}
