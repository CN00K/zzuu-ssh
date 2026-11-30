//  zzuu-ssh — 从 SSH 配置导入（v4）：选文件或粘贴 ~/.ssh/config 文本，
//  解析后勾选要导入的条目，一键入库。
//
//  流程：文件选择（.fileImporter，.ssh/config 或任意文本）或粘贴文本 →
//  解析放后台线程（Task.detached，见 SSHConfigImporter.parse）→
//  主线程只收结果列出待导入条目 → 用户勾选 → 复用
//  ServerStore.importDTOs 去重入库（同 host+port+username 跳过）。
//  注意：IdentityFile 只在行上显示路径提示，不读私钥文件；
//  导入的服务器默认密码登录，私钥需用户之后在“密钥管理”里手动导入，
//  界面上有这句说明，不要让用户以为私钥跟着进来了。

import SwiftUI
import UniformTypeIdentifiers

struct SSHConfigImportView: View {
    @Environment(ServerStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var showFileImporter = false
    @State private var pastedText = ""
    @State private var entries: [SSHConfigEntry] = []
    @State private var warnings: [SSHConfigParseWarning] = []
    @State private var selectedIDs = Set<String>()
    @State private var isParsing = false
    @State private var hasParsed = false
    @State private var resultMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("选择配置文件", systemImage: "doc.badge.plus")
                    }
                    Text("选 ~/.ssh/config 或任意文本文件（.ssh/config、config、.txt 都行）。只读内容，不改原文件。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("从文件导入")
                }

                Section {
                    TextEditor(text: $pastedText)
                        .frame(minHeight: 140)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("解析粘贴的文本") {
                        parseText(pastedText)
                    }
                    .disabled(pastedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isParsing)
                } header: {
                    Text("或粘贴配置文本")
                } footer: {
                    Text("示例：\nHost myserver\n  HostName 47.86.47.239\n  User root\n  Port 22")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if isParsing {
                    Section {
                        ProgressView("正在解析…")
                    }
                }

                if hasParsed {
                    if entries.isEmpty {
                        Section {
                            Text("没有解析出可导入的服务器。请检查文件是不是 OpenSSH 配置格式（Host 块 + HostName/User/Port）。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Section {
                            HStack {
                                Text("待导入（\(selectedIDs.count)/\(entries.count) 已选）")
                                Spacer()
                                Button(selectedIDs.count == entries.count ? "全不选" : "全选") {
                                    if selectedIDs.count == entries.count {
                                        selectedIDs.removeAll()
                                    } else {
                                        selectedIDs = Set(entries.map(\.alias))
                                    }
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(Color.mistAccent)
                            }
                            ForEach(entries) { entry in
                                Toggle(isOn: Binding(
                                    get: { selectedIDs.contains(entry.alias) },
                                    set: { on in
                                        if on { selectedIDs.insert(entry.alias) }
                                        else { selectedIDs.remove(entry.alias) }
                                    }
                                )) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.alias)
                                            .font(.headline)
                                            .lineLimit(1)
                                        Text("\(entry.username)@\(entry.host):\(entry.port)")
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        if let identityFile = entry.identityFile {
                                            Text("私钥提示：\(identityFile)")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                                .toggleStyle(.checkbox)
                                // 注意：v3 CI 编译时核对 .checkbox 在 iOS 17 上可用
                                // （ToggleStyle.checkbox 是 iOS 17 新增；若不可用，
                                // 改回默认开关样式，不影响导入逻辑）。
                            }
                        } header: {
                            Text("待导入的服务器")
                        } footer: {
                            Text("私钥不会跟着导入：IdentityFile 只显示路径提示。导入后请在服务器详情里补密码，或到设置 → 密钥管理里手动导入私钥。")
                        }

                        Section {
                            Button("导入已选的 \(selectedIDs.count) 台") {
                                importSelected()
                            }
                            .disabled(selectedIDs.isEmpty)
                        }
                    }

                    if !warnings.isEmpty {
                        Section("解析提醒（\(warnings.count) 条，不影响其他条目导入）") {
                            ForEach(warnings) { warning in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(warning.reason)
                                        .font(.subheadline)
                                    if warning.lineNumber > 0 {
                                        Text("第 \(warning.lineNumber) 行：\(warning.line)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                            }
                        }
                    }
                }

                if let resultMessage {
                    Section {
                        Text(resultMessage)
                            .font(.subheadline)
                    }
                }
            }
            .navigationTitle("从 SSH 配置导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.plainText, .data],
                allowsMultipleSelection: false
            ) { result in
                handleFileResult(result)
            }
            // 注意：allowedContentTypes 用 [.plainText, .data] 是因为
            // ~/.ssh/config 常常没有扩展名，.plainText 未必能命中无扩展名
            // 文件；.data 作兜底。v3 CI 编译/真机时核对无扩展名 config
            // 文件能否被选中；若 .data 让选择器列出过多类型，再收窄。
        }
    }

    // MARK: - 解析（后台线程）与导入（主线程）

    /// 文本解析：解析在后台线程，主线程只收结果写 UI（120Hz 规则）。
    private func parseText(_ text: String) {
        isParsing = true
        hasParsed = false
        resultMessage = nil
        Task.detached(priority: .userInitiated) {
            let defaultUser = NSUserName().isEmpty ? "root" : NSUserName()
            let result = SSHConfigImporter.parse(text: text, defaultUsername: defaultUser)
            await MainActor.run {
                entries = result.entries
                warnings = result.warnings
                selectedIDs = Set(result.entries.map(\.alias))
                isParsing = false
                hasParsed = true
            }
        }
    }

    private func handleFileResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            resultMessage = "选文件失败：\(error.localizedDescription)"
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                resultMessage = "读不到这个文件。"
                return
            }
            isParsing = true
            hasParsed = false
            resultMessage = nil
            Task.detached(priority: .userInitiated) {
                let defaultUser = NSUserName().isEmpty ? "root" : NSUserName()
                let parsed = SSHConfigImporter.parse(data: data, defaultUsername: defaultUser)
                await MainActor.run {
                    entries = parsed.entries
                    warnings = parsed.warnings
                    selectedIDs = Set(parsed.entries.map(\.alias))
                    isParsing = false
                    hasParsed = true
                }
            }
        }
    }

    /// 导入已选条目：复用 ServerStore.importDTOs 去重（同 host+port+username
    /// 跳过），结果用文字告诉用户，不自动关 sheet，方便接着看提醒。
    private func importSelected() {
        let dtos = entries
            .filter { selectedIDs.contains($0.alias) }
            .map { $0.toDTO() }
        let result = store.importDTOs(dtos)
        resultMessage = "导入完成：新增 \(result.imported) 台，跳过 \(result.skipped) 台重复（已在列表里）。"
        if result.imported > 0 {
            selectedIDs.removeAll()
        }
    }
}
