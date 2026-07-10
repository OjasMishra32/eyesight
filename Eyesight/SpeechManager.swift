//
//  SpeechManager.swift
//  Eyesight
//
//  Priority-preemptive speech. Critical callouts interrupt instantly,
//  high-priority preempts ambient chatter at a word boundary, normal
//  coalesces in a short queue, low speaks only when idle. Spatial
//  information goes stale fast, so queued utterances expire instead of
//  playing late and wrong. Voice selection ranks by actual synthesis
//  quality (premium > enhanced > compact) with a user override.
//

import AVFoundation
import Combine

@MainActor
final class SpeechManager: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {

    @Published var isEnabled: Bool = true {
        didSet { if !isEnabled { stopAll() } }
    }
    @Published private(set) var isSpeaking: Bool = false
    @Published private(set) var voiceName: String = "Default"
    @Published private(set) var needsVoiceDownload: Bool = false
    @Published private(set) var lastSpokenText: String = ""
    @Published private(set) var availableVoices: [VoiceOption] = []

    /// 0.7–1.4× on top of the base rate. Blind users usually run fast.
    @Published var rateMultiplier: Float {
        didSet { UserDefaults.standard.set(rateMultiplier, forKey: "speechRate") }
    }

    struct VoiceOption: Identifiable, Hashable {
        let id: String        // AVSpeechSynthesisVoice identifier
        let name: String
        let quality: String   // "Premium" / "Enhanced" / "Compact"
        let language: String
    }

    // MARK: - Internals

    private let synthesizer = AVSpeechSynthesizer()
    private var selectedVoice: AVSpeechSynthesisVoice?

    private struct PendingUtterance {
        let text: String
        let priority: SpeechPriority
        let created: Date
        let key: String?

        var maxAge: TimeInterval {
            switch priority {
            case .critical: return 10
            case .high:     return 2.5
            case .normal:   return 4.0
            case .low:      return 1.5
            }
        }

        var isStale: Bool { Date().timeIntervalSince(created) > maxAge }
    }

    private var queue: [PendingUtterance] = []
    private var currentPriority: SpeechPriority = .low
    private var recentTexts: [String: Date] = [:]
    private let dedupWindow: TimeInterval = 5.0

    // MARK: - Init

    override init() {
        let saved = UserDefaults.standard.object(forKey: "speechRate") as? Float
        rateMultiplier = saved ?? 1.0
        super.init()
        synthesizer.delegate = self
        configureAudioSession()
        loadVoiceInventory()
        selectBestVoice()
    }

    // MARK: - Voice Selection

    private static let noveltyNames: Set<String> = [
        "albert", "bad news", "bahh", "bells", "boing", "bubbles",
        "cellos", "good news", "jester", "organ", "superstar",
        "trinoids", "whisper", "wobble", "zarvox", "fred", "junior",
        "kathy", "ralph", "grandma", "grandpa", "flo", "eddy",
        "reed", "rocko", "sandy", "shelley"
    ]

    private func loadVoiceInventory() {
        let english = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") }
            .filter { !Self.noveltyNames.contains($0.name.lowercased().components(separatedBy: " (").first ?? "") }

        func qualityLabel(_ v: AVSpeechSynthesisVoice) -> String {
            switch v.quality {
            case .premium:  return "Premium"
            case .enhanced: return "Enhanced"
            default:        return "Compact"
            }
        }
        func rank(_ v: AVSpeechSynthesisVoice) -> Int {
            var r: Int
            switch v.quality {
            case .premium:  r = 0
            case .enhanced: r = 100
            default:        r = 200
            }
            if v.name.localizedCaseInsensitiveContains("siri") { r -= 50 }
            if v.language == "en-US" { r -= 10 }
            return r
        }

        availableVoices = english
            .sorted { rank($0) < rank($1) }
            .map { VoiceOption(id: $0.identifier, name: $0.name,
                               quality: qualityLabel($0), language: $0.language) }
    }

    private func selectBestVoice() {
        // 1. User's saved pick, if still installed
        if let savedID = UserDefaults.standard.string(forKey: "voiceIdentifier"),
           let voice = AVSpeechSynthesisVoice(identifier: savedID) {
            apply(voice)
            return
        }
        // 2. Best-ranked installed voice from the inventory
        if let best = availableVoices.first,
           let voice = AVSpeechSynthesisVoice(identifier: best.id) {
            apply(voice)
            needsVoiceDownload = best.quality == "Compact"
            return
        }
        // 3. System default
        selectedVoice = AVSpeechSynthesisVoice(language: "en-US")
        voiceName = "System Default"
        needsVoiceDownload = true
    }

