//  zzuu-ssh — F1：密钥管理页（v2 安全部分）
//
// 列出 App 内生成的密钥（名字、创建时间、指纹、装到过哪台服务器），
// 新建密钥、查看/复制公钥、改名、删除、点一台服务器一键安装公钥。
// 密钥生成与 exec 都在后台做，主线程只做 UI（120Hz / 流畅规则）。
// 注意：安装只负责把公钥写进服务器的 authorized_keys；
// 用这把密钥登录服务器是另外一步（见汇报里的待决策项），本页不做。
import SwiftUI
import UIKit

struct KeyManagementView: View {
    @Environment(ServerStore.self) private var serverStore
    @State private var store = GeneratedKeyStore.shared

    @State private var showingNewKey = false
    @State private var newKeyName = ""
    @State private var isCreating = false
    @State private var createError: String?
    @State private var selectedKey: GeneratedKeyRecord?

    var body: some View {
        List {
            if store.sortedKeys.isEmpty {
                Section {
                    Text("还没有生成过密钥。点右上角“新建”生成一把 Ed25519 密钥，私钥只存在本机 Keychain 里，不会上传。")
                        .font(.subheadline)
                        .foregroundStyle(Color.mistSecondaryText)
                }
            } else {
                Section("已生成的密钥") {
                    ForEach(store.sortedKeys) { record in
                        Button {
                            selectedKey = record
                        } label: {
                            keyRow(record)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section {
                Text("私钥只存本机 Keychain，不会上传、不会离开设备。删除密钥只删本机这一份，服务器上的公钥要手动去 authorized_keys 里删。")
                    .font(.footnote)
                    .foregroundStyle(Color.mistSecondaryText)
            }
        }
        .navigationTitle("密钥管理")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    newKeyName = KeyGenerator.defaultName()
                    showingNewKey = true
                } label: {
                    Label("新建", systemImage: "plus")
                }
                .disabled(isCreating)
            }
        }
        .alert("新建密钥", isPresented: $showingNewKey) {
            TextField("密钥名字", text: $newKeyName)
            Button("取消", role: .cancel) {}
            Button("生成") {
                Task { await createKey() }
            }
        } message: {
            Text("生成一把 Ed25519 密钥（Curve25519），私钥存本机 Keychain。")
        }
        .alert("生成失败", isPresented: Binding(
            get: { createError != nil },
            set: { if !$0 { createError = nil } }
        )) {
            Button("好") { createError = nil }
        } message: {
            Text(createError ?? "")
        }
        .sheet(item: $selectedKey) { record in
            NavigationStack {
                KeyDetailView(recordID: record.id, store: store)
            }
        }
        .overlay {
            if isCreating {
                ProgressView("正在生成密钥…")
                    .padding()
                    .mistGlassCard()
            }
        }
    }

    private func keyRow(_ record: GeneratedKeyRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(record.name)
                    .font(.headline)
                    .foregroundStyle(Color.mistPrimaryText)
                Spacer()
                Image(systemName: "key.fill")
                    .foregroundStyle(Color.mistAccent)
            }
            Text("创建于 \(record.createdAt.formatted(date: .numeric, time: .shortened))")
                .font(.caption)
                .foregroundStyle(Color.mistSecondaryText)
            Text(record.fingerprint)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Color.mistSecondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(installedSummary(for: record))
                .font(.caption)
                .foregroundStyle(Color.mistSecondaryText)
        }
        .padding(.vertical, 2)
    }

    private func installedSummary(for record: GeneratedKeyRecord) -> String {
        if record.installedServerIDs.isEmpty { return "未安装到任何服务器" }
        let names = record.installedServerIDs.map { serverName(for: $0) }
        return "已装到：\(names.joined(separator: "、"))"
    }

    private func serverName(for id: UUID) -> String {
        serverStore.servers.first(where: { $0.id == id })?.displayTitle ?? "已删除的服务器"
    }

    private func createKey() async {
        isCreating = true
        createError = nil
        do {
            let record = try await store.createKey(named: newKeyName)
            selectedKey = record
        } catch {
            createError = error.localizedDescription
        }
        isCreating = false
    }
}

// MARK: - 密钥详情：公钥查看/复制、改名、安装、删除

private struct KeyDetailView: View {
    let recordID: UUID
    let store: GeneratedKeyStore

    @Environment(ServerStore.self) private var serverStore
    @Environment(\.dismiss) private var dismiss

    @State private var editedName = ""
    @State private var copiedPublicKey = false
    @State private var selectedServerID: UUID?
    @State private var showingDeleteConfirm = false
    @State private var isInstalling = false
    @State private var installResult: InstallOutcome?

    /// 每次渲染都现查 store，避免改名/安装后详情页拿着旧快照。
    private var record: GeneratedKeyRecord? {
        store.keys.first(where: { $0.id == recordID })
    }

