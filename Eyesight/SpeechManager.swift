//
//  SpeechManager.swift
//  Eyesight
//
//  Natural-sounding speech with premium voice selection,
//  intelligent cooldown, and queue management. 100% on-device.
//

import AVFoundation
import Combine

@MainActor
final class SpeechManager: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {

    @Published var isEnabled: Bool = true
    @Published private(set) var isSpeaking: Bool = false
    @Published private(set) var voiceName: String = "Default"
    @Published private(set) var needsVoiceDownload: Bool = false

    private let synthesizer = AVSpeechSynthesizer()
    private var selectedVoice: AVSpeechSynthesisVoice?
    private var lastSpoken: Date = .distantPast
    private var lastMessage: String = ""
    private let minInterval: TimeInterval = 2.5  // Don't speak more than once per 2.5s

    override init() {
        super.init()
        synthesizer.delegate = self
        configureAudioSession()
        findBestVoice()
    }

    // MARK: - Voice Selection

    private func findBestVoice() {
        let voices = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.starts(with: "en") }

        // Priority 1: Specifically target "Siri Voice 2" as requested by the user
        if let siriVoice2 = voices.first(where: { $0.name.lowercased().contains("siri") && $0.name.lowercased().contains("voice 2") }) {
            selectedVoice = siriVoice2
            voiceName = siriVoice2.name
            needsVoiceDownload = false
            return
        }
        
        // Priority 2: Try to capture any other built-in Siri voice
        if let siriVoice = voices.first(where: { $0.name.lowercased().contains("siri") }) {
            selectedVoice = siriVoice
            voiceName = siriVoice.name
            needsVoiceDownload = false
            return
        }

        // Priority 3: High quality premium voices if the user downloaded them
        let preferredVoiceIDs = [
            "com.apple.ttsbundle.siri_female_en-US_compact",
            "com.apple.ttsbundle.siri_male_en-US_compact",
            "com.apple.voice.premium.en-US.Zoe",
            "com.apple.voice.premium.en-US.Ava",
            "com.apple.voice.premium.en-US.Samantha",
            "com.apple.voice.premium.en-GB.Daniel",
            "com.apple.speech.synthesis.voice.Alex"
        ]

        // Try preferred voices first
        for voiceID in preferredVoiceIDs {
            if let voice = AVSpeechSynthesisVoice(identifier: voiceID) {
                selectedVoice = voice
                voiceName = voice.name
                needsVoiceDownload = false
                return
            }
        }
        
        // Priority 3: Any Premium or Enhanced voice
        if let premium = voices.first(where: { $0.quality == .premium }) {
            selectedVoice = premium
            voiceName = premium.name
            needsVoiceDownload = false
        } else if let enhanced = voices.first(where: { $0.quality == .enhanced }) {
            selectedVoice = enhanced
            voiceName = enhanced.name
            needsVoiceDownload = false
        } else {
            // Priority 4: Default fallback
            selectedVoice = AVSpeechSynthesisVoice(language: "en-US")
            voiceName = "System Default"
            needsVoiceDownload = true
        }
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
        } catch {
            // Non-fatal — speech will still work, just might conflict with other audio
        }
    }

    // MARK: - Speak

    func speak(_ text: String, interrupt: Bool = false) {
        guard isEnabled, !text.isEmpty else { return }

        let now = Date()

        // Dedup: Don't repeat the exact same message
        if text == lastMessage && now.timeIntervalSince(lastSpoken) < 8.0 { return }

        // Cooldown: Don't flood the user
        if !interrupt && now.timeIntervalSince(lastSpoken) < minInterval { return }

        // If already speaking and not interrupting, skip
        if synthesizer.isSpeaking && !interrupt { return }

        if interrupt && synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .word)
        }

        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = selectedVoice

        // Natural pacing: Slightly conversational rate, normal pitch.
        // Some default voices sound VERY robotic if pitch is tweaked too high, so we keep it close to 1.0.
        utterance.rate = 0.52 // Slightly faster than default is often perceived as more conversational
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0
        utterance.preUtteranceDelay = 0.0
        utterance.postUtteranceDelay = 0.1

        synthesizer.speak(utterance)
        isSpeaking = true
        lastSpoken = now
        lastMessage = text
    }

    func stop() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
    }

    // MARK: - Delegate

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
        }
    }
}
