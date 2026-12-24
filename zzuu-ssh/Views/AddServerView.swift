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
    // 私钥导入内联状态行（2026-12-20）：导入结果必须在表单里看得见，
    // 不能只靠 alert——fileImporter 刚 dismiss 时同视图 alert 在 SwiftUI
    // 里经常弹不出来，用户看到的就是“选了文件没反应”（根因链之一）。
    @State private var keyImportStatus: String?
    @State private var keyImportStatusIsError = false
    /// 等口令的加密私钥原始数据（文件导入 / 粘贴 / 外部打开共用）。
    @State private var pendingKeyData: Data?
    @State private var pendingKeySourceName = ""
    @State private var showPassphrasePrompt = false
    @State private var passphraseInput = ""
    @State private var passphrasePromptMessage = ""
    /// 保存时发现粘贴的是加密私钥：输完口令解密成功后接着保存。
    @State private var saveAfterPassphrase = false
    /// L05：外部打开的私钥只导入一次，onAppear 重复触发（关 sheet /
    /// fileImporter 回来）不能把用户已改的内容冲掉或重复弹口令框。
    @State private var didImportInitialKey = false
    /// M07：区分“点解密导入后程序关 sheet”（pending 要保留给
    /// confirmPassphrase / 口令错重弹）与“用户取消/下滑关 sheet”
    /// （onDismiss 统一清理 pending / 口令 / saveAfter）。
    @State private var passphraseDismissalIsProgrammatic = false
    /// 外部文件「用 zzuu-ssh 打开」带进来的私钥（onAppear 立即走导入流程）。
    private let initialKeyData: Data?
    private let initialKeyFileName: String
    /// 第 5 轮审计 U-07：numberPad 没有 Return 键，端口输完收不起键盘；
    /// 键盘工具栏放一个“完成”按钮，焦点收起即收键盘。
    @FocusState private var portFocused: Bool

    private static let newGroupOption = "__new_group__"

    init(server: Server?, initialKeyData: Data? = nil, initialKeyFileName: String = "") {
        self.editingServer = server
        self.initialKeyData = initialKeyData
        self.initialKeyFileName = initialKeyFileName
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

    var body: some View {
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
                        .focused($portFocused)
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
                        Text("支持 OpenSSH / PKCS#8 / SEC1 / PKCS#1 / PuTTY PPK，PEM 或二进制（.bin/.der 等按内容识别，不看扩展名）；加密私钥选完会立刻让输口令，解密后存本机 Keychain。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        // 导入结果内联状态行：成功显示识别结果，失败显示中文原因。
                        if let keyImportStatus {
                            Label(keyImportStatus,
                                  systemImage: keyImportStatusIsError
                                    ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(keyImportStatusIsError ? Color.mistDanger : Color.mistSuccess)
                        }
                        Text("或直接粘贴私钥内容（与导入文件共用同一份内容）：")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $privateKeyPEM)
                            .font(.system(.body, design: .monospaced))
                            .frame(minHeight: 120)
                            .autocapitalization(.none)
                            .autocorrectionDisabled()
                        Button("识别粘贴的私钥") {
                            attemptKeyImport(data: Data(privateKeyPEM.utf8), sourceName: "粘贴内容")
                        }
                        .disabled(privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
                // 第 5 轮 U-07：numberPad 收起入口（只在端口字段聚焦时出现）。
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { portFocused = false }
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
                    // 根因级修复（2026-12-20「选了文件没反应」）：
                    // 1) 必须开 security-scoped 访问再读，否则从「文件」/iCloud
                    //    选的文件读不到（旧代码漏了这一步）；
                    // 2) 读 Data 按内容识别，不再 String(utf8) 读，二进制
                    //    .bin/.der 不再直接失败；
                    // 3) 结果写内联状态行，不只靠 alert（fileImporter dismiss
                    //    时 alert 经常弹不出来）。
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    // H05（部分）：读文件前先查大小，>1MB 直接拒，
                    // 不把大文件整份读进内存再让解析器报错。大小取不到
                    // 时宁可报错让用户换文件，也不盲读。
                    var fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                    if fileSize == nil,
                       let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                       let sizeNumber = attributes[.size] as? NSNumber {
                        fileSize = sizeNumber.intValue
                    }
                    guard let fileSize else {
                        setKeyImportStatus("无法确认文件大小，已取消导入（\(url.lastPathComponent)）", isError: true)
                        return
                    }
                    guard fileSize <= 1_048_576 else {
                        setKeyImportStatus("文件太大（\(fileSize) 字节），不像私钥，已取消导入", isError: true)
                        return
                    }
                    do {
                        let data = try Data(contentsOf: url)
                        attemptKeyImport(data: data, sourceName: url.lastPathComponent)
                    } catch {
                        setKeyImportStatus("读取文件失败：\(error.localizedDescription)", isError: true)
                    }
                case .failure(let error):
                    setKeyImportStatus("选择文件失败：\(error.localizedDescription)", isError: true)
                }
            }
            .onAppear {
                // L05：只导入一次。
                guard !didImportInitialKey, let initialKeyData else { return }
                didImportInitialKey = true
                authMethod = .privateKey
                attemptKeyImport(data: initialKeyData,
                                 sourceName: initialKeyFileName.isEmpty ? "外部文件" : initialKeyFileName)
            }
            // 口令输入用 sheet 不用 alert：与保存失败 alert 同视图叠两个
            // alert 在 SwiftUI 里会互相顶掉，sheet 呈现更稳。
            .sheet(isPresented: $showPassphrasePrompt, onDismiss: {
                // M07：用户取消/下滑关闭时统一清理，不留 pending 口令
                // 状态串到下一次导入/保存；程序关闭（点解密导入）跳过，
                // pending 还要给 confirmPassphrase / 口令错重弹用。
                if passphraseDismissalIsProgrammatic {
                    passphraseDismissalIsProgrammatic = false
                    return
                }
                pendingKeyData = nil
                pendingKeySourceName = ""
                passphraseInput = ""
                saveAfterPassphrase = false
                setKeyImportStatus("已取消：加密私钥未导入", isError: true)
            }) {
                NavigationStack {
                    Form {
                        Section {
                            SecureField("私钥口令", text: $passphraseInput)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } footer: {
                            Text(passphrasePromptMessage)
                        }
                    }
                    .navigationTitle("输入私钥口令")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") {
                                // 清理统一走 sheet 的 onDismiss（M07）。
                                showPassphrasePrompt = false
                            }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("解密导入") {
                                passphraseDismissalIsProgrammatic = true
                                showPassphrasePrompt = false
                                confirmPassphrase()
                            }
                            .disabled(passphraseInput.isEmpty)
                        }
                    }
                }
                .presentationDetents([.medium])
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
                .foregroundStyle(isSelected ? Color.mistOnAccent : Color.primary)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 私钥导入（文件 / 粘贴 / 外部打开共用）

    private func setKeyImportStatus(_ message: String, isError: Bool) {
        keyImportStatus = message
        keyImportStatusIsError = isError
    }

    /// 尝试导入一份私钥数据：成功填规范化 PEM + 内联状态行；
    /// 加密的立刻弹口令框（不等保存）；失败内联显示中文原因。
    private func attemptKeyImport(data: Data, sourceName: String) {
        // M07：新导入不是“保存触发”的，先重置 saveAfter 与旧 pending，
        // 免得上一次保存流程的标记串到这次导入、解密完擅自保存。
        saveAfterPassphrase = false
        pendingKeyData = nil
        passphraseInput = ""
        guard data.count <= 1_048_576 else {
            setKeyImportStatus("内容太大（\(data.count) 字节），不像私钥", isError: true)
            return
        }
        do {
            let normalized = try OpenSSHKeyParser.normalize(data: data, passphrase: nil)
            applyImportedKey(normalized, sourceName: sourceName)
        } catch let error as OpenSSHKeyError where error.isNeedsPassphrase {
            pendingKeyData = data
            pendingKeySourceName = sourceName
            passphraseInput = ""
            passphrasePromptMessage = "\(sourceName) 是加密私钥。输入口令解密导入；解密后以未加密形式存本机 Keychain。"
            setKeyImportStatus("已选 \(sourceName)：加密私钥，请输入口令", isError: false)
            // fileImporter 刚 dismiss 时同视图 alert 可能弹不出来，
            // 稍等一拍再弹（内联状态行已先给出反馈）。
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                showPassphrasePrompt = true
            }
        } catch {
            setKeyImportStatus("导入失败（\(sourceName)）：\(error.localizedDescription)", isError: true)
        }
    }

    private func confirmPassphrase() {
        guard let pendingKeyData else { return }
        do {
            let normalized = try OpenSSHKeyParser.normalize(
                data: pendingKeyData, passphrase: passphraseInput)
            self.pendingKeyData = nil
            passphraseInput = ""
            applyImportedKey(normalized, sourceName: pendingKeySourceName)
            if saveAfterPassphrase {
                saveAfterPassphrase = false
                save()
            }
        } catch let error as OpenSSHKeyError where error.isWrongPassphrase {
            // M06：只有口令不对才重新弹口令框让改（不存坏钥匙）。
            setKeyImportStatus("口令不正确（\(pendingKeySourceName)），请重新输入", isError: true)
            passphrasePromptMessage = "口令不正确，请重新输入。解密后以未加密形式存本机 Keychain。"
            passphraseInput = ""
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                showPassphrasePrompt = true
            }
        } catch {
            // M06：其余错误（格式损坏/不支持等）报原始原因并停，
            // 不再误报“口令不正确”反复弹框；清理 pending 状态。
            let sourceName = pendingKeySourceName
            self.pendingKeyData = nil
            pendingKeySourceName = ""
            passphraseInput = ""
            saveAfterPassphrase = false
            setKeyImportStatus("导入失败（\(sourceName)）：\(error.localizedDescription)", isError: true)
        }
    }

    private func applyImportedKey(_ normalized: NormalizedPrivateKey, sourceName: String) {
        privateKeyPEM = normalized.pem
        authMethod = .privateKey
        var message = "已导入：\(normalized.algorithmDescription) / \(normalized.formatDescription) 格式"
        if normalized.wasEncrypted {
            message += "（已解密，保存后存本机 Keychain）"
        }
        if !normalized.comment.isEmpty {
            message += " · \(normalized.comment)"
        }
        setKeyImportStatus(message, isError: false)
    }

    private func save() {
        var trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        // (第 19 轮 N02) 方括号 IPv6 剥括号再入库：App 内约定入库的 host 是裸 IPv6
        //（快连栏同款）；否则 GeoIP 的 parseIPv6 认不出、按 .notFound 封存 30 天。
        if trimmedHost.hasPrefix("[") && trimmedHost.hasSuffix("]") && trimmedHost.count >= 2 {
            trimmedHost = String(trimmedHost.dropFirst().dropLast())
        }
        let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            errorMessage = "主机不能为空。"
            return
        }
        guard !trimmedUsername.isEmpty else {
            errorMessage = "用户名不能为空。"
            return
        }
        guard !trimmedHost.contains(where: { $0.isWhitespace }),
              !trimmedUsername.contains(where: { $0.isWhitespace }) else {
            errorMessage = "主机和用户名不能包含空格。"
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
        guard group != Self.newGroupOption else {
            errorMessage = "分组名称不合法，请换一个。"
            return
        }
        // 名称留空时用主机名兜底。
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = displayName.isEmpty ? trimmedHost : displayName

        // M04/M05 凭据校验与落库值：
        // - 只校验/保存当前认证方式对应的凭据，另一方式字段里残留的
        //   内容不落库、不覆盖 Keychain 里的旧凭据；
        // - 私钥落库只用规范化后的值（keyToSave），纯空格视为留空，
        //   绝不把空格写进 Keychain 覆盖原钥匙（M04）；
        // - 新建必须填对应凭据（密码认证空密码拦截）；编辑留空表示
        //   不改仅限未切换认证方式时，切换后必须填新方式的凭据（M05）。
        let authMethodSwitched = editingServer.map { $0.authMethod != authMethod } ?? false
        var passwordToSave: String?
        var keyToSave: String?
        if authMethod == .password {
            if password.isEmpty {
                guard editingServer != nil, !authMethodSwitched else {
                    errorMessage = authMethodSwitched
                        ? "已切换为密码认证，请填写密码。"
                        : "请填写密码。"
                    return
                }
            } else {
                passwordToSave = password
            }
        } else {
            // 私钥保存前校验（2026-12-20）：粘贴/导入的任何格式都在这里
            // 规范化成未加密 OpenSSH PEM 再存 Keychain；加密的弹口令框，
            // 解密成功后接着保存；格式不对内联报错，不存坏钥匙。
            let trimmedKey = privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedKey.isEmpty {
                guard editingServer != nil, !authMethodSwitched else {
                    setKeyImportStatus("请先导入或粘贴私钥", isError: true)
                    errorMessage = authMethodSwitched
                        ? "已切换为密钥认证，请先导入或粘贴私钥。"
                        : "请先导入或粘贴私钥。"
                    return
                }
                // 编辑未切换且留空/纯空格：不改原钥匙。
            } else {
                do {
                    let normalized = try OpenSSHKeyParser.normalize(text: trimmedKey, passphrase: nil)
                    privateKeyPEM = normalized.pem
                    keyToSave = normalized.pem
                } catch let error as OpenSSHKeyError where error.isNeedsPassphrase {
                    pendingKeyData = Data(trimmedKey.utf8)
                    pendingKeySourceName = "粘贴的私钥"
                    saveAfterPassphrase = true
                    passphraseInput = ""
                    passphrasePromptMessage = "粘贴的是加密私钥。输入口令解密后保存；解密后以未加密形式存本机 Keychain。"
                    setKeyImportStatus("加密私钥，请输入口令后保存", isError: false)
                    showPassphrasePrompt = true
                    return
                } catch {
                    setKeyImportStatus("私钥无法识别：\(error.localizedDescription)", isError: true)
                    errorMessage = "私钥无法识别：\(error.localizedDescription)"
                    return
                }
            }
        }

        if let server = editingServer {
            // 第 3 轮审计 S-04：Keychain 先写、再落库。写失败就报错、
            // 不关闭本页，也不改服务器记录（全有或全无）；以前 try? 悄悄
            // 吞掉写失败，用户看到“已保存”但密码其实没存进去，下次连接
            // 报 noCredentials。编辑时留空表示不改：只在填了内容时写 Keychain。
            if let passwordToSave {
                do {
                    try KeychainStore.shared.savePassword(passwordToSave, for: server.id)
                } catch {
                    errorMessage = "密码保存失败：\(error.localizedDescription)"
                    return
                }
            }
            if let keyToSave {
                do {
                    try KeychainStore.shared.savePrivateKeyPEM(keyToSave, for: server.id)
                } catch {
                    errorMessage = "私钥保存失败：\(error.localizedDescription)"
                    return
                }
            }
            server.name = finalName
            server.host = trimmedHost
            server.port = port
            server.username = trimmedUsername
            server.group = group
            server.authMethod = authMethod
            server.colorTag = colorTag.rawValue
            store.update(server: server)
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
            // 第 3 轮审计 S-04：Keychain 先写、再入库（同编辑路径），
            // 写失败就报错、不关闭本页，服务器也不入库。
            if let passwordToSave {
                do {
                    try KeychainStore.shared.savePassword(passwordToSave, for: server.id)
                } catch {
                    errorMessage = "密码保存失败：\(error.localizedDescription)"
                    return
                }
            }
            if let keyToSave {
                do {
                    try KeychainStore.shared.savePrivateKeyPEM(keyToSave, for: server.id)
                } catch {
                    errorMessage = "私钥保存失败：\(error.localizedDescription)"
                    return
                }
            }
            store.add(server)
        }
        dismiss()
    }
}
