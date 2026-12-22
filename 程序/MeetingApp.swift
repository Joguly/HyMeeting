import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

let root = Bundle.main.bundleURL.deletingLastPathComponent()
let archive = root.appendingPathComponent("会议记录", isDirectory: true)

let recordings = root.appendingPathComponent("本机录音", isDirectory: true)

struct Utterance: Decodable {
    let start: Double
    let end: Double
    let speaker: String
    let text: String
    let overlap: Bool
}

struct Meeting: Decodable {
    let title: String
    let duration: Double
    let segments: [Utterance]
    let turns: [SpeakerTurn]?
    let audio_sha256: String?

    func voiceSource(in folder: URL) -> VoiceSource {
        let speech = turns ?? segments.filter { !$0.overlap }.map {
            SpeakerTurn(speaker: $0.speaker, start: $0.start, end: $0.end)
        }
        return VoiceSource(audio: folder.appendingPathComponent("回听.m4a"),
                           digest: audio_sha256 ?? String(folder.lastPathComponent.suffix(10)),
                           turns: speech, speakers: speakers)
    }

    var speakers: [String] { Array(Set(segments.map(\.speaker))).filter { $0 != "待确认" }.sorted() }
}

func timecode(_ time: Double) -> String {
    let s = max(0, Int(time))
    return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
}

@MainActor
final class Library: NSObject, ObservableObject, @preconcurrency AVAudioRecorderDelegate {
    @Published var folders = [URL]()
    @Published private var titles = [URL: String]()
    @Published var current: URL?
    @Published var meeting: Meeting?
    @Published var names = [String: String]()
    @Published var busy = false
    @Published var status = ""
    @Published var error = ""
    @Published var count = 0
    @Published var draft = [String: String]()
    @Published var showNames = false
    @Published var showVoiceBank = false
    @Published var automatic = Set<String>()
    let voiceBank = VoiceBank(
        directory: URL.applicationSupportDirectory.appendingPathComponent("HyMeeting/Voiceprints", isDirectory: true),
        models: root.appendingPathComponent("models/community-1", isDirectory: true))

    @Published var playing: Int?
    private var player: AVAudioPlayer?
    private var stopTask: Task<Void, Never>?

    enum Capture { case idle, asking, recording, paused, saving }
    @Published private(set) var capture = Capture.idle
    @Published private(set) var elapsed = 0.0
    @Published private(set) var level = 0.0
    @Published private(set) var inputName = ""
    private var recorder: AVAudioRecorder?
    private var meter: Task<Void, Never>?
    private var activity: NSObjectProtocol?
    var capturing: Bool { capture != .idle }

