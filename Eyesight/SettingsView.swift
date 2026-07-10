//
//  SettingsView.swift
//  Eyesight
//
//  Grouped sections: Guidance, Speech (voice picker + rate), Haptics,
//  Display, Privacy, About. Persisted via UserDefaults through the
//  engine and managers. VoiceOver-first.
//

import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var engine: EyesightEngine
    @Environment(\.dismiss) private var dismiss

    private let accentCyan = Color(red: 0.2, green: 0.85, blue: 1.0)

    var body: some View {
        NavigationStack {
            List {
                // MARK: - Guidance
                Section {
                    Picker("Mode", selection: $engine.guidanceMode) {
                        ForEach(GuidanceMode.allCases, id: \.self) { mode in
                            Label(mode.rawValue, systemImage: mode.sfSymbol)
                                .tag(mode)
                        }
                    }
                    .accessibilityLabel("Guidance mode")
                    .accessibilityHint("How much Eyesight announces")
                } header: {
                    Label("Guidance", systemImage: "eye.fill")
                        .foregroundStyle(accentCyan)
                } footer: {
                    Text("Minimal: hazards only. Standard: hazards, people, doors, close objects. Explore: everything, including signs and room names.")
                }

                // MARK: - Speech
                Section {
                    Toggle("Voice Announcements", isOn: $engine.speechManager.isEnabled)
                        .tint(accentCyan)
                        .accessibilityLabel("Voice announcements")

                    Picker("Voice", selection: Binding(
                        get: {
                            engine.speechManager.availableVoices
                                .first { $0.name == engine.speechManager.voiceName }?.id ?? ""
                        },
                        set: { engine.speechManager.selectVoice(identifier: $0) }
                    )) {
                        ForEach(engine.speechManager.availableVoices) { voice in
                            Text("\(voice.name) · \(voice.quality)")
                                .tag(voice.id)
                        }
                    }
                    .accessibilityLabel("Voice: \(engine.speechManager.voiceName)")

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Speaking Rate")
                            Spacer()
                            Text(rateLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(accentCyan.opacity(0.7))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(accentCyan.opacity(0.1)))
                        }
                        Slider(value: $engine.speechManager.rateMultiplier, in: 0.7...1.4, step: 0.05)
                            .tint(accentCyan)
                            .accessibilityLabel("Speaking rate")
                            .accessibilityValue(rateLabel)
                            .onChange(of: engine.speechManager.rateMultiplier) {
                                engine.speechManager.speak("This is my speed.", priority: .high, interruptCurrent: true)
                            }
                    }

                    if engine.speechManager.needsVoiceDownload {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.down.circle.fill")
                                .foregroundStyle(.orange)
                                .font(.title3)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Better Voice Available")
                                    .font(.subheadline.weight(.semibold))
                                Text("Download a Premium or Enhanced voice in Settings → Accessibility → Spoken Content → Voices, then come back here.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Label("Speech", systemImage: "speaker.wave.3.fill")
                        .foregroundStyle(accentCyan)
                }

                // MARK: - Haptics
                Section {
                    Toggle("Haptic Feedback", isOn: $engine.hapticsManager.isEnabled)
                        .tint(accentCyan)
                        .accessibilityLabel("Haptic feedback")

                    Toggle("Proximity Clicks", isOn: $engine.hapticsManager.audioClicksEnabled)
                        .tint(accentCyan)
                        .accessibilityLabel("Proximity audio clicks")
                        .accessibilityHint("Clicks speed up as obstacles get closer")

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Intensity")
                            Spacer()
                            Text("\(Int(engine.hapticsManager.intensityMultiplier * 100))%")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(accentCyan.opacity(0.7))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(accentCyan.opacity(0.1)))
                        }
                        Slider(value: $engine.hapticsManager.intensityMultiplier, in: 0.5...2.0, step: 0.1)
                            .tint(accentCyan)
                            .accessibilityLabel("Haptic intensity")
                            .accessibilityValue("\(Int(engine.hapticsManager.intensityMultiplier * 100)) percent")
                    }

                    Button(action: { engine.hapticsManager.playHazardPattern(.obstacle) }) {
                        HStack {
                            Image(systemName: "hand.tap.fill")
                                .foregroundStyle(accentCyan)
                            Text("Test Haptics")
                                .foregroundStyle(accentCyan)
                        }
                    }
                    .accessibilityLabel("Test haptic feedback")
                } header: {
                    Label("Haptics", systemImage: "hand.point.up.braille.fill")
                        .foregroundStyle(accentCyan)
                }

                // MARK: - Display & Detection
                Section {
                    Toggle("AR Overlay", isOn: $engine.arOverlayEnabled)
                        .tint(accentCyan)
                        .accessibilityLabel("AR camera overlay")
                        .accessibilityHint("Visual overlay for sighted helpers. Not needed for audio guidance.")

                    Toggle("Read Signs & Text", isOn: $engine.visionAnalyzer.ocrEnabled)
                        .tint(accentCyan)
                        .accessibilityLabel("Sign and text reading")
                } header: {
                    Label("Display", systemImage: "eye.trianglebadge.exclamationmark")
                        .foregroundStyle(accentCyan)
                } footer: {
                    Text("The AR overlay is optional — all navigation works through audio and haptics alone.")
                }

                // MARK: - Privacy
                Section {
                    HStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(.green.opacity(0.15))
                                .frame(width: 40, height: 40)
                            Image(systemName: "lock.shield.fill")
                                .foregroundStyle(.green)
                                .font(.title3)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("100% On-Device")
                                .font(.subheadline.weight(.bold))
                            Text("All processing happens on your iPhone. No data leaves the device. No frames are stored.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Privacy: all processing is on-device. Nothing is sent anywhere.")
                } header: {
                    Label("Privacy", systemImage: "lock.fill")
                        .foregroundStyle(.green)
                }

                // MARK: - About
                Section {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text("3.0")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("Detection")
                        Spacer()
                        Text("Vision + LiDAR fusion")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(accentCyan.opacity(0.7))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(accentCyan.opacity(0.1)))
                    }

                    Button(action: {
                        UserDefaults.standard.set(false, forKey: "onboardingComplete")
                        engine.hasCompletedOnboarding = false
                    }) {
                        HStack {
                            Image(systemName: "arrow.counterclockwise")
                                .foregroundStyle(.orange)
                            Text("Reset Onboarding")
                                .foregroundStyle(.orange)
                        }
                    }
                    .accessibilityLabel("Reset onboarding tutorial")
                } header: {
                    Label("About", systemImage: "info.circle")
                        .foregroundStyle(accentCyan)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        engine.savePreferences()
                        dismiss()
                    }
                    .font(.body.weight(.bold))
                    .foregroundStyle(accentCyan)
                    .accessibilityLabel("Save settings and close")
                }
            }
            .onAppear {
                engine.speechManager.refreshVoices()
            }
        }
        .preferredColorScheme(.dark)
    }

    private var rateLabel: String {
        let r = engine.speechManager.rateMultiplier
        if r < 0.85 { return "Relaxed" }
        if r < 1.05 { return "Normal" }
        if r < 1.25 { return "Brisk" }
        return "Fast"
    }
}
