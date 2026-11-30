//  zzuu-ssh — SSH 配置导入解析器（v4）：解析 OpenSSH ~/.ssh/config 格式
//
//  纯解析，不碰文件系统、不读私钥、不联网、不碰 UI，可在后台线程跑。
//  规则（OpenSSH config 语义的子集，只取导入服务器列表需要的部分）：
//  - `Host <别名...>` 开一个块；一块多个别名 → 每个别名生成一条待导入条目。
//  - 认的键（大小写不敏感，`键 值` 或 `键=值` 都行）：HostName、User、Port、
//    IdentityFile；其余键忽略（不报错也不存）。
//  - `Host *`（全部别名都含 * ? ! 的通配块）只读全局默认值，不生成条目；
//    混合块（`Host web *.example.com`）按普通块生成非通配别名的条目，
//    通配别名逐个跳过并记警告；后面块缺 HostName / User / Port 时用
//    全局默认值补。
//  - HostName 缺省 → 用别名本身当 host（OpenSSH 的默认行为）。
//  - User 缺省 → 全局 User，仍缺省 → 调用方给的 defaultUsername
//    （默认传 NSUserName()，空则 "root"；见 parse 的参数注释）。
//  - Port 缺省 → 22；Port 非法 → 记一条警告、用 22。
//  - IdentityFile 只记录路径字符串作界面提示，绝不读私钥文件；
//    私钥仍需用户在导入后手动进“密钥管理”导入（界面上写明）。
//  - `Include` 不展开（iOS 沙箱读不到任意路径，且导入的是文本/文件内容
//    本身）：记一条警告，继续解析其余行。
//  - 解析失败的行只记警告（带行号与原文），不抛错、不崩；整份文件
//    没有任何可导入条目时 entries 为空、warnings 说明原因。

import Foundation

/// 一条待导入的服务器（解析结果，尚未入库）。
struct SSHConfigEntry: Identifiable, Equatable {
    var id: String { alias }
    /// Host 别名：导入后即服务器名字。
    var alias: String
    /// HostName（缺省时等于 alias）。
    var host: String
    var port: Int
    var username: String
    /// IdentityFile 路径（仅提示用；为 nil 表示配置里没写）。
    var identityFile: String?
    /// 该条目来自第几行 Host（调试/展示用）。
    var sourceLine: Int

    /// 转成 ServerStore.importDTOs 吃的 DTO。authMethod 固定 password：
    /// 即使写了 IdentityFile，私钥文件本身并不在 iOS 上，导入后用户需
    /// 手动在“密钥管理”里导入私钥再改认证方式——不要谎称已带私钥。
    func toDTO() -> ServerExportDTO {
        ServerExportDTO(
            name: alias,
            host: host,
            port: port,
            username: username,
            group: "",
            authMethod: AuthMethod.password.rawValue,
            isFavorite: false,
            colorTag: ServerColorTag.none.rawValue
        )
    }
}

/// 一行解析问题：只记下来给界面列出来，不中断解析。
struct SSHConfigParseWarning: Identifiable, Equatable {
    let id = UUID()
    var lineNumber: Int
    /// 原行（截断到 200 字防超长行撑爆界面）。
    var line: String
    var reason: String
}

/// 解析结果：可导入条目 + 警告行。
struct SSHConfigParseResult {
    var entries: [SSHConfigEntry]
    var warnings: [SSHConfigParseWarning]
}

enum SSHConfigImporter {

