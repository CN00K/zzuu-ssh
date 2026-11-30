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
                                .foregroundStyle(Color.white)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .id("end")
                        }
                        .background(Color(hex: 0x1C1F28))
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
                    .disabled(cast == nil)
                }
            }
            .task { load() }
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
            ), in: 0...max(duration, 0.01))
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
                        .foregroundStyle(Color.white)
                }
                .buttonStyle(.plain)
                Spacer()
                Picker("速度", selection: $speed) {
                    Text("0.5×").tag(0.5)
                    Text("1×").tag(1.0)
                    Text("2×").tag(2.0)
                    Text("4×").tag(4.0)
                }
                .pickerStyle(.segmented)
                .frame(width: 180)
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

    private func load() {
        guard let loaded = CastFile.load(from: recording.url) else {
            loadError = "录制文件读不出来，可能已损坏"
            return
        }
        cast = loaded
        displayedText = ""
        currentTime = 0
    }

    private func play() {
        guard let cast else { return }
        if currentTime >= duration { seek(to: 0) }
        isPlaying = true
        playTask?.cancel()
        playTask = Task {
            var index = cast.events.firstIndex(where: { $0.time > currentTime }) ?? cast.events.count
            var lastTime = currentTime
            while index < cast.events.count, !Task.isCancelled {
                let event = cast.events[index]
                let delay = max(0, (event.time - lastTime) / speed)
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                guard !Task.isCancelled else { return }
                let text = event.text
                let time = event.time
                await MainActor.run {
                    displayedText += text
                    currentTime = time
                }
                lastTime = event.time
                index += 1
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

    /// 跳转：按时间重建文本（事件不多时直接全量拼；事件上万条时会卡一瞬，
    /// 已知取舍——录制上限 64MB 的极端情况才明显）。
    private func seek(to time: Double) {
        guard let cast else { return }
        pause()
        currentTime = min(max(0, time), duration)
        displayedText = cast.text(upTo: currentTime)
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
