//  zzuu-ssh — 终端会话录制 / 回放（F8，asciinema cast v2）+ 分享匿名化（U28）
//
//  录制只录输出，不录输入：TerminalPageView 的 pump 里把 dataSource.output
//  的字节喂给 recorder.record(_:)，键盘输入（send 回调）从不经过这里，
//  密码之类敏感输入不会进录制文件。
//  格式：asciinema cast v2，第一行 header JSON，之后每行 [时间, "o", 文本]。
//  文件存 Documents/Recordings/<时间戳>.cast。
//  线程：录制事件在后台串行队列攒，文件写在后台；主线程只翻 isRecording
//  状态。输出按帧合并的 OutputCoalescer 不动，录制是 pump 里的另一路分叉，
//  不影响终端渲染帧率。
//  注意：本机无 Swift 工具链，未编译过；API 拿不准处已留注释，v3 CI 编译时核对。

import Foundation
import SwiftUI

// MARK: - 录制文件

struct TerminalRecording: Identifiable, Equatable {
    var url: URL
    /// 文件名（不含 .cast）。
    var name: String { url.deletingPathExtension().lastPathComponent }
    var createdAt: Date?
    var size: Int64

    var id: String { url.path }
}

// MARK: - 录制器

/// 录制器：一个会话一份（TerminalPageView 持有），start/stop 配对使用。
/// stop 时把事件写成 .cast 文件；start 时若上次没 stop 干净，先丢弃旧事件。
/// 刻意不用 @MainActor / @Observable：record(_:) 由后台 pump 线程直接调，
/// 锁保护状态；录制开关的 UI 状态由 TerminalPageView 用自己的 @State 镜像
///（start/stop 都在主线程调，调完同步改 @State），不靠观察本类。
final class TerminalRecorder {
    /// 正在录制（终端页工具栏的录制按钮据此变红；锁保护，任意线程可读）。
    var isRecording: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isRecording
    }
    /// 本次录制已攒的输出字节数（超上限时自动停并截断，见 maxBytes）。
    var recordedBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return _recordedBytes
    }
    /// 本次录制是否因超上限被截断（只记在这里供汇报 / 调试，不报错）。
    var truncated: Bool {
        lock.lock(); defer { lock.unlock() }
        return _truncated
    }

    private let lock = NSLock()
    private var _isRecording = false
    private var _recordedBytes = 0
    private var _truncated = false

    /// 单次录制上限 64MB：超过就自动停（不让一次 cat 大文件把内存吃爆）。
    static let maxBytes = 64 * 1024 * 1024

    static var recordingsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Recordings", isDirectory: true)
    }

    private var startDate = Date()
    private var startCols = 80
    private var startRows = 24
    private var events: [(time: Double, text: String)] = []

    /// 开始录制（主线程调）。若上次没 stop 干净，先丢弃旧事件。
    func start(cols: Int = 80, rows: Int = 24) {
        lock.lock()
        events = []
        _recordedBytes = 0
        _truncated = false
        startDate = Date()
        startCols = cols > 0 ? cols : 80
        startRows = rows > 0 ? rows : 24
        _isRecording = true
        lock.unlock()
    }

    /// 只录输出字节：调用方只传 dataSource.output 的 chunk，任意线程可调。
    /// 非 UTF-8 字节用 String(decoding:as:) 有损转（丢字节不丢录制）。
    /// 超上限时自动截断：本次事件不再追加，调用方下次调 stopAndSave 仍能
    /// 存下截断前的部分（不自动停 UI 按钮，按钮状态由终端页自己翻）。
    func record(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        guard _isRecording else { lock.unlock(); return }
        if _recordedBytes + data.count > Self.maxBytes {
            _truncated = true
            lock.unlock()
            return
        }
        let text = String(decoding: data, as: UTF8.self)
        guard !text.isEmpty else { lock.unlock(); return }
        events.append((time: Date().timeIntervalSince(startDate), text: text))
        _recordedBytes += data.count
        lock.unlock()
    }

    /// 停止录制并在后台写文件；返回写好的文件 URL，写失败返回 nil。
    /// 主线程只翻状态，写盘放后台 Task 里，不卡 UI。
    func stopAndSave() async -> URL? {
        lock.lock()
        guard _isRecording else { lock.unlock(); return nil }
        _isRecording = false
        let eventsSnapshot = events
        events = []
        let cols = startCols
        let rows = startRows
        let startedAt = startDate
        lock.unlock()
        return await Task.detached(priority: .utility) {
            Self.writeCast(
                events: eventsSnapshot, cols: cols, rows: rows,
                startedAt: startedAt, directory: Self.recordingsDirectory
            )
        }.value
    }

    /// 取消本次录制（不写文件）。
    func cancel() {
        lock.lock()
        _isRecording = false
        events = []
        lock.unlock()
    }

    // MARK: 列表

    static func listRecordings() -> [TerminalRecording] {
        let dir = recordingsDirectory
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return files
            .filter { $0.pathExtension.lowercased() == "cast" }
            .map { url in
                let values = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
                return TerminalRecording(
                    url: url,
                    createdAt: values?.creationDate,
                    size: Int64(values?.fileSize ?? 0)
                )
            }
            .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }

    static func deleteRecording(_ recording: TerminalRecording) {
        try? FileManager.default.removeItem(at: recording.url)
    }

    // MARK: 写 cast 文件

    private static func writeCast(
        events: [(time: Double, text: String)],
        cols: Int, rows: Int, startedAt: Date, directory: URL
    ) -> URL? {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd-HHmmss"
            // (第 11 轮 N08) 固定 en_US_POSIX：跟随系统 locale 时非拉丁数字
            // locale 下会产出非 ASCII 数字文件名。
            formatter.locale = Locale(identifier: "en_US_POSIX")
            // (第 11 轮 N05) 文件名后加 8 位 UUID：以前只有秒精度，两路会话
            // 同秒停录时后写的文件静默覆盖先写的那份。listRecordings 按
            // createdAt 排序、不解析文件名，改名不影响排序与回放。
            let url = directory.appendingPathComponent("\(formatter.string(from: startedAt))-\(UUID().uuidString.prefix(8)).cast")
            var lines: [String] = []
            let header: [String: Any] = [
                "version": 2,
                "width": cols,
                "height": rows,
                "timestamp": Int(startedAt.timeIntervalSince1970),
                "env": ["TERM": "xterm-256color"],
            ]
            let headerData = try JSONSerialization.data(withJSONObject: header, options: [])
            lines.append(String(decoding: headerData, as: UTF8.self))
            for event in events {
                // 事件行：[时间, "o", 文本]，JSON 转义由系统做。
                let row: [Any] = [event.time, "o", event.text]
                let rowData = try JSONSerialization.data(withJSONObject: row, options: [])
                lines.append(String(decoding: rowData, as: UTF8.self))
            }
            try lines.joined(separator: "\n").appending("\n")
                .write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }
}