    /// 解析 OpenSSH 配置文本。
    /// - Parameters:
    ///   - text: 配置文件全文。
    ///   - defaultUsername: User 全缺省时的用户名；调用方传
    ///     `NSUserName().isEmpty ? "root" : NSUserName()`。
    ///     注意：v3 CI 编译时核对 NSUserName() 在 iOS 上的返回值
    ///     （沙箱 App 里它未必是真用户名，空串时已兜底 "root"）。
    static func parse(text: String, defaultUsername: String = "root") -> SSHConfigParseResult {
        var entries: [SSHConfigEntry] = []
        var warnings: [SSHConfigParseWarning] = []
        // 全局默认值（来自 Host * 块）：只做补缺，不生成条目。
        var globalHostName: String?
        var globalUser: String?
        var globalPort: Int?
        var globalIdentityFile: String?

        // 当前块：别名列表 + 各键（同一块内后写的覆盖先写的，取最后一次）。
        var currentAliases: [String] = []
        var currentLine = 0
        var currentHostName: String?
        var currentUser: String?
        var currentPort: Int?
        var currentIdentityFile: String?
        var currentIsGlobal = false

        func flushBlock() {
            guard !currentAliases.isEmpty else { return }
            if currentIsGlobal {
                // Host * 块：只记全局默认值。
                if globalHostName == nil { globalHostName = currentHostName }
                if globalUser == nil { globalUser = currentUser }
                if globalPort == nil { globalPort = currentPort }
                if globalIdentityFile == nil { globalIdentityFile = currentIdentityFile }
                return
            }
            for alias in currentAliases {
                // 通配别名（* ? !）不生成条目：它不是一台具体服务器。
                if alias.contains("*") || alias.contains("?") || alias.contains("!") {
                    warnings.append(SSHConfigParseWarning(
                        lineNumber: currentLine,
                        line: "Host \(alias)",
                        reason: "通配 Host（\(alias)）不是具体服务器，已跳过，只作默认值参考。"
                    ))
                    continue
                }
                // 同名别名重复出现：留第一条，后面的记警告跳过。
                if entries.contains(where: { $0.alias == alias }) {
                    warnings.append(SSHConfigParseWarning(
                        lineNumber: currentLine,
                        line: "Host \(alias)",
                        reason: "别名“\(alias)”重复出现，只保留第一次出现的配置。"
                    ))
                    continue
                }
                let host = currentHostName ?? globalHostName ?? alias
                let username = currentUser ?? globalUser ?? defaultUsername
                let port = currentPort ?? globalPort ?? 22
                entries.append(SSHConfigEntry(
                    alias: alias,
                    host: host,
                    port: port,
                    username: username,
                    identityFile: currentIdentityFile ?? globalIdentityFile,
                    sourceLine: currentLine
                ))
            }
        }

        let lines = text.components(separatedBy: .newlines)
        for (index, rawLine) in lines.enumerated() {
            let lineNumber = index + 1
            // 去注释：# 只有在行首或空白之后才开始注释（值里带 # 的极少见，
            // 这样切最接近 OpenSSH 行为；值本身含 # 的配置会被截断，属已知局限）。
            let code = stripComment(rawLine)
            let trimmed = code.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            // 键与值：`键=值` 或 `键 值`；值可能含空格（如 IdentityFile 路径），
            // 只在第一个空白/= 处切一次，值整体保留再 trim。
            let (key, value) = splitKeyValue(trimmed)
            guard let key, let value else {
                warnings.append(SSHConfigParseWarning(
                    lineNumber: lineNumber,
                    line: String(trimmed.prefix(200)),
                    reason: "看不懂这一行（没有“键 值”结构），已跳过。"
                ))
                continue
            }
            let lowerKey = key.lowercased()

            switch lowerKey {
            case "host":
                flushBlock()
                // (第 12 轮 R12-N06) 别名按空白字符集切：以前只按单个空格切，
                // `Host a\tb`（Tab 分隔，OpenSSH 合法）会被当成一个别名 "a\tb"。
                currentAliases = value.split(whereSeparator: \.isWhitespace).map(String.init)
                currentLine = lineNumber
                currentHostName = nil
                currentUser = nil
                currentPort = nil
                currentIdentityFile = nil
                // 全部别名都是通配符时才按全局块处理（第 12 轮 R12-N06）：
                // 以前只要有一个通配就整块按全局处理，`Host web *.example.com`
                // 这种合法写法里 web 永远导不出来。混合块按普通块走，通配别名
                // 由 flushBlock 逐个跳过并记警告。
                currentIsGlobal = !currentAliases.isEmpty && currentAliases.allSatisfy { $0 == "*" || $0.contains("*") || $0.contains("?") || $0.contains("!") }
                if currentAliases.isEmpty {
                    warnings.append(SSHConfigParseWarning(
                        lineNumber: lineNumber,
                        line: String(trimmed.prefix(200)),
                        reason: "Host 后面没有别名，已跳过。"
                    ))
                }
            case "hostname":
                guard !currentAliases.isEmpty else {
                    warnings.append(SSHConfigParseWarning(
                        lineNumber: lineNumber, line: String(trimmed.prefix(200)),
                        reason: "HostName 写在任何 Host 块之前，已忽略。"
                    ))
                    continue
                }
                currentHostName = value
            case "user":
                guard !currentAliases.isEmpty else {
                    warnings.append(SSHConfigParseWarning(
                        lineNumber: lineNumber, line: String(trimmed.prefix(200)),
                        reason: "User 写在任何 Host 块之前，已忽略。"
                    ))
                    continue
                }
                currentUser = value
            case "port":
                guard !currentAliases.isEmpty else {
                    warnings.append(SSHConfigParseWarning(
                        lineNumber: lineNumber, line: String(trimmed.prefix(200)),
                        reason: "Port 写在任何 Host 块之前，已忽略。"
                    ))
                    continue
                }
                if let port = Int(value), (1...65535).contains(port) {
                    currentPort = port
                } else {
                    warnings.append(SSHConfigParseWarning(
                        lineNumber: lineNumber, line: String(trimmed.prefix(200)),
                        reason: "Port“\(value)”不是 1–65535 的端口号，这台用默认 22。"
                    ))
                }
            case "identityfile":
                guard !currentAliases.isEmpty else {
                    warnings.append(SSHConfigParseWarning(
                        lineNumber: lineNumber, line: String(trimmed.prefix(200)),
                        reason: "IdentityFile 写在任何 Host 块之前，已忽略。"
                    ))
                    continue
                }
                // 同一块多个 IdentityFile：只记第一个，其余忽略并记警告。
                if currentIdentityFile == nil {
                    currentIdentityFile = expandTilde(value)
                } else {
                    warnings.append(SSHConfigParseWarning(
                        lineNumber: lineNumber, line: String(trimmed.prefix(200)),
                        reason: "一块里写了多个 IdentityFile，只记录第一个。"
                    ))
                }
            case "include":
                warnings.append(SSHConfigParseWarning(
                    lineNumber: lineNumber, line: String(trimmed.prefix(200)),
                    reason: "Include 不展开：只解析当前文件内容，被包含的文件不会被导入。"
                ))
            default:
                // 其余 OpenSSH 键（ProxyJump、ForwardAgent 等）与导入无关，直接忽略，不记警告。
                break
            }
        }
        flushBlock()
        return SSHConfigParseResult(entries: entries, warnings: warnings)
    }

