//
//  OnboardingView.swift
//  Eyesight
//
//  Multi-step onboarding: Welcome → Permissions → Mode Selection →
//  Haptic Calibration → Ready. VoiceOver-first with beautiful
//  full-screen pages and SF Symbol illustrations.
//

import SwiftUI

struct OnboardingView: View {
    @EnvironmentObject var engine: EyesightEngine
    @State private var page = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let pageCount = 4

    var body: some View {
        ZStack {
            // Background
            LinearGradient(
                colors: [Color(red: 0.05, green: 0.05, blue: 0.12),
                         Color(red: 0.02, green: 0.02, blue: 0.08)],
                startPoint: .top, endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                // Page content
                TabView(selection: $page) {
                    welcomePage.tag(0)
                    modePage.tag(1)
                    hapticPage.tag(2)
                    readyPage.tag(3)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .animation(reduceMotion ? nil : .spring(response: 0.5), value: page)

                // Page dots
                HStack(spacing: 8) {
                    ForEach(0..<pageCount, id: \.self) { i in
                        Circle()
                            .fill(i == page ? Color.cyan : Color.white.opacity(0.2))
                            .frame(width: i == page ? 10 : 6, height: i == page ? 10 : 6)
                            .animation(.spring(response: 0.3), value: page)
                    }
                }
                .padding(.bottom, 12)

                // Navigation buttons
                HStack(spacing: 16) {
                    if page > 0 {
                        Button("Back") {
                            withAnimation { page -= 1 }
                        }
                        .font(.body.weight(.medium))
                        .foregroundStyle(.white.opacity(0.5))
                        .accessibilityLabel("Go back")
                    }

                    Spacer()

                    if page < pageCount - 1 {
                        Button {
                            withAnimation { page += 1 }
                        } label: {
                            HStack(spacing: 6) {
                                Text("Next")
                                    .font(.body.weight(.semibold))
                                Image(systemName: "arrow.right")
                                    .font(.caption.weight(.bold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 28)
                            .padding(.vertical, 14)
                            .background(
                                Capsule().fill(Color.cyan)
                            )
                        }
                        .accessibilityLabel("Next page")
                    } else {
                        Button {
                            engine.completeOnboarding()
                        } label: {
                            HStack(spacing: 6) {
                                Text("Get Started")
                                    .font(.body.weight(.bold))
                                Image(systemName: "arrow.right.circle.fill")
                                    .font(.body)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 28)
                            .padding(.vertical, 14)
                            .background(
                                Capsule().fill(
                                    LinearGradient(
                                        colors: [.cyan, .blue],
                                        startPoint: .leading, endPoint: .trailing
                                    )
                                )
                            )
                        }
                        .accessibilityLabel("Get started with Eyesight")
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 32)
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Pages

    private var welcomePage: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "eye.fill")
                .font(.system(size: 72))
                .foregroundStyle(
                    LinearGradient(colors: [.cyan, .blue], startPoint: .top, endPoint: .bottom)
                )
                .shadow(color: .cyan.opacity(0.3), radius: 20)
                .accessibilityHidden(true)

            Text("Eyesight")
                .font(.system(size: 38, weight: .bold, design: .rounded))
                .foregroundStyle(.white)

            Text("Your intelligent mobility companion.\nSee the world through sound and touch.")
                .font(.body)
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Spacer()

            // Features
            VStack(spacing: 12) {
                featureRow(icon: "shield.checkered", title: "Collision Guard", desc: "LiDAR checks your path 20 times a second")
                featureRow(icon: "eye.circle.fill", title: "Knows What It Sees", desc: "People, vehicles, objects — with real distances")
                featureRow(icon: "clock.fill", title: "Clock-Face Callouts", desc: "\"Person, 12 o'clock, 8 feet\"")
                featureRow(icon: "scope", title: "Find Mode", desc: "Say \"find the door\" — it guides your hand to it")
                featureRow(icon: "hand.point.up.braille.fill", title: "Haptic Feedback", desc: "Feel obstacles through vibration")
                featureRow(icon: "lock.shield.fill", title: "100% On-Device", desc: "Private. No cloud. No internet needed.")
            }
            .padding(.horizontal, 24)

            Spacer()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Welcome to Eyesight. A collision guard that checks your path twenty times a second, recognizes people, vehicles and objects with real distances, calls them out clock-face style, finds things on request, and runs entirely on your device.")
    }

    private var modePage: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 56))
                .foregroundStyle(.cyan)
                .accessibilityHidden(true)

            Text("Choose Your Mode")
                .font(.title.bold())
                .foregroundStyle(.white)

            Text("How much information do you want?")
                .font(.body)
                .foregroundStyle(.white.opacity(0.5))

            VStack(spacing: 12) {
                ForEach(GuidanceMode.allCases, id: \.self) { mode in
                    modeButton(mode)
                }
            }
            .padding(.horizontal, 24)

            Spacer()
        }
    }

    private var hapticPage: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "hand.point.up.braille.fill")
                .font(.system(size: 56))
                .foregroundStyle(.cyan)
                .accessibilityHidden(true)

