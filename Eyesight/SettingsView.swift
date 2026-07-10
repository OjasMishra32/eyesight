//
//  SettingsView.swift
//  Eyesight
//
//  Premium settings panel with glassmorphism accents.
//  Grouped sections: Guidance, Speech, Haptics, Display, Privacy, About.
//  All persisted via UserDefaults through EyesightEngine. VoiceOver-first.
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
                    .accessibilityHint("Choose how much information Eyesight announces")

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Verbosity")
                            Spacer()
                            Text(verbosityLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(accentCyan.opacity(0.7))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(accentCyan.opacity(0.1)))
                        }
                        Slider(value: $engine.verbosity, in: 0...1, step: 0.1)
                            .tint(accentCyan)
                            .accessibilityLabel("Verbosity")
                            .accessibilityValue(verbosityLabel)
                    }
                } header: {
                    Label("Guidance", systemImage: "eye.fill")
                        .foregroundStyle(accentCyan)
                } footer: {
                    Text("Minimal: hazards only. Standard: hazards + key objects. Exploratory: everything nearby.")
                }

                // MARK: - Speech
                Section {
                    Toggle("Voice Announcements", isOn: $engine.speechManager.isEnabled)
                        .tint(accentCyan)
                        .accessibilityLabel("Voice announcements")
                        .accessibilityHint("Toggle spoken guidance on or off")

                    HStack {
                        Text("Voice")
                        Spacer()
                        Text(engine.speechManager.voiceName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Current voice: \(engine.speechManager.voiceName)")

                    if engine.speechManager.needsVoiceDownload {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.down.circle.fill")
                                .foregroundStyle(.orange)
                                .font(.title3)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Better Voice Available")
                                    .font(.subheadline.weight(.semibold))
                                Text("Download Siri US Voice 2 in Settings → Accessibility → Spoken Content → Voices")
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
                        .accessibilityHint("Audio clicking that speeds up as obstacles get closer")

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
                        .accessibilityHint("Visual overlay showing path and object outlines. Not required for core use.")

                    Toggle("OCR Text Detection", isOn: $engine.visionAnalyzer.ocrEnabled)
                        .tint(accentCyan)
                        .accessibilityLabel("Text detection")
                        .accessibilityHint("Detect and read text and signs in the environment")
                } header: {
                    Label("Display", systemImage: "eye.trianglebadge.exclamationmark")
                        .foregroundStyle(accentCyan)
                } footer: {
                    Text("AR overlay is optional. Disable to save battery. All core navigation works through audio and haptics alone.")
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
                            Text("All processing happens on your iPhone. No data is sent to any server. No camera frames are stored.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Privacy: All processing is 100% on-device. No data is sent anywhere.")
                } header: {
                    Label("Privacy", systemImage: "lock.fill")
                        .foregroundStyle(.green)
                }

                // MARK: - About
                Section {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text("2.0")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("Detection Labels")
                        Spacer()
                        Text("1000+")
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
        }
        .preferredColorScheme(.dark)
    }

    private var verbosityLabel: String {
        if engine.verbosity < 0.25 { return "Quiet" }
        if engine.verbosity < 0.5 { return "Low" }
        if engine.verbosity < 0.75 { return "Medium" }
        return "Talkative"
    }
}
