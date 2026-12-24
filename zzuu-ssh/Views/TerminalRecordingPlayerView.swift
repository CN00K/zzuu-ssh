//  zzuu-ssh — 终端录制回放（F8）与录制列表
//
//  回放：按 cast 文件的时间轴播放（播放/暂停/进度条/速度），进度条可拖动
//  跳转（seek 时按时间重建已输出文本）。播放循环是 Task + sleep，
//  不占主线程；大文件先整段读进内存再播（录制上限 64MB，播之前先整读，
//  超大文件回放会慢——已知取舍，见注释）。
//  注意：本机无 Swift 工具链，未编译过；API 拿不准处已留注释，v3 CI 编译时核对。

import SwiftUI

// MARK: - cast 解析

/// 一个 cast 文件解析后的内容：头信息 + 事件（时间、文本）。
private struct CastFile {
    var width: Int
    var height: Int
    var events: [(time: Double, text: String)]

    var duration: Double { events.last?.time ?? 0 }

    /// t 秒之前（含）的全部输出拼成的文本。
    func text(upTo time: Double) -> String {
        var result = ""
        for event in events where event.time <= time {
            result += event.text
        }
        return result
    }

    static func load(from url: URL) -> CastFile? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var width = 80
        var height = 24
        var events: [(time: Double, text: String)] = []
        var isFirstLine = true
        for line in content.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = line.data(using: .utf8) else { continue }
            if isFirstLine {
                isFirstLine = false
                if let header = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    width = header["width"] as? Int ?? 80
                    height = header["height"] as? Int ?? 24
                }
                continue
            }
            // 事件行：[时间, "o", 文本]；"i"（输入）行本 App 不产生，遇到也跳过。
            guard let row = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  row.count >= 3,
                  let time = row[0] as? Double,
                  let kind = row[1] as? String, kind == "o",
                  let text = row[2] as? String else { continue }
            events.append((time: time, text: text))
        }
        return CastFile(width: width, height: height, events: events)
    }
}

// MARK: - 回放页

struct TerminalRecordingPlayerView: View {
    let recording: TerminalRecording
    /// 分享时匿名化用：调用方传当前服务器的 host/username（U28 开时才用）。
    var host: String? = nil
    var username: String? = nil
    @Environment(AppSettings.self) private var settings

    @State private var cast: CastFile?
    @State private var loadError: String?
    @State private var displayedText = ""
    @State private var currentTime: Double = 0
    @State private var isPlaying = false
    @State private var speed: Double = 1
    @State private var playTask: Task<Void, Never>?
    /// 第 5 轮 U-27：seek 防抖代数——快速拖动时多次 seek 各起一个后台
    /// 拼接任务，只有最新一代的结果才写回 displayedText。
    @State private var seekGeneration = 0
    @State private var shareURL: URL?