    /// Data 版入口：UTF-8 解不开时按失败处理，返回空条目 + 一条警告
    /// （调用方直接展示，不抛错）。
    static func parse(data: Data, defaultUsername: String = "root") -> SSHConfigParseResult {
        guard let text = String(data: data, encoding: .utf8) else {
            return SSHConfigParseResult(entries: [], warnings: [
                SSHConfigParseWarning(
                    lineNumber: 0, line: "",
                    reason: "文件不是 UTF-8 文本，读不出来。请确认选的是 ~/.ssh/config 或纯文本文件。"
                )
            ])
        }
        return parse(text: text, defaultUsername: defaultUsername)
    }

    // MARK: - 小工具（纯函数）

    /// 去掉行尾注释：# 在行首或空白后才算注释开始。
    private static func stripComment(_ line: String) -> String {
        var previousWasSpace = true
        for (offset, ch) in line.enumerated() {
            if ch == "#" && previousWasSpace {
                return String(line.prefix(offset))
            }
            previousWasSpace = ch == " " || ch == "\t"
        }
        return line
    }

    /// `键=值` / `键 值` 切成（键，值）；切不开返回（nil, nil）。
    /// 值里的 `=` 和空格保留（IdentityFile 路径可能含空格）。
    private static func splitKeyValue(_ trimmed: String) -> (String?, String?) {
        // 先找 `=`：`HostName=example.com` 这种。
        if let eq = trimmed.firstIndex(of: "=") {
            let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !value.isEmpty else { return (nil, nil) }
            return (key, value)
        }
        // 再找空白：`HostName example.com`。
        let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 2 else { return (nil, nil) }
        let key = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !value.isEmpty else { return (nil, nil) }
        return (key, value)
    }

    /// `~/...` 展开成家目录绝对路径（只作显示用，不读文件）。
    /// 注意：v3 CI 编译时核对 FileManager.default.homeDirectoryForCurrentUser
    /// 在 iOS 沙箱里的返回值；展开失败时原样返回，不影响导入。
    private static func expandTilde(_ path: String) -> String {
        guard path.hasPrefix("~/") || path == "~" else { return path }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == "~" { return home }
        return home + String(path.dropFirst(1))
    }
}
