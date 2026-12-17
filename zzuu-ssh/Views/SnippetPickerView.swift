//  zzuu-ssh — 代码片段选择器：点一条就把命令发进终端（不自动加回车，
// 除非片段本身以换行结尾）；可增删改。
import SwiftUI

struct SnippetPickerView: View {
    @Bindable var store: SnippetStore
    /// 点一条片段时回调（由终端页发进 dataSource）
    var onSelect: (Snippet) -> Void
    var onClose: () -> Void

    @State private var showingEditor = false
    @State private var editingSnippet: Snippet?
    @State private var deleteTarget: Snippet?

    var body: some View {
        NavigationStack {
            Group {
                if store.snippets.isEmpty {
                    ContentUnavailableView(
                        "还没有片段",
                        systemImage: "text.quote",
                        description: Text("点右上角 + 新建一条常用命令，下次一点就发进终端。")
                    )
                } else {
                    List {
                        ForEach(store.grouped, id: \.group) { section in
                            Section(section.group) {
                                ForEach(section.items) { snippet in
                                    Button {
                                        onSelect(snippet)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(snippet.name)
                                                .foregroundStyle(Color.mistPrimaryText)
                                            Text(snippet.command)
                                                .font(.system(.caption, design: .monospaced))
                                                .foregroundStyle(Color.mistSecondaryText)
                                                .lineLimit(2)
                                        }
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        Button(role: .destructive) {
                                            deleteTarget = snippet
                                        } label: {
                                            Label("删除", systemImage: "trash")
                                        }
                                        .tint(Color.mistDestructiveBackground)
                                        Button {
                                            editingSnippet = snippet
                                            showingEditor = true
                                        } label: {
                                            Label("编辑", systemImage: "pencil")
                                        }
                                        .tint(Color.mistSwipeBackground)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("代码片段")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onClose)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        editingSnippet = nil
                        showingEditor = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    // (第 16 轮 N01) 纯图标按钮补 label。
                    .accessibilityLabel("新建代码片段")
                }
            }
            .sheet(isPresented: $showingEditor) {
                SnippetEditorView(
                    store: store,
                    editing: editingSnippet,
                    onDone: { showingEditor = false }
                )
            }
            .alert("删除这条片段？", isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            )) {
                Button("删除", role: .destructive) {
                    if let target = deleteTarget { store.delete(target) }
                    deleteTarget = nil
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
            } message: {
                Text(deleteTarget?.name ?? "")
            }
        }
    }
}

/// 新增 / 编辑片段的表单
private struct SnippetEditorView: View {
    var store: SnippetStore
    var editing: Snippet?
    var onDone: () -> Void

    @State private var name = ""
    @State private var command = ""
    @State private var group = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("片段") {
                    TextField("名字，例如：看日志", text: $name)
                    TextField("命令", text: $command, axis: .vertical)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("分组（可选）", text: $group)
                }
                Section {
                    Text("发送时不自动加回车，由你自己按回车确认执行；想一点就执行，就在命令末尾加一个换行。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(editing == nil ? "新建片段" : "编辑片段")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onDone)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if let editing {
                            store.update(editing, name: name, command: command, group: group)
                        } else {
                            store.add(name: name, command: command, group: group)
                        }
                        onDone()
                    }
                    .disabled(
                        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }
            .onAppear {
                name = editing?.name ?? ""
                command = editing?.command ?? ""
                group = editing?.group ?? ""
            }
        }
    }
}