    private func apply(_ voice: AVSpeechSynthesisVoice) {
        selectedVoice = voice
        voiceName = voice.name
        needsVoiceDownload = voice.quality == .default
    }

    func selectVoice(identifier: String) {
        guard let voice = AVSpeechSynthesisVoice(identifier: identifier) else { return }
        apply(voice)
        UserDefaults.standard.set(identifier, forKey: "voiceIdentifier")
        speak("This is my voice.", priority: .high, interruptCurrent: true)
    }

    /// Re-scan after returning from Settings (user may have downloaded a voice).
    func refreshVoices() {
        loadVoiceInventory()
        selectBestVoice()
    }

    // MARK: - Audio Session

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playback,
                mode: .voicePrompt,
                options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers]
            )
            try session.setActive(true)
        } catch { /* speech still works; may mix with other audio */ }
    }

    func reassertPlaybackSession() {
        configureAudioSession()
    }

    // MARK: - Speak

    /// Enqueue speech. `key` lets a newer utterance about the same thing
    /// replace a queued older one instead of stacking behind it.
    func speak(_ text: String,
               priority: SpeechPriority = .normal,
               interruptCurrent: Bool = false,
               key: String? = nil) {
        guard isEnabled, !text.isEmpty else { return }

        let now = Date()

        // Identical text within the dedup window: skip (critical exempt).
        if priority != .critical,
           let last = recentTexts[text], now.timeIntervalSince(last) < dedupWindow {
            return
        }

        let utterance = PendingUtterance(text: text, priority: priority, created: now, key: key)

        switch priority {
        case .critical:
            queue.removeAll { $0.priority < .high }
            if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
            play(utterance)

        case .high:
            if let key { queue.removeAll { $0.key == key } }
            if synthesizer.isSpeaking {
                if currentPriority <= .normal || interruptCurrent {
                    // Preempt chatter at a word boundary; didCancel drains the queue.
                    queue.insert(utterance, at: 0)
                    synthesizer.stopSpeaking(at: interruptCurrent ? .immediate : .word)
                } else {
                    queue.insert(utterance, at: 0)
                }
            } else {
                play(utterance)
            }

        case .normal:
            if synthesizer.isSpeaking {
                if let key { queue.removeAll { $0.key == key } }
                queue.append(utterance)
                // Keep the queue shallow — old awareness info is noise.
                while queue.count > 3 {
                    if let idx = queue.lastIndex(where: { $0.priority == .low })
                        ?? queue.lastIndex(where: { $0.priority == .normal }) {
                        queue.remove(at: idx)
                    } else { break }
                }
            } else {
                play(utterance)
            }

        case .low:
            // Ambient info never waits its turn.
            guard !synthesizer.isSpeaking, queue.isEmpty else { return }
            play(utterance)
        }
    }

    private func play(_ pending: PendingUtterance) {
        let utterance = AVSpeechUtterance(string: pending.text)
        utterance.voice = selectedVoice

        let baseRate: Float = 0.52
        let rate = min(0.62, max(0.4, baseRate * rateMultiplier))
        switch pending.priority {
        case .critical:
            utterance.rate = min(0.62, rate + 0.03)
            utterance.volume = 1.0
        case .high:
            utterance.rate = rate
            utterance.volume = 1.0
        case .normal, .low:
            utterance.rate = rate
            utterance.volume = 0.95
        }
        utterance.pitchMultiplier = 1.0
        utterance.preUtteranceDelay = 0
        utterance.postUtteranceDelay = 0.05

        currentPriority = pending.priority
        isSpeaking = true
        lastSpokenText = pending.text
        recentTexts[pending.text] = Date()
        if recentTexts.count > 40 {
            let cutoff = Date().addingTimeInterval(-dedupWindow)
            recentTexts = recentTexts.filter { $0.value > cutoff }
        }
        synthesizer.speak(utterance)
    }

    private func drainQueue() {
        queue.removeAll { $0.isStale }
        guard !queue.isEmpty else {
            isSpeaking = false
            currentPriority = .low
            return
        }
        queue.sort { $0.priority > $1.priority }
        play(queue.removeFirst())
    }

    // MARK: - Control

    func stopAll() {
        queue.removeAll()
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
        currentPriority = .low
    }

    // MARK: - AVSpeechSynthesizerDelegate

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.drainQueue() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.drainQueue() }
    }
}