            Text("Haptic Intensity")
                .font(.title.bold())
                .foregroundStyle(.white)

            Text("Adjust how strong the vibrations feel")
                .font(.body)
                .foregroundStyle(.white.opacity(0.5))

            VStack(spacing: 16) {
                HStack {
                    Image(systemName: "hand.raised")
                        .foregroundStyle(.white.opacity(0.4))
                    Slider(value: $engine.hapticsManager.intensityMultiplier, in: 0.5...2.0, step: 0.1)
                        .tint(.cyan)
                        .accessibilityLabel("Haptic intensity")
                        .accessibilityValue("\(Int(engine.hapticsManager.intensityMultiplier * 100))%")
                    Image(systemName: "hand.point.up.braille.fill")
                        .foregroundStyle(.cyan)
                }
                .padding(.horizontal, 32)

                Button("Test Haptics") {
                    engine.hapticsManager.playHazardPattern(.obstacle)
                }
                .font(.body.weight(.medium))
                .foregroundStyle(.cyan)
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                .background(Capsule().strokeBorder(.cyan.opacity(0.3), lineWidth: 1))
                .accessibilityLabel("Test haptic feedback at current intensity")
            }

            Spacer()
        }
    }

    private var readyPage: some View {
        VStack(spacing: 24) {
            Spacer()

            ZStack {
                Circle()
                    .fill(.cyan.opacity(0.1))
                    .frame(width: 120, height: 120)

                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(.green)
            }
            .accessibilityHidden(true)

            Text("You're All Set")
                .font(.title.bold())
                .foregroundStyle(.white)

            Text("Eyesight is ready to be your eyes.\nTap Get Started to begin.")
                .font(.body)
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)

            VStack(spacing: 8) {
                Text("Tips:")
                    .font(.subheadline.bold())
                    .foregroundStyle(.cyan)
                Text("• Tap the big button to start scanning")
                Text("• Hold to scan for a directional sweep")
                Text("• Ask questions with the mic button")
                Text("• Change modes anytime with the toggle")
            }
            .font(.footnote)
            .foregroundStyle(.white.opacity(0.5))
            .multilineTextAlignment(.center)

            Spacer()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("You're all set. Eyesight is ready. Tap Get Started to begin.")
    }

    // MARK: - Helpers

    private func featureRow(icon: String, title: String, desc: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.cyan)
                .frame(width: 36, height: 36)
                .background(Circle().fill(.cyan.opacity(0.1)))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text(desc)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.4))
            }

            Spacer()
        }
    }

    private func modeButton(_ mode: GuidanceMode) -> some View {
        let selected = engine.guidanceMode == mode
        return Button {
            withAnimation(.spring(response: 0.3)) {
                engine.guidanceMode = mode
            }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: mode.sfSymbol)
                    .font(.title3)
                    .foregroundStyle(selected ? .cyan : .white.opacity(0.4))
                    .frame(width: 36)

                VStack(alignment: .leading, spacing: 2) {
                    Text(mode.rawValue)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(mode.description)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.4))
                }

                Spacer()

                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.cyan)
                }
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(selected ? Color.cyan.opacity(0.1) : Color.white.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(selected ? Color.cyan.opacity(0.3) : Color.white.opacity(0.06), lineWidth: 1)
                    )
            )
        }
        .accessibilityLabel("\(mode.rawValue) mode. \(mode.description)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
