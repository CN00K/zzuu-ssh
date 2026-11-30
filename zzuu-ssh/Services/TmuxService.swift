//  zzuu-ssh — tmux 会话管理（F20）
//
//  查会话用 SSHConnectionManager.exec 跑 `tmux ls`（每次新开一条独立连接，
//  与终端连接分开）；接入 / 新建直接往当前 shell 发命令（走
//  TerminalDataSource.send，跟用户在终端里敲命令完全一样，tmux 接管
//  当前终端）；杀会话用 exec 跑 kill-session（不用进 shell）。
//  只支持远程服务器：本地 iSH 没有 tmux 接线，TmuxSessionView 在本地会话
//  里不出现入口（见 TerminalPageView 的接线）。
//  注意：本机无 Swift 工具链，未编译过；exec 签名以
//  SSHConnectionManager.swift 为准已核对，v3 CI 编译时再核一次。

import Foundation

// MARK: - 会话

struct TmuxSession: Identifiable, Equatable {
    var name: String
    /// 窗口数。
    var windows: Int
    /// 创建时间（tmux 给的 unix 秒；解析不到时为 nil）。
    var createdAt: Date?

    var id: String { name }
}

// MARK: - 错误（中文）

enum TmuxError: Error, LocalizedError {
    /// tmux 没装（命令不存在 / 找不到 tmux）。
    case notInstalled
    /// tmux 装了但没有运行中的会话（`tmux ls` 报 no server / no sessions）。
    case noSessions
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return "这台服务器没有安装 tmux（先装 tmux 再用：Debian/Ubuntu 用 apt install tmux，RHEL/CentOS 用 yum install tmux）"
        case .noSessions:
            return "没有运行中的 tmux 会话"
        case .commandFailed(let reason):
            return "tmux 操作失败：\(reason)"
        }
    }
}

// MARK: - 服务

/// 无状态：每次调用都是独立 exec，不持有连接、不缓存会话列表。
enum TmuxService {
    /// 列出已有会话。tmux 没装 → .notInstalled；没有会话 → .noSessions。
    static func list(server: Server) async throws -> [TmuxSession] {
        // -F 固定输出格式：名字<TAB>窗口数<TAB>创建时间（unix 秒），
        // 比解析 `tmux ls` 的自然语言输出稳。
        let (output, exitCode) = try await SSHConnectionManager.shared.exec(
            server: server,
            command: "tmux ls -F '#{session_name}\t#{session_windows}\t#{session_created}' 2>&1"
        )
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if exitCode != 0 || trimmed.isEmpty {
            if trimmed.contains("command not found") || trimmed.contains("not found")
                || trimmed.contains("No such file") {
                throw TmuxError.notInstalled
            }
            if trimmed.contains("failed to connect")
                || trimmed.contains("no server running")
                || trimmed.contains("can't find session")
                || trimmed.contains("no sessions") {
                throw TmuxError.noSessions
            }
            throw TmuxError.commandFailed(trimmed.isEmpty ? "退出码 \(exitCode)" : trimmed)
        }
        var sessions: [TmuxSession] = []
        for line in trimmed.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 2 else { continue }
            let name = String(fields[0])
            let windows = Int(fields[1]) ?? 1
            let created: Date?
            if fields.count >= 3, let timestamp = Double(fields[2]) {
                created = Date(timeIntervalSince1970: timestamp)
            } else {
                created = nil
            }
            sessions.append(TmuxSession(name: name, windows: windows, createdAt: created))
        }
        return sessions.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 接入一个会话：往当前 shell 发 `tmux attach -t <名字>`。
    /// 名字做 shell 转义（单引号包裹，内含单引号时闭合再转义），防注入。
    static func attach(sessionName: String, dataSource: any TerminalDataSource) {
        dataSource.send(Data("tmux attach -t \(shellEscape(sessionName))\n".utf8))
    }

    /// 新建一个会话：往当前 shell 发 `tmux new -s <名字>`。
    /// 名字为空时不带 -s（tmux 自己编号）。
    static func newSession(name: String, dataSource: any TerminalDataSource) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            dataSource.send(Data("tmux new\n".utf8))
        } else {
            dataSource.send(Data("tmux new -s \(shellEscape(trimmed))\n".utf8))
        }
    }

    /// 杀一个会话：exec 跑 kill-session（不经过当前 shell，当前终端不受影响）。
    static func killSession(name: String, server: Server) async throws {
        let (_, exitCode) = try await SSHConnectionManager.shared.exec(
            server: server,
            command: "tmux kill-session -t \(shellEscape(name)) 2>&1"
        )
        guard exitCode == 0 else {
            throw TmuxError.commandFailed("退出码 \(exitCode)")
        }
    }

    /// shell 单引号转义：'a'b' → 'a'\''b'，整个串包在单引号里。
    static func shellEscape(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