// MARK: - 分享匿名化（U28）

/// App 内分享终端内容 / 录制文件时的文本脱敏：主机名、用户名替换成 ***。
/// 限制（写明）：系统截屏（电源键 + 音量键）拦截不到，只能处理 App 内
/// 走本方法的分享流程；iOS 没有给 App 拦截系统截屏内容的 API。
enum ScreenshotAnonymizer {
    /// 把文本里的主机名与用户名替换成 ***（大小写不敏感，整词匹配）。
    /// host / username 为空时对应那项不替换；都不传时原文返回。
    static func anonymize(_ text: String, host: String?, username: String?) -> String {
        var result = text
        for secret in [host, username] {
            guard let secret, !secret.isEmpty else { continue }
            // 整词替换：前后不是字母数字时才换，避免把 "myhost" 里的 "host" 误换。
            result = result.replacingOccurrences(
                of: "(?<![A-Za-z0-9_.-])\(NSRegularExpression.escapedPattern(for: secret))(?![A-Za-z0-9_.-])",
                with: "***",
                options: [.regularExpression, .caseInsensitive]
            )
        }
        return result
    }

    /// 录制文件匿名化后写临时文件再分享（原文件不动）。
    /// 返回临时文件 URL，分享完由调用方删除。
    static func anonymizedCopy(of recording: TerminalRecording, host: String?, username: String?) -> URL? {
        guard let text = try? String(contentsOf: recording.url, encoding: .utf8) else { return nil }
        let clean = anonymize(text, host: host, username: username)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("zzuu-ssh-recording-anon-\(recording.name).cast")
        do {
            try clean.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }
}
