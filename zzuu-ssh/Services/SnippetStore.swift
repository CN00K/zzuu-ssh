//  zzuu-ssh — 快捷命令 / 代码片段：UserDefaults 存，Codable
import Foundation

/// 一条代码片段：点一下就把命令发进终端。
/// 注意：发送时不自动加回车（除非命令本身以换行结尾），由用户自己按回车确认执行。
struct Snippet: Codable, Identifiable, Equatable {
    var id: UUID
    /// 显示名字
    var name: String
    /// 命令文本
    var command: String
    /// 分组（"" = 未分组）
    var group: String

    init(id: UUID = UUID(), name: String, command: String, group: String = "") {
        self.id = id
        self.name = name
        self.command = command
        self.group = group
    }
}

/// 片段仓库：UserDefaults 存 JSON 数组；@Observable 供 SwiftUI 直接读。
@Observable
final class SnippetStore {
    private static let storageKey = "zzuu-ssh.snippets"

    var snippets: [Snippet] {
        didSet { save() }
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([Snippet].self, from: data) {
            self.snippets = decoded
        } else {
            self.snippets = []
        }
    }

    /// 按分组归类；group 为 "" 的归到“未分组”
    var grouped: [(group: String, items: [Snippet])] {
        let dict = Dictionary(grouping: snippets) { $0.group.isEmpty ? "未分组" : $0.group }
        return dict.keys.sorted().map { (group: $0, items: dict[$0] ?? []) }
    }

    /// 全部分组名（去重、排序，不含 ""）
    var groups: [String] {
        Array(Set(snippets.map(\.group))).filter { !$0.isEmpty }.sorted()
    }

    func add(name: String, command: String, group: String = "") {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedCommand.isEmpty else { return }
        snippets.append(Snippet(
            name: trimmedName,
            command: trimmedCommand,
            group: group.trimmingCharacters(in: .whitespacesAndNewlines)
        ))
    }

    func update(_ snippet: Snippet, name: String, command: String, group: String) {
        guard let index = snippets.firstIndex(of: snippet) else { return }
        snippets[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        snippets[index].command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        snippets[index].group = group.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func delete(_ snippet: Snippet) {
        snippets.removeAll { $0.id == snippet.id }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(snippets) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}
