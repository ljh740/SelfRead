import AVFoundation
import MediaPlayer
import Observation

/// 听书：逐段朗读当前章节，读完自动接下一章；支持后台播放、锁屏控制、语速、音色与定时关闭
@MainActor
@Observable
final class SpeechController {
    enum SleepTimer: Equatable {
        case off
        case at(Date)
        case endOfChapter
    }

    private(set) var isActive = false
    private(set) var isPaused = false
    /// 正在朗读的位置（段落 -1 表示章节标题）
    private(set) var current: ReadPosition?
    private(set) var sleepTimer: SleepTimer = .off

    @ObservationIgnored private let model: ReaderModel
    @ObservationIgnored private let settings: ReaderSettings
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private lazy var delegate = Delegate(owner: self)
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?

    init(model: ReaderModel, settings: ReaderSettings) {
        self.model = model
        self.settings = settings
        synthesizer.delegate = delegate
    }

    /// 可选的中文音色
    static var chineseVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("zh") }
            .sorted { ($0.language, $0.name) < ($1.language, $1.name) }
    }

    static func languageName(_ code: String) -> String {
        switch code {
        case "zh-CN": "普通话"
        case "zh-TW": "台湾"
        case "zh-HK": "粤语"
        default: code
        }
    }

    // MARK: 控制

    func start() {
        guard !isActive else { return }
        isActive = true
        isPaused = false
        activateAudioSession()
        setupRemoteCommands()
        let position = model.position
        speak(at: ReadPosition(chapter: position.chapter, paragraph: max(position.paragraph, 0)))
    }

    func pause() {
        guard isActive, !isPaused else { return }
        synthesizer.pauseSpeaking(at: .word)
        isPaused = true
        updateNowPlaying()
    }

    func resume() {
        guard isActive, isPaused else { return }
        isPaused = false
        if synthesizer.isPaused {
            synthesizer.continueSpeaking()
        } else if let current {
            speak(at: current)
        }
        updateNowPlaying()
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        isPaused = false
        current = nil
        sleepTimer = .off
        sleepTask?.cancel()
        synthesizer.stopSpeaking(at: .immediate)
        teardownRemoteCommands()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func nextChapter() {
        guard let current, model.catalog.indices.contains(current.chapter + 1) else { return }
        synthesizer.stopSpeaking(at: .immediate)
        speak(at: ReadPosition(chapter: current.chapter + 1, paragraph: -1))
    }

    /// 语速、音色变化后从当前段重新朗读
    func restartCurrentParagraph() {
        guard isActive, let current else { return }
        synthesizer.stopSpeaking(at: .immediate)
        if !isPaused { speak(at: current) }
    }

    func setSleepTimer(_ timer: SleepTimer) {
        sleepTimer = timer
        sleepTask?.cancel()
        if case .at(let date) = timer {
            sleepTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(date.timeIntervalSinceNow, 0)))
                guard !Task.isCancelled else { return }
                self?.stop()
            }
        }
    }

    // MARK: 朗读

    private func speak(at position: ReadPosition) {
        Task {
            // 章节未加载则先加载（会走缓存）
            if model.display[position.chapter] == nil {
                do { try await model.load(position.chapter) } catch {
                    stop()
                    return
                }
            }
            guard isActive, let chapter = model.display[position.chapter] else { return }
            // 跳过被屏蔽的空段落
            var position = position
            while chapter.paragraphs.indices.contains(position.paragraph), chapter.paragraphs[position.paragraph].isEmpty {
                position.paragraph += 1
            }
            let text: String
            if position.paragraph < 0 {
                text = chapter.title
            } else if chapter.paragraphs.indices.contains(position.paragraph) {
                text = chapter.paragraphs[position.paragraph]
            } else {
                chapterFinished(position.chapter)
                return
            }
            current = position
            model.followSpeech(position)
            #if DEBUG || DEBUGHOOKS
            NSLog("[Speech] 朗读 %d/%d：%@", position.chapter, position.paragraph, String(text.prefix(20)))
            #endif
            updateNowPlaying()
            synthesizer.speak(makeUtterance(text))
        }
    }

    private func makeUtterance(_ text: String) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        let rate = AVSpeechUtteranceDefaultSpeechRate * Float(settings.ttsRate)
        utterance.rate = min(max(rate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        utterance.voice = settings.ttsVoice.flatMap(AVSpeechSynthesisVoice.init(identifier:))
            ?? AVSpeechSynthesisVoice(language: settings.useSimplified ? "zh-CN" : "zh-TW")
        utterance.postUtteranceDelay = 0.15
        return utterance
    }

    fileprivate func utteranceFinished() {
        guard isActive, !isPaused, let current else { return }
        speak(at: ReadPosition(chapter: current.chapter, paragraph: current.paragraph + 1))
    }

    private func chapterFinished(_ chapter: Int) {
        if sleepTimer == .endOfChapter || !model.catalog.indices.contains(chapter + 1) {
            stop()
            return
        }
        speak(at: ReadPosition(chapter: chapter + 1, paragraph: -1))
    }

    // MARK: 音频会话与锁屏控制

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio)
        try? session.setActive(true)
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated {
                if raw == AVAudioSession.InterruptionType.began.rawValue { self?.pause() }
            }
        }
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in self?.resume(); return .success }
        center.pauseCommand.addTarget { [weak self] _ in self?.pause(); return .success }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.isPaused ? self.resume() : self.pause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in self?.nextChapter(); return .success }
    }

    private func teardownRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        [center.playCommand, center.pauseCommand, center.togglePlayPauseCommand, center.nextTrackCommand]
            .forEach { $0.removeTarget(nil) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        interruptionObserver = nil
    }

    private func updateNowPlaying() {
        guard let current else { return }
        let title = model.display[current.chapter]?.title ?? ""
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: settings.display(model.book.title),
            MPNowPlayingInfoPropertyPlaybackRate: isPaused ? 0.0 : 1.0,
        ]
    }

    /// AVSpeechSynthesizerDelegate 桥接（回调在主线程）
    private final class Delegate: NSObject, AVSpeechSynthesizerDelegate {
        weak var owner: SpeechController?
        init(owner: SpeechController) { self.owner = owner }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            Task { @MainActor [weak owner] in owner?.utteranceFinished() }
        }
    }
}