    func beginRecording() {
        guard !capturing, !busy else { return }
        stop()
        capture = .asking
        Task { [self] in
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard granted else {
                capture = .idle
                error = "请在「系统设置 → 隐私与安全性 → 麦克风」中允许「Hy会议」使用麦克风，然后再点开始录音。"
                return
            }
            guard let device = AVCaptureDevice.default(for: .audio) else {
                capture = .idle
                error = "没有找到麦克风，请在系统声音设置中检查输入设备。"
                return
            }
            inputName = device.localizedName
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let base = "会议 " + formatter.string(from: Date())
            var url = recordings.appendingPathComponent(base + ".m4a")
            if FileManager.default.fileExists(atPath: url.path) {
                url = recordings.appendingPathComponent(base + " " + UUID().uuidString.prefix(6) + ".m4a")
            }
            do {
                try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100.0,
                    AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96000
                ]
                let mic = try AVAudioRecorder(url: url, settings: settings)
                mic.delegate = self
                mic.isMeteringEnabled = true
                guard mic.prepareToRecord(), mic.record() else {
                    mic.stop()
                    capture = .idle
                    error = "无法开始录音。请检查麦克风输入和磁盘空间。"
                    return
                }
                recorder = mic
                elapsed = 0
                capture = .recording
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled], reason: "录制本地会议")
                meter = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(200))
                        guard !Task.isCancelled, let self, let mic = self.recorder else { return }
                        guard self.capture == .recording else { continue }
                        guard mic.isRecording else {
                            self.interrupted("麦克风录音意外中断。")
                            return
                        }
                        self.elapsed = mic.currentTime
                        mic.updateMeters()
                        self.level = max(0, min(1, (Double(mic.averagePower(forChannel: 0)) + 60) / 60))
                    }
                }
            } catch {
                capture = .idle
                self.error = "无法启动录音。\(error.localizedDescription)"
            }
        }
    }

    func togglePause() {
        guard let mic = recorder else { return }
        if capture == .recording {
            elapsed = mic.currentTime
            capture = .paused
            mic.pause()
            level = 0
        } else if capture == .paused {
            if mic.record() { capture = .recording }
            else { error = "无法继续录音。可以先结束并保存当前录音。" }
        }
    }

    func finishRecording() {
        guard let mic = recorder, capture == .recording || capture == .paused else { return }
        if mic.isRecording { elapsed = mic.currentTime }
        capture = .saving
        mic.stop()
        // A disconnected input can stop the recorder without a completion callback.
        Task { [weak self, weak mic] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, let mic, self.recorder === mic, self.capture == .saving else { return }
            self.interrupted("未能确认文件已写完。")
        }
    }

    private func resetCapture() {
        meter?.cancel()
        meter = nil
        recorder?.delegate = nil
        recorder = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        level = 0
        capture = .idle
    }

    private func interrupted(_ message: String) {
        recorder?.delegate = nil
        recorder?.stop()
        resetCapture()
        error = message + "请到「本机录音」检查已保存的内容，之后可手动导入。"
    }

    func audioRecorderDidFinishRecording(_ mic: AVAudioRecorder, successfully flag: Bool) {
        guard recorder === mic else { return }
        let file = mic.url
        guard flag, capture == .saving else {
            interrupted("录音未正常结束。")
            return
        }
        resetCapture()
        do {
            let recording = try AVAudioFile(forReading: file)
            guard Double(recording.length) / recording.processingFormat.sampleRate >= 0.5 else {
                error = "录音过短，文件已保存在「本机录音」。"
                return
            }
            start([file])
        } catch { self.error = "无法读取刚录制的文件。请在「本机录音」中检查。\(error.localizedDescription)" }
    }

    func audioRecorderEncodeErrorDidOccur(_ mic: AVAudioRecorder, error: Error?) {
        guard recorder === mic else { return }
        interrupted(error?.localizedDescription ?? "音频编码失败。")
    }

    // Keep the storage key used by meeting.py for repeat imports. Only the display title changes.
    private func isRecord(_ folder: URL) -> Bool {
        let url = URL(fileURLWithPath: folder.path, isDirectory: true)
        guard url.standardizedFileURL.deletingLastPathComponent().path == archive.standardizedFileURL.path,
              let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink == false else { return false }
        let metadata = url.appendingPathComponent("会议.json")
        return (try? metadata.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    func title(for folder: URL) -> String {
        if let title = titles[folder] { return title }
        if folder == current, let meeting { return meeting.title }
        let parts = folder.lastPathComponent.components(separatedBy: " · ")
        return parts.count >= 3 ? parts.dropLast(2).joined(separator: " · ") : folder.lastPathComponent
    }

    func refresh() {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: archive, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles)) ?? []
        func created(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
        }
        folders = files.filter(isRecord).sorted { created($0) > created($1) }
        titles = folders.reduce(into: [:]) { result, folder in
            let file = folder.appendingPathComponent("标题.txt")
            if let title = try? String(contentsOf: file, encoding: .utf8), !title.isEmpty {
                result[folder] = title
            }
        }
    }

    var canManageRecords: Bool { !busy && !capturing }

    private func validateRecord(_ folder: URL) throws {
        guard canManageRecords else { throw RecordError.busy }
        guard folders.contains(folder), isRecord(folder) else { throw RecordError.missing }
    }

    func rename(_ folder: URL, to proposed: String) throws {
        try validateRecord(folder)
        let title = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw RecordError.empty }
        try title.write(to: folder.appendingPathComponent("标题.txt"), atomically: true, encoding: .utf8)
        titles[folder] = title
    }

    func moveToTrash(_ folder: URL) {
        do {
            try validateRecord(folder)
            let selected = current == folder
            let index = folders.firstIndex(of: folder) ?? 0
            if selected { stop() }
            try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
            folders.removeAll { $0 == folder }
            titles[folder] = nil
            if selected {
                player = nil
                current = nil
                meeting = nil
                names = [:]
                automatic = []
                draft = [:]
                if !folders.isEmpty { select(folders[min(index, folders.count - 1)]) }
            }
        } catch { self.error = "未能移到废纸篓。\(error.localizedDescription)" }
    }

    func select(_ folder: URL) {
        stop()
        do {
            let json = JSONDecoder()
            let item = try json.decode(Meeting.self, from: Data(contentsOf: folder.appendingPathComponent("会议.json")))
            let saved = try json.decode([String: String].self, from: Data(contentsOf: folder.appendingPathComponent("姓名.json")))
            names = saved
            let flags = folder.appendingPathComponent("自动识别.json")
            automatic = (try? json.decode(Set<String>.self, from: Data(contentsOf: flags))) ?? []
            current = folder
            meeting = item
            player = nil
        } catch { self.error = "无法打开这份记录。\(error.localizedDescription)" }
    }

    func stop() {
        stopTask?.cancel()
        player?.stop()
        playing = nil
    }

    func listen(_ index: Int) {
        guard !capturing else { return }
        if playing == index { stop(); return }
        stop()
        guard let current, let segment = meeting?.segments[index] else { return }
        do {
            if player == nil { player = try AVAudioPlayer(contentsOf: current.appendingPathComponent("回听.m4a")) }
            guard let player else { return }
            player.currentTime = max(0, segment.start - 0.12)
            let seconds = max(0.3, segment.end + 0.15 - player.currentTime)
            guard player.play() else { self.error = "无法播放回听音频。"; return }
            playing = index
            stopTask = Task {
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled { stop() }
            }
        } catch { self.error = error.localizedDescription }
    }

    func name(_ key: String) -> String {
        if key == "待确认" { return key }
        return names[key] ?? "发言人 " + key
    }

    private func writeNames(_ clean: [String: String], in folder: URL, meeting item: Meeting,
                            inferred: Set<String>) throws {
        let lines = item.segments.map { row in
            let who = clean[row.speaker] ?? (row.speaker == "待确认" ? "待确认" : "发言人 " + row.speaker)
            let origin = inferred.contains(row.speaker) ? "（自动识别）" : ""
            let flag = row.overlap ? "（重叠，建议回听）" : ""
            return "[\(timecode(row.start))] \(who)\(origin)\(flag)　\(row.text.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        let named = folder.appendingPathComponent("署名逐字稿.txt")
        let mapping = folder.appendingPathComponent("姓名.json")
        let flags = folder.appendingPathComponent("自动识别.json")
        let previous = try Data(contentsOf: mapping)
        let previousFlags = try? Data(contentsOf: flags)
        try JSONEncoder().encode(clean).write(to: mapping, options: .atomic)
        do {
            try JSONEncoder().encode(inferred).write(to: flags, options: .atomic)
            try (lines.joined(separator: "\n\n") + "\n").write(to: named, atomically: true, encoding: .utf8)
        } catch {
            try previous.write(to: mapping, options: .atomic)
            try (previousFlags ?? Data("[]".utf8)).write(to: flags, options: .atomic)
            throw error
        }
    }

    func saveNames(enrolling requested: Set<String>) async throws -> String? {
        guard let current, let meeting else { throw RecordError.missing }
        try validateRecord(current)
        let clean = draft.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty }
        try writeNames(clean, in: current, meeting: meeting, inferred: [])
        names = clean
        automatic = []
        let chosen = clean.filter { requested.contains($0.key) }
        guard !chosen.isEmpty else { return nil }
        do {
            let skipped = try await voiceBank.enroll(meeting.voiceSource(in: current), names: chosen)
            if !skipped.isEmpty {
                let labels = skipped.map { "发言人 " + $0 }.joined(separator: "、")
                return "本场姓名已保存。\(labels) 的独立发言不足 4 秒或音量过低，未录入声纹。可换一场发言更多的会议补录。"
            }
            return nil
        } catch { return "本场姓名已保存，声纹未录入。\(error.localizedDescription)" }
    }

    // Called only for a newly published result. Reopening or re-importing never changes labels.
    func matchVoices(in folder: URL) async throws {
        guard try await !voiceBank.list().isEmpty else { return }
        let item = try JSONDecoder().decode(Meeting.self, from: Data(contentsOf: folder.appendingPathComponent("会议.json")))
        let matches = try await voiceBank.recognize(item.voiceSource(in: folder))
        guard !matches.isEmpty else { return }
        let previous = try JSONDecoder().decode([String: String].self,
            from: Data(contentsOf: folder.appendingPathComponent("姓名.json")))
        guard previous.isEmpty, !FileManager.default.fileExists(atPath: folder.appendingPathComponent("署名逐字稿.txt").path)
            else { return }
        try writeNames(matches, in: folder, meeting: item, inferred: Set(matches.keys))
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.title = "选择会议录音或视频"
        panel.prompt = "开始转写"
        panel.allowedContentTypes = [.audio, .movie] + ["m4a","mp3","wav","aac","flac","ogg","opus","webm","mkv","mp4","mov","amr"].compactMap { UTType(filenameExtension: $0) }
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/TencentMeeting")
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        start(panel.urls)
    }

    func start(_ files: [URL]) {
        guard !busy, !capturing, !files.isEmpty else { return }
        stop()
        busy = true
        let requestedCount = count
        Task {
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "离线转写会议")
            defer {
                busy = false
                status = ""
                ProcessInfo.processInfo.endActivity(activity)
            }
            var failures = [String]()
            for (index, file) in files.enumerated() {
                let prefix = "\(index + 1)/\(files.count)　\(file.lastPathComponent)　"
                status = prefix + "正在准备"
                do {
                    let process = Process()
                    process.executableURL = root.appendingPathComponent(".venv/bin/python")
                    process.arguments = ["-u", root.appendingPathComponent("程序/meeting.py").path, file.path,
                                         "--speakers", String(requestedCount)]
                    process.currentDirectoryURL = root
                    let pipe = Pipe()
                    process.standardOutput = pipe
                    process.standardError = pipe
                    try process.run()
                    var folder: URL?
                    var created = false
                    var detail = ""
                    for try await line in pipe.fileHandleForReading.bytes.lines {
                        if line == "CREATED" {
                            created = true
                        } else if line.hasPrefix("RESULT ") {
                            folder = URL(fileURLWithPath: String(line.dropFirst(7)), isDirectory: true)
                        } else {
                            detail = line
                            status = prefix + line
                        }
                    }
                    process.waitUntilExit()
                    if process.terminationStatus == 0, let folder {
                        if created {
                            status = prefix + "匹配本机声纹"
                            do { try await matchVoices(in: folder) }
                            catch { failures.append(file.lastPathComponent + "　转写已完成，声纹识别失败。\(error.localizedDescription)") }
                        }
                        refresh()
                        select(folders.first { $0.path == folder.path } ?? folder)
                    } else {
                        failures.append(file.lastPathComponent + "　" + (detail.isEmpty ? "转写中断" : detail))
                    }
                } catch { failures.append(error.localizedDescription) }
            }
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
        }
    }
}

