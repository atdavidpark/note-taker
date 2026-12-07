import AppKit
import AVFoundation
import Carbon.HIToolbox
import EventKit
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    enum Status: Equatable {
        case idle
        case preparing
        case recording
        case stopping
        case summarizing
    }

    @Published var status: Status = .idle
    @Published var isPaused = false
    /// Capture is live but the speech engines are still being prepared, so the
    /// transcript is not filling in yet. Shown while the status is `.recording`.
    @Published var isPreparingTranscription = false
    @Published var statusMessage: String = ""
    @Published var lastError: String?
    @Published var segments: [TranscriptSegment] = []
    @Published var keyMoments: [KeyMoment] = []
    @Published var summary: String?
    @Published var recordingStart: Date?
    @Published var lastSavedURL: URL?
    @Published var focusKeyMomentField = false

    @AppStorage("summaryProvider") var summaryProviderRaw: String = SummaryProvider.anthropic.rawValue
    @AppStorage("summaryModel.anthropic") var anthropicModel: String = SummaryProvider.anthropic.defaultModel
    @AppStorage("summaryModel.openai") var openaiModel: String = SummaryProvider.openai.defaultModel
    @AppStorage("summaryModel.gemini") var geminiModel: String = SummaryProvider.gemini.defaultModel
    @AppStorage("summaryModel.openaiCompatible") var openaiCompatibleModel: String = ""
    @AppStorage("summaryModel.ollama") var ollamaModel: String = SummaryProvider.ollama.defaultModel
    @AppStorage("useCalendarTitles") var useCalendarTitles: Bool = false
    /// "local" = credentials from ~/.config/anthropic (ant CLI); "apiKey" = Keychain key.
    @AppStorage("anthropicAuth") var anthropicAuthMode: String = "local"
    /// "auto" = system language; otherwise a locale identifier like "en_US" / "ko_KR".
    @AppStorage("transcriptionLocale") var transcriptionLocale: String = "auto"
    /// Save mic/system audio as WAV files next to each transcript.
    @AppStorage("keepAudioFiles") var keepAudioFiles: Bool = true

    let store = MeetingStore()

    private var micRecorder: MicRecorder?
    private var systemRecorder: SystemAudioRecorder?
    private var micEngine: TranscriptionEngine?
    private var systemEngine: TranscriptionEngine?
    private var resultTasks: [Task<Void, Never>] = []
    /// Engines are prepared while capture already runs; their audio comes
    /// through these feeds until they exist.
    private var micFeed: AudioFeed?
    private var systemFeed: AudioFeed?
    private var preparationTask: Task<Void, Never>?
    /// Identifies the current recording, so an engine prepared for a recording
    /// the user has since stopped is discarded instead of attached.
    private var captureGeneration = 0
    private var preparationError: Error?
    private var meetingTitle = "Meeting"
    private var meetingDate = Date()
    private var meetingDuration: TimeInterval = 0
    private let gate = CaptureGate()
    private var micSink: AudioSink?
    private var systemSink: AudioSink?

    /// What each track actually recorded, read once capture has stopped.
    private struct CaptureActivity {
        var receivedAudio: Bool
        var firstSignal: TimeInterval?
    }
    private var captureActivity: [SpeakerSource: CaptureActivity] = [:]
    private var sweptSources: Set<SpeakerSource> = []

    /// The menu bar lists recent meetings, and it re-renders on every transcript
    /// update — several times a second — so the directory scan is cached briefly
    /// instead of hitting the file system each time.
    private var recentMeetingCache: [URL] = []
    private var recentMeetingCachedAt = Date.distantPast

    /// How long a track may stay quiet before a 00:00 stamp is treated as a guess
    /// made over the silence that preceded the speech.
    private static let leadingSilenceLimit: TimeInterval = 4
    private var pausedAccumulated: TimeInterval = 0
    private var pauseBegan: Date?
    private var autosaveTask: Task<Void, Never>?
    private var hotKeysRegistered = false
    let reminders = ReminderCenter()

    init() {
        // Registered here, not from the menu bar label's `onAppear`, so ⌥⌘R works
        // from the moment the app is up. The label appears only after the status
        // item is created, and a press before that was simply lost.
        registerHotKeys()
    }

    /// Recording time excluding pauses — this matches the audio timeline the
    /// transcriber sees, so segment and key-moment timestamps stay aligned.
    var elapsedTime: TimeInterval {
        guard let start = recordingStart else { return meetingDuration }
        var elapsed = Date().timeIntervalSince(start) - pausedAccumulated
        if let pauseBegan {
            elapsed -= Date().timeIntervalSince(pauseBegan)
        }
        return max(0, elapsed)
    }

    /// Status text for the menu bar and transcript window while recording, so
    /// the capture is not mistaken for a stalled transcript.
    var recordingStatusText: String {
        if isPreparingTranscription {
            return L10n.t("Recording — preparing transcription…", "녹음 중 — 음성 인식 준비 중…")
        }
        return statusMessage
    }

    var summaryProvider: SummaryProvider {
        SummaryProvider(rawValue: summaryProviderRaw) ?? .anthropic
    }

    func model(for provider: SummaryProvider) -> String {
        let value: String
        switch provider {
        case .anthropic: value = anthropicModel
        case .openai: value = openaiModel
        case .gemini: value = geminiModel
        case .openaiCompatible: value = openaiCompatibleModel
        case .ollama: value = ollamaModel
        }
        return value.isEmpty ? provider.defaultModel : value
    }

    func setModel(_ model: String, for provider: SummaryProvider) {
        switch provider {
        case .anthropic: anthropicModel = model
        case .openai: openaiModel = model
        case .gemini: geminiModel = model
        case .openaiCompatible: openaiCompatibleModel = model
        case .ollama: ollamaModel = model
        }
    }

    // MARK: - Hotkeys

    func registerHotKeys() {
        // `onAppear` can fire more than once (the menu bar label is rebuilt on
        // some state changes); registering twice would leak hotkey refs and run
        // each handler twice per press.
        guard !hotKeysRegistered else { return }
        hotKeysRegistered = true
        // ⌥⌘R — toggle recording from anywhere.
        HotKeyCenter.shared.register(
            id: HotKeyCenter.ID.toggleRecording,
            keyCode: UInt32(kVK_ANSI_R),
            modifiers: UInt32(cmdKey | optionKey)
        ) { [weak self] in
            self?.toggleRecording()
        }
        // ⌥⌘K — flag a key moment while recording.
        HotKeyCenter.shared.register(
            id: HotKeyCenter.ID.keyMoment,
            keyCode: UInt32(kVK_ANSI_K),
            modifiers: UInt32(cmdKey | optionKey)
        ) { [weak self] in
            self?.requestKeyMomentEntry()
        }
        // ⌥⌘P — pause/resume while recording.
        HotKeyCenter.shared.register(
            id: HotKeyCenter.ID.pause,
            keyCode: UInt32(kVK_ANSI_P),
            modifiers: UInt32(cmdKey | optionKey)
        ) { [weak self] in
            self?.togglePause()
        }

        reminders.onStartRecording = { [weak self] in
            self?.startRecording()
        }
        reminders.start()
    }

    func togglePause() {
        guard status == .recording else { return }
        if isPaused {
            if let pauseBegan {
                pausedAccumulated += Date().timeIntervalSince(pauseBegan)
            }
            pauseBegan = nil
            isPaused = false
            gate.isPaused = false
            statusMessage = L10n.t("Recording “\(meetingTitle)”", "“\(meetingTitle)” 녹음 중")
        } else {
            pauseBegan = Date()
            isPaused = true
            gate.isPaused = true
            statusMessage = L10n.t("Paused — nothing is being captured", "일시정지됨 — 캡처가 중단되었습니다")
        }
    }

    func toggleRecording() {
        switch status {
        case .idle: startRecording()
        case .recording: stopRecording()
        default: break
        }
    }

    // MARK: - Recording lifecycle

    func startRecording() {
        guard status == .idle else { return }
        status = .preparing
        lastError = nil
        statusMessage = L10n.t("Requesting microphone access…", "마이크 권한 요청 중…")
        Task { await start() }
    }

    private func start() async {
        do {
            guard await MicRecorder.requestPermission() else {
                throw NoteTakerError.microphoneAccessDenied
            }

            captureGeneration += 1
            let generation = captureGeneration
            preparationError = nil

            segments = []
            captureActivity = [:]
            sweptSources = []
            keyMoments = []
            summary = nil
            lastSavedURL = nil
            meetingDate = Date()
            meetingTitle = "Meeting"
            if useCalendarTitles, let calendarTitle = await CalendarTitles.currentEventTitle() {
                meetingTitle = calendarTitle
            }

            statusMessage = L10n.t("Starting audio capture…", "오디오 캡처 시작 중…")
            pausedAccumulated = 0
            pauseBegan = nil
            isPaused = false
            gate.isPaused = false

            if keepAudioFiles {
                // Same stamp the transcript file uses, so audio and Markdown pair
                // up regardless of future naming changes.
                let base = store.baseName(date: meetingDate, title: meetingTitle)
                try? FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
                micSink = AudioSink(url: store.directory.appendingPathComponent("\(base) mic.m4a"))
                systemSink = AudioSink(url: store.directory.appendingPathComponent("\(base) system.m4a"))
            }

            let gate = self.gate
            let micSink = self.micSink
            let systemSink = self.systemSink

            // Capture starts before the speech engines are prepared. Opening the
            // devices takes a few hundred milliseconds, and on a cold start the
            // on-device model takes much longer; audio spoken meanwhile is queued
            // in the feeds and handed over once an engine exists, instead of
            // being lost while the model prepares.
            recordingStart = Date()
            preparationTask = Task { [weak self] in
                await self?.prepareEngines(generation: generation)
            }

            let mic = MicRecorder()
            let micLimiter = PeakLimiter()
            let micFeed = AudioFeed(lent: false)
            try mic.start { buffer in
                guard !gate.isPaused else { return }
                // The tap's buffer dies when this callback returns, and both the
                // sink and the recogniser outlive it, so it is copied once here
                // and that one copy is shared by both instead of each taking
                // its own. Limiting that copy in place keeps the microphone
                // track from clipping when speaker output overdrives the input.
                guard let owned = buffer.deepCopy() else { return }
                micLimiter.apply(to: owned)
                if let sink = micSink {
                    sink.writeShared(owned)
                }
                micFeed.send(owned)
            }
            micRecorder = mic
            self.micFeed = micFeed

            // The system tap is opened after the microphone: starting the tap's
            // aggregate device while AVAudioEngine is bringing up the input made
            // the input start several times slower (measured), which is longer
            // than the tap itself takes.
            let systemFeed = AudioFeed(lent: true)
            let system = SystemAudioRecorder()
            try system.start { buffer, recycle in
                guard !gate.isPaused else {
                    recycle(buffer)
                    return
                }
                // The recorder lends the buffer it just filled and takes it back
                // once the track has encoded it, so it is filled again instead
                // of a new one being allocated for every audio buffer. The feed
                // copies it only while it has to hold on to it.
                systemFeed.send(buffer)
                if let sink = systemSink {
                    sink.writeOwned(buffer, recycle: recycle)
                } else {
                    recycle(buffer)
                }
            }
            systemRecorder = system
            self.systemFeed = systemFeed

            // A preparation failure that has already happened ends the recording
            // here, before it is reported as running.
            if let preparationError {
                throw preparationError
            }

            status = .recording
            isPreparingTranscription = micEngine == nil
            statusMessage = L10n.t("Recording “\(meetingTitle)”", "“\(meetingTitle)” 녹음 중")
            startAutosave()
        } catch {
            await teardownCapture()
            // Capture never fully started, so there is no elapsed time to show.
            recordingStart = nil
            status = .idle
            statusMessage = ""
            lastError = error.localizedDescription
        }
    }

    /// Creates the two transcription engines and hands them the audio captured
    /// while they were being prepared. Runs after capture has started, so the
    /// meeting is recorded even when the model needs time to load.
    private func prepareEngines(generation: Int) async {
        do {
            statusMessage = L10n.t("Preparing on-device transcription…", "온디바이스 음성 인식 준비 중…")
            guard let locale = await TranscriptionEngine.resolveLocale(preference: transcriptionLocale) else {
                throw NoteTakerError.speechModelUnavailable
            }
            let micEngine = try await TranscriptionEngine(locale: locale) { [weak self] message in
                Task { @MainActor in self?.statusMessage = message }
            }
            guard isCapturing(generation) else { return }
            let systemEngine = try await TranscriptionEngine(locale: locale) { _ in }
            guard isCapturing(generation), !Task.isCancelled else { return }

            self.micEngine = micEngine
            self.systemEngine = systemEngine
            resultTasks = [
                consumeResults(from: micEngine, source: .me),
                consumeResults(from: systemEngine, source: .others),
            ]
            micFeed?.attach(micEngine)
            systemFeed?.attach(systemEngine)
            isPreparingTranscription = false
            if !isPaused {
                statusMessage = L10n.t("Recording “\(meetingTitle)”", "“\(meetingTitle)” 녹음 중")
            }
        } catch {
            guard isCapturing(generation) else { return }
            preparationError = error
            // Capture is live but there is nothing to transcribe it with, so the
            // recording is stopped rather than left running silently.
            if status == .recording {
                lastError = error.localizedDescription
                stopRecording()
            }
        }
    }

    /// Whether a recording started under `generation` is still the current one.
    private func isCapturing(_ generation: Int) -> Bool {
        captureGeneration == generation && (status == .preparing || status == .recording)
    }

    func stopRecording() {
        guard status == .recording else { return }
        status = .stopping
        statusMessage = L10n.t("Finishing transcription…", "음성 인식 마무리 중…")
        Task { await stop() }
    }

    private func stop() async {
        meetingDuration = elapsedTime
        await teardownCapture()
        discardPhantomStartSegments()
        recordingStart = nil
        pausedAccumulated = 0
        pauseBegan = nil
        isPaused = false
        gate.isPaused = false

        let meeting = Meeting(
            title: meetingTitle,
            date: meetingDate,
            duration: meetingDuration,
            segments: segments,
            keyMoments: keyMoments,
            summary: summary
        )
        do {
            let url = try store.save(meeting)
            recentMeetingCachedAt = .distantPast
            lastSavedURL = url
            statusMessage = L10n.t("Saved: \(url.lastPathComponent)", "저장됨: \(url.lastPathComponent)")
        } catch {
            lastError = L10n.t(
                "Could not save transcript: \(error.localizedDescription)",
                "녹취록을 저장하지 못했습니다: \(error.localizedDescription)")
            statusMessage = ""
        }
        status = .idle
    }

    /// Crash safety: while recording, the in-progress transcript is written to
    /// its final file every 20 seconds, so a crash or power loss costs at most
    /// the last few seconds — not the whole meeting.
    private func startAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard let self, self.status == .recording else { continue }
                let url = self.store.fileURL(date: self.meetingDate, title: self.meetingTitle)
                try? FileManager.default.createDirectory(
                    at: self.store.directory, withIntermediateDirectories: true)
                try? self.transcriptMarkdown.data(using: .utf8)?.write(to: url, options: .atomic)
            }
        }
    }

    private func teardownCapture() async {
        isPreparingTranscription = false
        autosaveTask?.cancel()
        autosaveTask = nil
        // An engine still being prepared for this recording must not attach.
        captureGeneration += 1
        preparationTask?.cancel()
        preparationTask = nil
        micRecorder?.stop()
        micRecorder = nil
        systemRecorder?.stop()
        systemRecorder = nil
        micSink?.close()
        systemSink?.close()
        captureActivity[.me] = micSink.map { sink in
            let activity = sink.captureActivity
            return CaptureActivity(receivedAudio: activity.receivedAudio, firstSignal: activity.firstSignal)
        }
        captureActivity[.others] = systemSink.map { sink in
            let activity = sink.captureActivity
            return CaptureActivity(receivedAudio: activity.receivedAudio, firstSignal: activity.firstSignal)
        }
        micSink = nil
        systemSink = nil
        micFeed = nil
        systemFeed = nil
        if let micEngine { await micEngine.finish() }
        if let systemEngine { await systemEngine.finish() }
        // Give in-flight final results a moment to land before the tasks end.
        for task in resultTasks { _ = await task.value }
        resultTasks = []
        micEngine = nil
        systemEngine = nil
    }

    private func consumeResults(from engine: TranscriptionEngine, source: SpeakerSource) -> Task<Void, Never> {
        Task { [weak self] in
            do {
                for try await result in engine.transcriber.results {
                    let text = String(result.text.characters)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let seconds = result.range.start.seconds
                    let time = seconds.isFinite ? seconds : 0
                    self?.integrate(TranscriptSegment(source: source, time: time, text: text))
                }
            } catch is CancellationError {
                // normal teardown
            } catch {
                self?.lastError = "\(source.rawValue) transcription: \(error.localizedDescription)"
            }
        }
    }

    /// Progressive transcription re-emits the same stretch of audio as it
    /// refines its guess, so one sentence can arrive several times — with a
    /// start time that creeps forward and slightly different wording. A result
    /// that closely matches the previous line from the same source, shortly
    /// after it, updates that line instead of adding a duplicate row.
    private func integrate(_ rawSegment: TranscriptSegment) {
        var segment = rawSegment
        // While recording, the capture already knows how long each track stayed
        // silent. If it was quiet long enough that 00:00 cannot be what the audio
        // says, place the line where sound actually began — so the live transcript
        // and the crash-safety autosave never show a phantom 00:00 either.
        if let onset = displacedOnset(for: segment.source) {
            if sweptSources.insert(segment.source).inserted {
                // Anything already sitting at 00:00 for this track was a guess
                // made over that silence; the later rows carry the speech.
                segments.removeAll { $0.source == segment.source && $0.time < 1 }
            }
            if segment.time < 1 { segment.time = onset }
        }
        // A recogniser's first segment is anchored to the start of its audio, so an
        // utterance that only begins later can be reported twice: once against that
        // 00:00 anchor and again at its real time. When the later report already
        // says everything the anchored line says, they are the same utterance.
        if segment.time >= 1,
           let anchored = segments.firstIndex(where: { $0.source == segment.source && $0.time < 1 }),
           Self.isRefinement(of: segments[anchored].text, by: segment.text) {
            segments.remove(at: anchored)
        }
        if let index = segments.lastIndex(where: { $0.source == segment.source }) {
            let previous = segments[index]
            let gap = segment.time - previous.time
            // A guess that starts where the previous one did is the same stretch
            // of audio being extended word by word (“The” → “The bet” → “The beta
            // shipped…”); the newer attempt supersedes it.
            let sameStretch = abs(gap) <= 0.25
            // Progressive mode can also creep the start forward by a second or
            // two while barely changing the wording, which used to leave the
            // same sentence several times in a row.
            let reworded = gap >= -0.5 && gap <= 6 && Self.isRefinement(of: previous.text, by: segment.text)
            if sameStretch || reworded {
                // A hypothesis that only restates part of this row must not
                // replace it — the words it no longer covers would be lost, and
                // multi-sentence guesses do shrink like that as the start moves
                // forward. Keep the row and let the next guess grow it again.
                guard !Self.isTrim(previous.text, segment.text) else { return }
                // Otherwise the newer guess is the better one: it covers the same
                // audio and carries the refined wording.
                var merged = previous
                merged.time = segment.time
                merged.text = segment.text
                segments.remove(at: index)
                let target = segments.firstIndex { $0.time > merged.time } ?? segments.endIndex
                segments.insert(merged, at: target)
                return
            }
        }
        let index = segments.firstIndex { $0.time > segment.time } ?? segments.endIndex
        segments.insert(segment, at: index)
    }

    /// Where a track's audio really starts, when it stayed silent long enough that
    /// a 00:00 timestamp cannot be what the recording says.
    private func displacedOnset(for source: SpeakerSource) -> TimeInterval? {
        let sink = source == .me ? micSink : systemSink
        guard let activity = sink?.captureActivity, activity.receivedAudio,
              let firstSignal = activity.firstSignal,
              firstSignal > Self.leadingSilenceLimit
        else { return nil }
        return firstSignal
    }

    /// Speech recognition can stamp its first hypothesis at 00:00 for speech that
    /// only began much later — a guess made over the leading silence, or a
    /// fragment of an utterance it also reports at its real time. The capture
    /// measured when each track first became audible, so a 00:00 line is checked
    /// against that instead of trusted.
    private func discardPhantomStartSegments() {
        guard !segments.isEmpty else { return }

        func onset(displacedFor source: SpeakerSource) -> TimeInterval? {
            guard let activity = captureActivity[source], activity.receivedAudio else { return nil }
            let firstSignal = activity.firstSignal ?? .infinity
            return firstSignal > Self.leadingSilenceLimit ? firstSignal : nil
        }

        let phantomIndices = segments.indices.filter { index in
            let segment = segments[index]
            guard segment.time < 1, onset(displacedFor: segment.source) != nil else { return false }
            // Only lines the rest of the transcript covers are dropped; a lone
            // line is moved to where its audio actually starts instead.
            return segments.contains { $0.source == segment.source && $0.time >= 1 }
        }
        if !phantomIndices.isEmpty {
            let dropped = Set(phantomIndices)
            segments = segments.enumerated().filter { !dropped.contains($0.offset) }.map(\.element)
        }
        for index in segments.indices {
            let segment = segments[index]
            guard segment.time < 1, let start = onset(displacedFor: segment.source), start.isFinite else { continue }
            segments[index].time = start
        }
        segments.sort { $0.time < $1.time }
    }

    /// Whether `new` looks like another attempt at `previous` rather than a
    /// different sentence: it contains everything `previous` said, or the two
    /// share most of their words (so “offlineing … roadm map” still matches
    /// “offline … roadmap”).
    private static func isRefinement(of previous: String, by new: String) -> Bool {
        let a = words(in: previous)
        let b = words(in: new)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a.isSubset(of: b) { return true }
        return Double(a.intersection(b).count) / Double(a.union(b).count) >= 0.6
    }

    /// Whether `new` says strictly less than `previous` — every word of it is
    /// already in the row, but not the other way round.
    private static func isTrim(_ previous: String, _ new: String) -> Bool {
        let a = words(in: previous)
        let b = words(in: new)
        guard !b.isEmpty else { return true }
        return b.isSubset(of: a) && b.count < a.count
    }

    private static func words(in text: String) -> Set<String> {
        Set(text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init))
    }

    // MARK: - Key moments

    func requestKeyMomentEntry() {
        guard status == .recording else { return }
        NSApp.activate(ignoringOtherApps: true)
        openTranscriptWindow()
        focusKeyMomentField = true
    }

    func addKeyMoment(_ note: String) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard status == .recording, !trimmed.isEmpty, recordingStart != nil else { return }
        keyMoments.append(KeyMoment(time: elapsedTime, note: trimmed))
    }

    // MARK: - Transcript utilities

    var transcriptMarkdown: String {
        Meeting(
            title: meetingTitle,
            date: meetingDate,
            duration: elapsedTime,
            segments: segments,
            keyMoments: keyMoments,
            summary: summary
        ).markdown
    }

    func copyTranscript() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcriptMarkdown, forType: .string)
        statusMessage = L10n.t("Transcript copied to clipboard", "녹취록이 클립보드에 복사되었습니다")
    }

    /// Recent meetings for the menu bar, cached for a couple of seconds so a
    /// stream of transcript updates does not re-scan the folder for each one.
    func recentMeetingsForMenu() -> [URL] {
        let now = Date()
        if now.timeIntervalSince(recentMeetingCachedAt) > 2 {
            recentMeetingCache = store.recentMeetings()
            recentMeetingCachedAt = now
        }
        return recentMeetingCache
    }

    func openTranscriptWindow() {
        // Raise an existing transcript window, or ask SwiftUI to open one.
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.contains("transcript") == true }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindowAction?("transcript")
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    var openWindowAction: ((String) -> Void)?

    // MARK: - Summarization

    func summarize() {
        guard status == .idle, !segments.isEmpty || !keyMoments.isEmpty else { return }
        status = .summarizing
        lastError = nil
        let provider = summaryProvider
        statusMessage = L10n.t("Summarizing with \(provider.displayName)…", "\(provider.displayName)(으)로 요약 중…")
        Task { await runSummarization(provider: provider) }
    }

    /// Menu entry point: summarizes the in-memory meeting if there is one,
    /// otherwise the most recently saved transcript on disk.
    func summarizeLastMeeting() {
        if !segments.isEmpty || !keyMoments.isEmpty {
            summarize()
        } else if let latest = store.recentMeetings(limit: 1).first {
            summarizeFile(latest)
        }
    }

    /// Summarizes a saved transcript file; the summary is appended to the file.
    func summarizeFile(_ url: URL) {
        guard status == .idle else { return }
        guard let content = try? String(contentsOf: url, encoding: .utf8), !content.isEmpty else {
            lastError = L10n.t("Could not read \(url.lastPathComponent).", "\(url.lastPathComponent)을(를) 읽을 수 없습니다.")
            return
        }
        status = .summarizing
        lastError = nil
        let provider = summaryProvider
        statusMessage = L10n.t("Summarizing \(url.lastPathComponent)…", "\(url.lastPathComponent) 요약 중…")
        Task { await runFileSummarization(content: content, url: url, provider: provider) }
    }

    private func makeAuth(for provider: SummaryProvider) -> ProviderAuth {
        switch provider {
        case .ollama:
            return .none
        case .anthropic:
            if anthropicAuthMode == "local" {
                return .claudeLocalCredentials
            }
            return .apiKey(Keychain.get(account: provider.keychainAccount) ?? "")
        case .openai, .gemini, .openaiCompatible:
            return .apiKey(Keychain.get(account: provider.keychainAccount) ?? "")
        }
    }

    private func runFileSummarization(content: String, url: URL, provider: SummaryProvider) async {
        do {
            let text = try await SummaryService.summarize(
                transcript: content,
                provider: provider,
                model: model(for: provider),
                auth: makeAuth(for: provider)
            )
            summary = text
            lastSavedURL = url
            let updated = content + "\n\n---\n\n" + text + "\n"
            try? updated.data(using: .utf8)?.write(to: url, options: .atomic)
            statusMessage = L10n.t("Summary added to \(url.lastPathComponent)", "\(url.lastPathComponent)에 요약이 추가되었습니다")
            openTranscriptWindow()
        } catch {
            lastError = error.localizedDescription
            statusMessage = ""
        }
        status = .idle
    }

    private func runSummarization(provider: SummaryProvider) async {
        do {
            let auth = makeAuth(for: provider)
            let text = try await SummaryService.summarize(
                transcript: transcriptMarkdown,
                provider: provider,
                model: model(for: provider),
                auth: auth
            )
            summary = text
            statusMessage = L10n.t("Summary ready", "요약 완료")
            // Re-save the meeting file with the summary included.
            let meeting = Meeting(
                title: meetingTitle,
                date: meetingDate,
                duration: meetingDuration,
                segments: segments,
                keyMoments: keyMoments,
                summary: text
            )
            if let url = lastSavedURL {
                try? meeting.markdown.data(using: .utf8)?.write(to: url, options: .atomic)
            } else {
                lastSavedURL = try? store.save(meeting)
            }
        } catch {
            lastError = error.localizedDescription
            statusMessage = ""
        }
        status = .idle
    }
}

/// Optional, read-only calendar lookup used to auto-title recordings.
enum CalendarTitles {
    static func currentEventTitle() async -> String? {
        let store = EKEventStore()
        let granted = (try? await store.requestFullAccessToEvents()) ?? false
        guard granted else { return nil }
        let now = Date()
        let predicate = store.predicateForEvents(
            withStart: now.addingTimeInterval(-5 * 60),
            end: now.addingTimeInterval(10 * 60),
            calendars: nil)
        let event = store.events(matching: predicate)
            .filter { !$0.isAllDay }
            .sorted { $0.startDate < $1.startDate }
            .first
        guard let title = event?.title, !title.isEmpty else { return nil }
        // File names can't contain path separators.
        return title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
    }
}