    private var duration: Double { cast?.duration ?? 0 }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let loadError {
                    ContentUnavailableView(
                        "回放打不开", systemImage: "exclamationmark.triangle",
                        description: Text(loadError)
                    )
                } else if cast == nil {
                    ProgressView("正在读取录制…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            Text(displayedText)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(Color.mistPaperWhiteOnDark)  // 正文在固定深底上，不能用 mistOnAccent（深色模式下是近黑）
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .id("end")
                        }
                        .background(Color.terminalBackground)
                        .onChange(of: displayedText) {
                            // 跟随最新输出：每次追加都滚到底。
                            proxy.scrollTo("end", anchor: .bottom)
                        }
                    }
                    controls
                }
            }
            .navigationTitle(recording.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        shareRecording()
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    // (第 16 轮 N01) 纯图标按钮补 label。
                    .accessibilityLabel("分享录制")
                    .disabled(cast == nil)
                }
            }
            .task { await load() }
            .onDisappear { stopPlayback() }
            .sheet(item: Binding(
                get: { shareURL.map { ShareURLBox(url: $0) } },
                set: { _ in shareURL = nil }
            )) { box in
                ShareSheetView(activityItems: [box.url])
            }
        }
    }

    // MARK: 控制条

    private var controls: some View {
        VStack(spacing: 8) {
            Slider(value: Binding(
                get: { currentTime },
                set: { seek(to: $0) }
            ), in: 0...max(duration, 0.01)) {
                // (第 16 轮 N02) 滑块补 label 闭包（照设置页字体滑块的写法），
                // 只加这一处、不再叠一个 .accessibilityLabel（会重复读两遍）。
                Text("播放进度")
            }
            .tint(.mistAccent)
            HStack {
                Text(formatTime(currentTime))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    isPlaying ? pause() : play()
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .background(Color.mistAccent, in: Circle())
                        .foregroundStyle(Color.mistOnAccent)
                }
                // (第 16 轮 N01) 播放/暂停是主控按钮，label 按 isPlaying 动态给，
                // 不要写死——写死会与 R5 U-06“全屏那处按状态给”的同款口径冲突。
                .accessibilityLabel(isPlaying ? "暂停" : "播放")
                .buttonStyle(.plain)
                Spacer()
                Picker("速度", selection: $speed) {
                    Text("0.5×").tag(0.5)
                    Text("1×").tag(1.0)
                    Text("2×").tag(2.0)
                    Text("4×").tag(4.0)
                }
                .pickerStyle(.segmented)
                // 第 5 轮 U-24：固定宽 180 在大字号下会让控制条 HStack 溢出，
                // 改最大宽，让它在大字号下能缩。
                .frame(maxWidth: 200)
                .onChange(of: speed) { _, _ in
                    // 变速：正在播就按新速度从当前位置重播。
                    if isPlaying { restartFromCurrentTime() }
                }
                Text(formatTime(duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color.mistPrimaryText.opacity(0.04))
    }

    // MARK: 播放

    /// 第 5 轮 U-08：整读 + 逐行 JSON 解析放后台做（.task 在主 actor 上，
    /// 64MB 录制打开时会冻住整页）；解析完回主线程只写 cast。
    private func load() async {
        let loaded = await Task.detached(priority: .userInitiated) {
            CastFile.load(from: recording.url)
        }.value
        guard let loaded else {
            loadError = "录制文件读不出来，可能已损坏"
            return
        }
        cast = loaded
        displayedText = ""
        currentTime = 0
    }

    private func play() {
        guard let cast else { return }
        // 播到头重播：直接同步复位，不走 seek（seek 的拼串是后台异步的，
        // 复位后立刻开播会跟 seek 的写回竞态，见第 5 轮 U-27）。
        if currentTime >= duration {
            currentTime = 0
            displayedText = ""
        }
        isPlaying = true
        playTask?.cancel()
        playTask = Task {
            var index = cast.events.firstIndex(where: { $0.time > currentTime }) ?? cast.events.count
            var lastTime = currentTime
            // 第 5 轮 U-27：按 100ms 时间窗合批再写主线程——之前每事件一次
            // MainActor 跳转 + 一次滚到底，事件密集或 4× 速下每秒几十次
            // 主线程写 + 滚动；合批后每窗最多一次写 + 一次滚动。
            var pendingText = ""
            var pendingTime = currentTime
            var lastFlush = Date()
            while index < cast.events.count, !Task.isCancelled {
                let event = cast.events[index]
                // (第 8 轮 L-04) delay 夹到 0...60 秒：event.time 来自录音文件
                // JSON，不校验范围；1e999 这类数解码成 inf 时，delay 就是 inf，
                // UInt64(inf) 会 trap 崩溃（max(0, ...) 挡得住负数与 NaN，
                // 挡不住 +inf 与天文数字的乘法溢出）。夹取后 inf 按 60 秒等，
                // NaN 按 0（max 的语义：NaN 比较为假时返回 0）。
                let delay = min(max(0, (event.time - lastTime) / speed), 60)
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                guard !Task.isCancelled else { return }
                pendingText += event.text
                pendingTime = event.time
                lastTime = event.time
                index += 1
                let now = Date()
                if !pendingText.isEmpty,
                   (now.timeIntervalSince(lastFlush) >= 0.1 || index >= cast.events.count) {
                    let text = pendingText
                    let time = pendingTime
                    await MainActor.run {
                        displayedText += text
                        currentTime = time
                    }
                    pendingText = ""
                    lastFlush = now
                }
            }
            await MainActor.run {
                isPlaying = false
                currentTime = duration
            }
        }
    }

    private func pause() {
        isPlaying = false
        playTask?.cancel()
        playTask = nil
    }

    private func stopPlayback() {
        pause()
    }

    private func restartFromCurrentTime() {
        pause()
        play()
    }

    /// 跳转：按时间重建文本。第 5 轮 U-08：事件上万条时全量拼接会卡一瞬，
    /// 拼串放后台算，代数守卫保证快速拖动时只有最新一次的结果写回。
    private func seek(to time: Double) {
        guard let cast else { return }
        pause()
        let clamped = min(max(0, time), duration)
        currentTime = clamped
        seekGeneration += 1
        let generation = seekGeneration
        Task.detached(priority: .userInitiated) {
            let text = cast.text(upTo: clamped)
            await MainActor.run {
                guard generation == seekGeneration else { return }
                displayedText = text
            }
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// 分享：U28 开时先匿名化再分享（原文件不动，临时文件分享完由系统清理）。
    private func shareRecording() {
        if settings.anonymizeScreenshots {
            shareURL = ScreenshotAnonymizer.anonymizedCopy(
                of: recording, host: host, username: username
            ) ?? recording.url
        } else {
            shareURL = recording.url
        }
    }
}

/// sheet(item:) 要 Identifiable 包装：URL 本身不是 Identifiable。
private struct ShareURLBox: Identifiable {
    var url: URL
    var id: String { url.path }
}

// MARK: - 录制列表

struct TerminalRecordingListView: View {
    var host: String? = nil
    var username: String? = nil
    @Environment(AppSettings.self) private var settings

    @State private var recordings: [TerminalRecording] = []
    @State private var selected: TerminalRecording?

    var body: some View {
        NavigationStack {
            Group {
                if recordings.isEmpty {
                    ContentUnavailableView(
                        "还没有录制", systemImage: "record.circle",
                        description: Text("在终端页工具栏点录制按钮开始录制，停止后文件会出现在这里。")
                    )
                } else {
                    List {
                        ForEach(recordings) { recording in
                            Button {
                                selected = recording
                            } label: {
                                HStack {
                                    Image(systemName: "play.circle")
                                        .foregroundStyle(Color.mistAccent)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(recording.name)
                                            .foregroundStyle(Color.mistPrimaryText)
                                        HStack(spacing: 8) {
                                            if let created = recording.createdAt {
                                                Text(created, style: .date)
                                            }
                                            Text(ByteCountFormatter.string(fromByteCount: recording.size, countStyle: .file))
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    TerminalRecorder.deleteRecording(recording)
                                    recordings = TerminalRecorder.listRecordings()
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                .tint(Color.mistDestructiveBackground)
                            }
                        }
                    }
                }
            }
            .navigationTitle("终端录制")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { recordings = TerminalRecorder.listRecordings() }
            .sheet(item: $selected) { recording in
                TerminalRecordingPlayerView(
                    recording: recording, host: host, username: username
                )
            }
        }
    }
}
