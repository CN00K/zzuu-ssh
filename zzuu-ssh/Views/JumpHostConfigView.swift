//  zzuu-ssh — 跳板机设置：给一台服务器选跳板链（可多跳、排序、删除）
//
//  链存在 JumpHostStore（UserDefaults JSON），不改 Server.swift。
//  改动即保存（setChain），不用另设保存按钮。
//  跳板机本身也是一台已保存的服务器（从服务器列表里挑，排除目标自己
//  与已在链内者）；链里已删除的服务器显示“已删除的服务器”，仍可删。

import SwiftUI
import SwiftData

/// 一台服务器的跳板链编辑页。
/// 由设置页的 JumpHostPickerView 进入（先挑目标服务器，再进本页）。
struct JumpHostConfigView: View {

    let server: Server

    @Environment(\.modelContext) private var modelContext
    @Query(sort: [SortDescriptor(\Server.group), SortDescriptor(\Server.name)])
    private var servers: [Server]

    @State private var chain: [UUID] = []
    @State private var showAddSheet = false

    private var chainServers: [Server?] {
        chain.map { id in servers.first { $0.id == id } }
    }

    private var candidates: [Server] {
        servers.filter { $0.id != server.id && !chain.contains($0.id) }
    }

    var body: some View {
        List {
            Section {
                ForEach(Array(chainServers.enumerated()), id: \.offset) { index, hop in
                    HStack {
                        Text("\(index + 1)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 20, alignment: .trailing)
                        if let hop {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(hop.displayTitle)
                                Text(hop.displayAddress)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Text("已删除的服务器")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    chain.remove(atOffsets: offsets)
                    save()
                }
                .onMove { source, destination in
                    chain.move(fromOffsets: source, toOffset: destination)
                    save()
                }
                if chain.isEmpty {
                    Text("未设置跳板机：直连 \(server.displayTitle)。")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("跳板链")
            } footer: {
                Text("先连第一台跳板机，再逐跳跳到目标服务器；每跳单独校验主机密钥。")
            }

            Section {
                Button {
                    showAddSheet = true
                } label: {
                    Label("添加跳板机", systemImage: "plus")
                }
                .disabled(candidates.isEmpty)
            }
        }
        .navigationTitle(server.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { EditButton() }
        .sheet(isPresented: $showAddSheet) {
            NavigationStack {
                List(candidates) { candidate in
                    Button {
                        chain.append(candidate.id)
                        save()
                        showAddSheet = false
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(candidate.displayTitle)
                            Text(candidate.displayAddress)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .navigationTitle("选择跳板机")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showAddSheet = false }
                    }
                }
            }
        }
        .onAppear {
            chain = JumpHostStore.shared.chain(for: server.id)
        }
    }

    private func save() {
        JumpHostStore.shared.setChain(chain, for: server.id)
    }
}

/// 设置页入口：服务器列表，点入 JumpHostConfigView。
/// 放在本文件里，不再新建文件（SettingsView 的 NavigationLink 指到它）。
struct JumpHostPickerView: View {

    @Query(sort: [SortDescriptor(\Server.group), SortDescriptor(\Server.name)])
    private var servers: [Server]

    /// 第 5 轮 U-17：空态“添加服务器”按钮的 sheet 状态。
    @State private var showAddServer = false

    var body: some View {
        List(servers) { server in
            NavigationLink {
                JumpHostConfigView(server: server)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(server.displayTitle)
                    HStack(spacing: 4) {
                        Text(server.displayAddress)
                        let count = JumpHostStore.shared.chain(for: server.id).count
                        if count > 0 {
                            Text("· \(count) 跳")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("跳板机")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if servers.isEmpty {
                ContentUnavailableView {
                    Label("还没有服务器", systemImage: "server.rack")
                } description: {
                    Text("先添加一台服务器，再为它设置跳板机。")
                } actions: {
                    // 第 5 轮 U-17：空态只有文案没有入口，内联“添加服务器”按钮。
                    Button("添加服务器") {
                        showAddServer = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.mistAccent)
                    .foregroundStyle(Color.mistOnAccent)  // 鼠尾草底配对字：浅色纸白字、深色深墨字
                }
            }
        }
        .sheet(isPresented: $showAddServer) {
            AddServerView(server: nil)
        }
    }
}