struct NamesView: View {
    @ObservedObject var library: Library
    @Environment(\.dismiss) var dismiss
    @ViewState private var enrollment = Set<String>()
    @ViewState private var saving = false
    @ViewState private var failure = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("标注本场发言人").font(.title2.bold())
            Text("留空保留编号。保存会确认本场姓名并更新署名逐字稿。")
                .foregroundStyle(.secondary)
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                    ForEach(library.meeting?.speakers ?? [], id: \.self) { key in
                        GridRow {
                            Text("发言人 " + key)
                            TextField("姓名或称呼", text: Binding(get: { library.draft[key] ?? "" }, set: {
                                library.draft[key] = $0
                                if $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    enrollment.remove(key)
                                }
                            })).textFieldStyle(.roundedBorder)
                            Text(library.automatic.contains(key) ? "自动识别" : "").font(.caption).foregroundStyle(.secondary)
                            Toggle("存入声纹库", isOn: Binding(get: { enrollment.contains(key) }, set: {
                                if $0 { enrollment.insert(key) } else { enrollment.remove(key) }
                            })).toggleStyle(.checkbox)
                                .disabled((library.draft[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }.padding(4)
            }.frame(height: CGFloat(min(8, max(2, library.meeting?.speakers.count ?? 0))) * 40)
            Divider()
            Text("获得本人同意后再勾选。仅在本机保存声纹，用于新会议自动识别。同名会合并样本，不同人请用不同称呼。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
            HStack {
                if saving { ProgressView().controlSize(.small); Text("正在保存…") }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(enrollment.isEmpty ? "保存" : "保存并录入声纹") {
                    saving = true
                    Task {
                        do {
                            let notice = try await library.saveNames(enrolling: enrollment)
                            dismiss()
                            if let notice { library.error = notice }
                        } catch { failure = error.localizedDescription }
                        saving = false
                    }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 550).disabled(saving).interactiveDismissDisabled(saving)
    }
}

struct VoiceBankView: View {
    let bank: VoiceBank
    @Environment(\.dismiss) private var dismiss
    @ViewState private var profiles = [VoiceProfile]()
    @ViewState private var removing: VoiceProfile?
    @ViewState private var failure = ""
    @ViewState private var loading = true

    private func reload() async {
        do { profiles = try await bank.list() }
        catch { failure = error.localizedDescription }
        loading = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("本机声纹库", systemImage: "waveform").font(.title2.bold())
            Text("新会议转写完成后自动匹配。请核对「自动识别」的姓名，有误可在「标注姓名」里修改。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
            if loading {
                ProgressView().frame(maxWidth: .infinity)
            } else if profiles.isEmpty && failure.isEmpty {
                ContentUnavailableView("还没有声纹", systemImage: "person.wave.2",
                    description: Text("在任一会议中点「标注姓名」，输入姓名后勾选「存入声纹库」。"))
                    .frame(height: 170)
            } else {
                List(profiles) { profile in
                    HStack {
                        Text(profile.name).lineLimit(1)
                        Spacer()
                        Text("\(profile.count) 份样本").foregroundStyle(.secondary)
                        Button("删除", role: .destructive) { removing = profile }
                            .buttonStyle(.bordered)
                    }.padding(.vertical, 3)
                }.frame(height: 220)
            }
            HStack {
                Text("每人最多保留最近 5 份样本。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 460).task { await reload() }
        .alert("删除「\(removing?.name ?? "")」的声纹？",
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { profile in
            Button("取消", role: .cancel) {}
            Button("删除声纹", role: .destructive) {
                Task {
                    do { try await bank.delete(profile.name); await reload() }
                    catch { failure = error.localizedDescription }
                }
            }
        } message: { _ in
            Text("此人的全部声纹样本将从本机删除，无法撤销。历史会议中的姓名和逐字稿会保留。")
        }
    }
}

@MainActor
final class QuitGuard: NSObject, NSApplicationDelegate {
    weak var library: Library?
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let library, library.capturing else { return .terminateNow }
        sender.activate(ignoringOtherApps: true)
        sender.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
        library.error = "正在录音或保存文件。请先结束录音，等音频保存完成后再退出。"
        return .terminateCancel
    }
}

struct RecordingControls: View {
    @ObservedObject var library: Library
    var body: some View {
        switch library.capture {
        case .idle:
            Button { library.beginRecording() } label: {
                Label("开始录音", systemImage: "mic.fill").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(library.busy)
            Button { library.choose() } label: {
                Label("选择录音或视频", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
            }.buttonStyle(.bordered).controlSize(.large).disabled(library.busy)
            Text("仅录麦克风。线上会议可导入腾讯会议录制文件。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .asking, .saving:
            HStack {
                ProgressView().controlSize(.small)
                Text(library.capture == .asking ? "等待麦克风授权" : "正在保存录音")
            }
        case .recording, .paused:
            let paused = library.capture == .paused
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: paused ? "pause.circle.fill" : "record.circle.fill")
                        .foregroundStyle(paused ? Color.orange : Color.red)
                    Text(paused ? "已暂停" : "录音中")
                    Spacer()
                    Text(timecode(library.elapsed)).font(.title3.monospacedDigit().weight(.medium))
                }
                ProgressView(value: library.level).tint(.green).accessibilityLabel("麦克风音量")
                Text(library.inputName).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Button { library.togglePause() } label: {
                    Label(paused ? "继续录音" : "暂停录音", systemImage: paused ? "mic.fill" : "pause.fill")
                        .frame(maxWidth: .infinity)
                }.controlSize(.large)
                Button { library.finishRecording() } label: {
                    Label("结束并转写", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
            }
        }
    }
}

extension View {
    @ViewBuilder func protectRecording(_ active: Bool) -> some View {
        if #available(macOS 15.0, *) {
            self.windowDismissBehavior(active ? .disabled : .automatic)
        } else {
            self
        }
    }
}

enum RecordError: LocalizedError {
    case busy, missing, empty
    var errorDescription: String? {
        switch self {
        case .busy: return "请等录音或转写结束后再试。"
        case .missing: return "找不到这份会议记录，请检查会议记录文件夹。"
        case .empty: return "会议名称不能为空。"
        }
    }
}

// Use the property wrapper with Command Line Tools SDKs that lack the SwiftUI State macro.
typealias ViewState<Value> = SwiftUI.State<Value>

struct RenameRecordView: View {
    @ObservedObject var library: Library
    let folder: URL
    @ViewState var title: String
    @ViewState private var failure = ""
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("重命名会议记录").font(.title2.bold())
            TextField("会议名称", text: $title)
                .textFieldStyle(.roundedBorder).focused($focused)
            if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do {
                        try library.rename(folder, to: title)
                        dismiss()
                    } catch { failure = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 400)
            .onAppear { focused = true }
    }
}

struct RecordRow: View {
    @ObservedObject var library: Library
    let folder: URL
    @ViewState private var renaming = false
    @ViewState private var confirmingDeletion = false

    @ViewBuilder private var actions: some View {
        Button("重命名…", systemImage: "pencil") { renaming = true }
            .disabled(!library.canManageRecords)
        Button("删除…", systemImage: "trash", role: .destructive) { confirmingDeletion = true }
            .disabled(!library.canManageRecords)
    }

    var body: some View {
        let title = library.title(for: folder)
        let parts = folder.lastPathComponent.components(separatedBy: " · ")
        HStack(spacing: 4) {
            Button { library.select(folder) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).lineLimit(2).multilineTextAlignment(.leading)
                    if parts.count >= 3 {
                        Text(parts[parts.count - 2]).font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 9).padding(.leading, 9).contentShape(Rectangle())
            }.buttonStyle(.plain).help(title)
            Menu { actions } label: {
                Image(systemName: "ellipsis.circle").font(.title3)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .disabled(!library.canManageRecords)
                .accessibilityLabel("管理会议记录：\(title)").help("重命名或删除会议记录")
                .padding(.trailing, 8)
        }
        .background(folder == library.current ? Color.accentColor.opacity(0.15) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8))
        .contextMenu { actions }
        .sheet(isPresented: $renaming) {
            RenameRecordView(library: library, folder: folder, title: title)
        }
        .alert("删除「\(title)」？", isPresented: $confirmingDeletion) {
            Button("取消", role: .cancel) {}
            Button("移到废纸篓", role: .destructive) { library.moveToTrash(folder) }
        } message: {
            Text("整份记录（含逐字稿、姓名标注和回听音频）将移到废纸篓。原始录音或视频会保留。")
        }
    }
}

struct Workspace: View {
    @ObservedObject var library: Library
    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Hy会议").font(.title2.bold())
                Picker("发言人数", selection: $library.count) {
                    Text("自动识别").tag(0)
                    ForEach(1...30, id: \.self) { number in Text("\(number) 人").tag(number) }
                }.disabled(library.busy || library.capturing)
                RecordingControls(library: library)
                Divider()
                HStack {
                    Text("会议记录").foregroundStyle(.secondary)
                    Spacer()
                    Button { library.showVoiceBank = true } label: {
                        Label("声纹库", systemImage: "waveform")
                    }.disabled(!library.canManageRecords)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(library.folders, id: \.self) { folder in
                            RecordRow(library: library, folder: folder)
                        }
                    }
                }
                HStack {
                    Button("本机录音") { NSWorkspace.shared.open(recordings) }
                    Button("会议记录") { NSWorkspace.shared.open(archive) }
                }
            }.padding(18).frame(minWidth: 225, idealWidth: 248, maxWidth: 310, maxHeight: .infinity)
                .background(.bar)
            VStack(alignment: .leading, spacing: 12) {
                if library.busy {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(library.status).lineLimit(2).font(.callout)
                    }.padding(.horizontal, 20).padding(.top, 14)
                }
                if let item = library.meeting, let current = library.current {
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(library.title(for: current)).font(.title2.bold()).lineLimit(2)
                            Text("\(timecode(item.duration))　·　\(item.speakers.count) 位发言人").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("标注姓名") { library.draft = library.names; library.showNames = true }.disabled(library.busy || library.capturing || item.speakers.isEmpty)
                        Button("查看文件") { NSWorkspace.shared.open(current) }
                    }.padding(.horizontal, 20).padding(.top, 18)
                    Divider()
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            ForEach(item.segments.indices, id: \.self) { i in
                                let row = item.segments[i]
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Button { library.listen(i) } label: {
                                            Label(timecode(row.start), systemImage: library.playing == i ? "stop.fill" : "play.fill")
                                                .monospacedDigit()
                                        }.buttonStyle(.borderless).disabled(library.capturing)
                                        Text(library.name(row.speaker)).fontWeight(.semibold)
                                        if library.automatic.contains(row.speaker) {
                                            Text("自动识别").font(.caption).foregroundStyle(.secondary)
                                        }
                                        if row.overlap { Text("重叠发言 · 建议回听").foregroundStyle(.orange).font(.caption) }
                                    }
                                    Text(row.text).font(.system(size: 16)).lineSpacing(5).textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }.padding(22)
                    }.id(current)
                } else {
                    ContentUnavailableView(library.capturing ? "本机录音" : "录制或导入会议", systemImage: "waveform",
                        description: Text("在这台 Mac 上区分发言人并转写中文，可随时回听和补录姓名。"))
                }
            }.frame(minWidth: 510, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }.frame(minWidth: 790, minHeight: 510)
        .sheet(isPresented: $library.showVoiceBank) { VoiceBankView(bank: library.voiceBank) }
        .sheet(isPresented: $library.showNames) { NamesView(library: library) }
        .alert("Hy会议", isPresented: Binding(get: { !library.error.isEmpty }, set: { if !$0 { library.error = "" } })) {
            Button("好") { library.error = "" }
        } message: { Text(library.error) }
        .onAppear {
            library.refresh()
            if let newest = library.folders.first { library.select(newest) }
        }
    }
}

@main
struct MeetingApp: App {
    @NSApplicationDelegateAdaptor(QuitGuard.self) var quitGuard
    @StateObject var library = Library()
    var body: some Scene {
        Window("Hy会议", id: "main") {
            Workspace(library: library)
                .protectRecording(library.capturing)
                .onAppear { quitGuard.library = library }
        }.defaultSize(width: 980, height: 670)
    }
}
