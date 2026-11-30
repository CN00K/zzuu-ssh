//  zzuu-ssh — 快捷安装（v3）：一键装 Docker / Nginx / Node.js / Python / Git
//
//  安装脚本内置在 App 里（字符串常量，见 script(for:packageManager:)），
//  按 EnvironmentSnapshot 的发行版自动选包管理器（apk / apt / yum / dnf）。
//  执行前 UI（QuickInstallView）把完整命令给用户看，确认后才跑；
//  执行过程靠 exec 的 onOutput 流式回调边跑边显示输出。
//
//  安全说明：脚本里不加 sudo——登录用户须自己有安装权限（自己的 VPS
//  多为 root 直登）；非 root 且无 sudo 免密时会失败，错误原文会展示出来。
//  Docker 装的是发行版自带的包（Ubuntu 的 docker.io、Alpine/CentOS 的
//  docker），不配官方 Docker 仓库：版本旧一点，但一条命令能装完、
//  不用多步加源；要新版 Docker 的用户以后再走官方仓库脚本（不在 v3 做）。

import Foundation

// MARK: - 安装目标

/// 五个一键安装目标：label / 说明 / 对应的 installed 键 / 要查的二进制名。
enum QuickInstallTarget: String, CaseIterable, Identifiable {
    case docker
    case nginx
    case nodejs
    case python
    case git

    var id: String { rawValue }

    var label: String {
        switch self {
        case .docker: return "Docker"
        case .nginx: return "Nginx"
        case .nodejs: return "Node.js"
        case .python: return "Python"
        case .git: return "Git"
        }
    }

    var description: String {
        switch self {
        case .docker: return "容器运行时，装完就能跑 docker ps / docker run"
        case .nginx: return "Web 服务器，装完用 systemctl start nginx 启动"
        case .nodejs: return "Node.js 运行环境（含 npm）"
        case .python: return "Python 3（含 pip）"
        case .git: return "版本控制工具"
        }
    }

    /// EnvironmentSnapshot.installed 里的键。
    var installedKey: String {
        switch self {
        case .docker: return "docker"
        case .nginx: return "nginx"
        case .nodejs: return "node"
        case .python: return "python"
        case .git: return "git"
        }
    }

    /// 装完验证用的二进制名（command -v）。
    var binaryName: String {
        switch self {
        case .docker: return "docker"
        case .nginx: return "nginx"
        case .nodejs: return "node"
        case .python: return "python3"
        case .git: return "git"
        }
    }
}

// MARK: - 流式输出缓冲
//
//  exec 的 onOutput 在后台 Task 上调，不能直接在里面抓 View 的 @State
//  （Swift 6 下 View 结构体不是 Sendable，跨线程抓会报并发错）。
//  所以流式字节先攒进这个 @unchecked Sendable 的缓冲（NSLock 保护），
//  UI 侧另起一个主线程任务每 0.3 秒读一次快照刷到 outputLog。
//  v3 CI 核对：若工程开的是 Swift 5 语言模式，这层缓冲纯属多余但无害。
final class StreamingOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ data: Data) {
        let chunk = String(decoding: data, as: UTF8.self)
        lock.lock()
        text += chunk
        lock.unlock()
    }

    func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return text
    }
}

// MARK: - 服务

/// 无状态：每次 install 都是一次全新 exec。
enum QuickInstallService {

    /// 按目标 + 包管理器拼出完整安装命令；包管理器为 nil 时返回 nil
    /// （调用方提示“无法识别发行版”，不瞎猜命令）。
    /// 注意：apt 的 docker 包名是 docker.io，不是 docker。
    static func script(for target: QuickInstallTarget, packageManager: PackageManager) -> String {
        switch packageManager {
        case .apt:
            switch target {
            case .docker: return "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io"
            case .nginx: return "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y nginx"
            case .nodejs: return "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs npm"
            case .python: return "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y python3 python3-pip"
            case .git: return "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y git"
            }
        case .apk:
            switch target {
            case .docker: return "apk update && apk add --no-cache docker"
            case .nginx: return "apk update && apk add --no-cache nginx"
            case .nodejs: return "apk update && apk add --no-cache nodejs npm"
            case .python: return "apk update && apk add --no-cache python3 py3-pip"
            case .git: return "apk update && apk add --no-cache git"
            }
        case .yum:
            switch target {
            case .docker: return "yum install -y docker"
            case .nginx: return "yum install -y nginx"
            case .nodejs: return "yum install -y nodejs npm"
            case .python: return "yum install -y python3 python3-pip"
            case .git: return "yum install -y git"
            }
        case .dnf:
            switch target {
            case .docker: return "dnf install -y docker"
            case .nginx: return "dnf install -y nginx"
            case .nodejs: return "dnf install -y nodejs npm"
            case .python: return "dnf install -y python3 python3-pip"
            case .git: return "dnf install -y git"
            }
        }
    }

    /// 执行安装：流式输出经 onOutput 回调（后台 Task 上调，UI 自己切主线程）。
    /// 返回（完整输出，退出码）：退出码非 0 不抛错，调用方按退出码报
    /// “安装失败（退出码 X）”并展示输出尾部；连不上 / 超时才抛错。
    static func install(
        server: Server,
        target: QuickInstallTarget,
        packageManager: PackageManager,
        onOutput: ((Data) -> Void)? = nil
    ) async throws -> (output: String, exitCode: Int) {
        let command = script(for: target, packageManager: packageManager)
        return try await SSHConnectionManager.shared.exec(
            server: server,
            command: command,
            onOutput: onOutput
        )
    }

    /// 装完验证：command -v 查二进制在不在。返回 true = 已装好。
    /// 注意：只验证“命令存在”，不验证服务已启动（如 nginx 需另行启动）。
    static func verifyInstalled(server: Server, target: QuickInstallTarget) async -> Bool {
        guard let (output, exitCode) = try? await SSHConnectionManager.shared.exec(
            server: server,
            command: "command -v \(target.binaryName)"
        ), exitCode == 0 else { return false }
        return !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
