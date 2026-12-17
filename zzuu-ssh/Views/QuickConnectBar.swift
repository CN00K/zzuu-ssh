//  zzuu-ssh — 快速连接栏（v2）：列表顶部输入 user@host:port 直接连
//
//  支持的写法（port 可省，默认 22；用户名可省，默认 root）：
//      user@host:port、user@host、host:port、host
//  IPv6 请用方括号：user@[::1]:22、[::1]:22、[::1]。
//  开头的 "ssh://" 前缀顺手去掉（用户从别处复制地址时常见）。
//
//  凭据：栏里可填密码（可选）。快连的服务器是临时建的、不在库里，
//  密码填了就先写进 Keychain（按临时 id），连接时引擎才能读到；
//  连接成功后列表问“是否保存为服务器”，点了保存才入库，
//  密码已经在 Keychain 里跟着 id 走，不用重填。
//  不填密码时只试 Keychain 里已有的凭据——临时 id 没有凭据，
//  一般会报“没有可用的登录凭据”，这是预期的：密钥登录请先保存成服务器。
//  连接失败 / 用户不保存时，临时密码由 ServerListView 下次 onAppear 清掉。

import SwiftUI

/// 快连解析出的连接目标。
struct QuickConnectTarget {
    var username: String
    var host: String
    var port: Int
}

/// 快连解析失败的错误：只带一句中文提示，直接显示在栏下。
struct QuickConnectError: Error {
    let message: String
}

enum QuickConnectParser {
    /// 解析失败返回中文提示（直接显示在栏下），成功返回目标。
    static func parse(_ input: String) -> Result<QuickConnectTarget, QuickConnectError> {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return .failure(QuickConnectError(message: "请输入地址，例如 root@1.2.3.4:22。"))
        }
        // "ssh://user@host:22" 这类复制来的地址：去前缀、去尾部斜杠。
        if let schemeRange = text.range(of: "://") {
            text = String(text[schemeRange.upperBound...])
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !text.contains(" ") else {
            return .failure(QuickConnectError(message: "地址里不能有空格。"))
        }

        // 用户名：第一个 "@" 之前；没有 "@" 时默认 root。
        var username = "root"
        var hostPort = text
        if let atIndex = text.firstIndex(of: "@") {
            let userPart = String(text[..<atIndex])
            guard !userPart.isEmpty else {
                return .failure(QuickConnectError(message: "用户名不能为空，例如 root@1.2.3.4。"))
            }
            guard !userPart.contains("@"), !userPart.contains(":") else {
                return .failure(QuickConnectError(message: "用户名格式不对。"))
            }
            username = userPart
            hostPort = String(text[text.index(after: atIndex)...])
            guard !hostPort.isEmpty else {
                return .failure(QuickConnectError(message: "主机不能为空。"))
            }
        }

        // host 与 port：方括号 IPv6、host:port、裸 host 三种。
        var host = ""
        var port = 22
        if hostPort.hasPrefix("[") {
            guard let close = hostPort.firstIndex(of: "]") else {
                return .failure(QuickConnectError(message: "IPv6 地址请写成 [::1]:22 的形式。"))
            }
            host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<close])
            let rest = String(hostPort[hostPort.index(after: close)...])
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else {
                    return .failure(QuickConnectError(message: "端口请写在 ] 后面，例如 [::1]:22。"))
                }
                let portText = String(rest.dropFirst())
                guard let parsed = parsePort(portText) else {
                    return .failure(QuickConnectError(message: "端口必须是 1–65535 之间的数字。"))
                }
                port = parsed
            }
        } else if hostPort.contains(":") {
            // 冒号多于一个且没加方括号：多半是裸 IPv6，提示加方括号。
            let colonCount = hostPort.filter { $0 == ":" }.count
            guard colonCount == 1 else {
                return .failure(QuickConnectError(message: "IPv6 地址请用方括号，例如 [::1]:22。"))
            }
            let parts = hostPort.split(separator: ":", omittingEmptySubsequences: false)
            host = String(parts[0])
            guard let parsed = parsePort(String(parts[1])) else {
                return .failure(QuickConnectError(message: "端口必须是 1–65535 之间的数字。"))
            }
            port = parsed
        } else {
            host = hostPort
        }

        guard !host.isEmpty else {
            return .failure(QuickConnectError(message: "主机不能为空。"))
        }
        guard !host.contains("/") else {
            return .failure(QuickConnectError(message: "主机里不能有 /，只输 user@host:port。"))
        }
        return .success(QuickConnectTarget(username: username, host: host, port: port))
    }

    private static func parsePort(_ text: String) -> Int? {
        guard !text.isEmpty, text.allSatisfy({ $0.isNumber }),
              let port = Int(text), (1...65535).contains(port) else {
            return nil
        }
        return port
    }
}

/// 列表顶部的快连栏：地址输入框 + 密码（可选）+ 连接按钮。
/// onConnect 由 ServerListView 接：建临时 Server、登记快连、调 connect(to:)。
struct QuickConnectBar: View {
    var onConnect: (QuickConnectTarget, String?) -> Void

    @State private var input = ""
    @State private var password = ""
    @State private var hint: String?

    var body: some View {
        // 与预览图对齐：快连输入收敛进「快速连接」小节卡的下半部，
        // 只留一行输入（地址 + 密码 + 连接），不再自带卡片和示例行；
        // 解析失败的中文提示仍在输入行下方显示。
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("user@host:port", text: $input)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .onSubmit(connectTapped)
                SecureField("密码（可选）", text: $password)
                    // 第 5 轮 U-24：固定 maxWidth 120 在大字号下挤不下地址框 +
                    // 密码框 + 连接按钮，改最小宽 60、最大宽 160，让它能伸缩。
                    .frame(minWidth: 60, maxWidth: 160)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("连接", action: connectTapped)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.mistOnAccent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.mistAccent, in: Capsule())
                    .buttonStyle(.plain)
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
            }
            if let hint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(Color.mistDanger)
            }
        }
    }

    private func connectTapped() {
        switch QuickConnectParser.parse(input) {
        case .failure(let error):
            hint = error.message
        case .success(let target):
            hint = nil
            // 密码用完即清：栏里不留密码明文；Keychain 里那份按临时 id 存，
            // 保存 / 失败清理都由 ServerListView + ServerStore 管。
            let enteredPassword = password.isEmpty ? nil : password
            password = ""
            onConnect(target, enteredPassword)
        }
    }
}