    var body: some View {
        Group {
            if let record {
                detailContent(record)
            } else {
                Text("密钥已被删除")
                    .foregroundStyle(Color.mistSecondaryText)
            }
        }
        .navigationTitle("密钥详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("删除", role: .destructive) {
                    showingDeleteConfirm = true
                }
            }
        }
        .confirmationDialog("删除密钥？", isPresented: $showingDeleteConfirm) {
            Button("删除", role: .destructive) {
                if let record {
                    store.delete(record)
                }
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删本机 Keychain 里的私钥和这条记录。服务器 authorized_keys 里的公钥不会自动撤掉，要手动去服务器上删那一行。")
        }
    }

    private func detailContent(_ record: GeneratedKeyRecord) -> some View {
        List {
            Section("名称") {
                HStack {
                    TextField("密钥名字", text: $editedName)
                    if editedName != record.name {
                        Button("保存") {
                            store.rename(record, to: editedName)
                        }
                    }
                }
                Text("创建于 \(record.createdAt.formatted(date: .numeric, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(Color.mistSecondaryText)
            }
            .onAppear { editedName = record.name }

            Section("公钥") {
                Text(record.publicKeyLine)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                Text(record.fingerprint)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(Color.mistSecondaryText)
                    .textSelection(.enabled)
                Button(copiedPublicKey ? "已复制" : "复制公钥") {
                    UIPasteboard.general.string = record.publicKeyLine
                    copiedPublicKey = true
                }
                .disabled(copiedPublicKey)
            }

            Section("已安装到") {
                if record.installedServerIDs.isEmpty {
                    Text("未安装到任何服务器")
                        .foregroundStyle(Color.mistSecondaryText)
                } else {
                    ForEach(record.installedServerIDs, id: \.self) { serverID in
                        Text(serverName(for: serverID))
                    }
                }
            }

            installSection(record)
        }
    }

    // MARK: 一键安装

    private func installSection(_ record: GeneratedKeyRecord) -> some View {
        Section("安装到服务器") {
            if serverStore.servers.isEmpty {
                Text("还没有服务器，请先在服务器列表里添加一台。")
                    .foregroundStyle(Color.mistSecondaryText)
            } else {
                Picker("选择服务器", selection: $selectedServerID) {
                    Text("请选择").tag(nil as UUID?)
                    ForEach(serverStore.servers) { server in
                        Text(server.displayTitle).tag(server.id as UUID?)
                    }
                }

                if let server = selectedServer {
                    Text("将执行以下命令（安装前请确认）：")
                        .font(.caption)
                        .foregroundStyle(Color.mistSecondaryText)
                    ScrollView(.horizontal, showsIndicators: true) {
                        Text(KeyGenerator.installCommand(publicKeyLine: record.publicKeyLine))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }

                    Button(isInstalling ? "正在安装…" : "确认安装") {
                        Task { await install(record: record, to: server) }
                    }
                    .disabled(isInstalling)

                    if let installResult {
                        installResultView(installResult)
                    }

                    Text("安装用该服务器现有的登录方式（密码或已导入的私钥）连接；若提示主机指纹未确认，请先在服务器列表里连接一次并确认指纹。")
                        .font(.footnote)
                        .foregroundStyle(Color.mistSecondaryText)
                }
            }
        }
    }

    private var selectedServer: Server? {
        guard let selectedServerID else { return nil }
        return serverStore.servers.first(where: { $0.id == selectedServerID })
    }

    private func installResultView(_ result: InstallOutcome) -> some View {
        Group {
            switch result {
            case .installed:
                Label("已安装到服务器", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Color.mistSuccess)
            case .alreadyInstalled:
                Label("这台服务器上本来就有这把公钥，没动", systemImage: "info.circle.fill")
                    .foregroundStyle(Color.mistInfo)
            case .failed(let reason):
                Label("安装失败：\(reason)", systemImage: "xmark.circle.fill")
                    .foregroundStyle(Color.mistDanger)
            }
        }
        .font(.subheadline)
    }

    private func install(record: GeneratedKeyRecord, to server: Server) async {
        isInstalling = true
        installResult = nil
        do {
            // exec 在 NIO 后台线程上跑，不占主线程；结果回来再更新 UI。
            let (output, exitCode) = try await SSHConnectionManager.shared.exec(
                server: server,
                command: KeyGenerator.installCommand(publicKeyLine: record.publicKeyLine)
            )
            let result = KeyGenerator.parseInstallResult(output: output, exitCode: exitCode)
            installResult = result
            if result == .installed || result == .alreadyInstalled {
                store.markInstalled(record.id, on: server.id)
            }
        } catch {
            installResult = .failed(error.localizedDescription)
        }
        isInstalling = false
    }

    private func serverName(for id: UUID) -> String {
        serverStore.servers.first(where: { $0.id == id })?.displayTitle ?? "已删除的服务器"
    }
}
