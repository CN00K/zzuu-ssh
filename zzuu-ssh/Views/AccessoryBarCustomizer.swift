//  zzuu-ssh — 扩展栏自定义（F19）：顺序、显示/隐藏，存 UserDefaults。
//
// 入口：终端页长按扩展栏，或悬浮按钮菜单里的“自定义扩展栏”。
// Ctrl / Alt 是粘滞修饰键（U2），Esc 不粘滞——这里只管顺序与显隐，不管粘滞逻辑。
import SwiftUI

struct AccessoryBarCustomizer: View {
    @Environment(AppSettings.self) private var settings
    var onClose: () -> Void

    var body: some View {
        @Bindable var settings = settings
        NavigationStack {
            List {
                Section("已显示（可拖动排序）") {
                    ForEach(settings.accessoryKeys) { key in
                        HStack {
                            keyLabel(key)
                            Spacer()
                            if key.isModifier {
                                Text("粘滞")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onMove { source, destination in
                        settings.accessoryKeys.move(fromOffsets: source, toOffset: destination)
                    }
                    .onDelete { offsets in
                        settings.accessoryKeys.remove(atOffsets: offsets)
                    }
                }

                Section("未显示（点一下加回扩展栏）") {
                    ForEach(hiddenKeys) { key in
                        Button {
                            settings.accessoryKeys.append(key)
                        } label: {
                            keyLabel(key)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section {
                    Button("恢复默认扩展栏") {
                        settings.accessoryKeys = AccessoryKey.default
                    }
                }
            }
            .navigationTitle("自定义扩展栏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成", action: onClose)
                }
                ToolbarItem(placement: .primaryAction) {
                    EditButton()
                }
            }
        }
    }

    private var hiddenKeys: [AccessoryKey] {
        AccessoryKey.allCases.filter { !settings.accessoryKeys.contains($0) }
    }

    private func keyLabel(_ key: AccessoryKey) -> some View {
        HStack(spacing: 8) {
            if let image = key.systemImage {
                Image(systemName: image)
                    .frame(width: 22)
            }
            if !key.title.isEmpty {
                Text(key.title)
                    .font(.system(.body, design: .monospaced))
            }
            if key == .snippets {
                Text("打开代码片段")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if key == .hideKeyboard {
                Text("收起键盘")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
