//
//  ContentView.swift
//  Eyesight
//
//  Premium, production-quality UI. Camera feed dominates.
//  Glassmorphism HUD with smooth animations, beautiful typography,
//  and polished micro-interactions. Every pixel intentional.
//

import SwiftUI
import CoreLocation

struct ContentView: View {

    @EnvironmentObject var engine: EyesightEngine
    @State private var showSettings = false
    @State private var showVoiceAlert = false
    @State private var pulseAnimation = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    // Premium color palette
    private let accentCyan = Color(red: 0.2, green: 0.85, blue: 1.0)
    private let accentBlue = Color(red: 0.25, green: 0.5, blue: 1.0)
    private let glassWhite = Color.white.opacity(0.08)
    private let glassBorder = Color.white.opacity(0.12)

    var body: some View {
        ZStack {
            // Layer 0: Camera feed (full screen)
            CameraPreview(
                session: engine.arSession,
                direction: engine.direction,
                hazardLevel: engine.hazardLevel,
                distanceMeters: engine.nearestMeters
            )
            .edgesIgnoringSafeArea(.all)
                .accessibilityHidden(true)

            // Cinematic vignette
            RadialGradient(
                colors: [.clear, .black.opacity(0.45)],
                center: .center,
                startRadius: 200,
                endRadius: 550
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            // Layer 1: CV overlay (when active)
            if engine.isRunning && engine.arOverlayEnabled {
                CVOverlayView(
                    objects: engine.sceneObjects,
                    direction: engine.direction,
                    hazardLevel: engine.hazardLevel,
                    nearestFeet: DistanceThreshold.feet(from: engine.nearestMeters),
                    isActive: engine.isRunning,
                    walkableWidth: engine.walkableWidth,
                    stairsDetected: engine.stairsDetected,
                    dropOffDetected: engine.dropOffDetected,
                    trackingState: engine.trackingState
                )
                .ignoresSafeArea()
            }

            // Layer 1.5: Permanent Bottom-Left Object Stream
            if engine.isRunning {
                VStack(alignment: .leading) {
                    Spacer()
                    activityLog
                        .frame(width: 170)
                        .padding(.leading, 16)
                        .padding(.bottom, 130) // Position above bottom controls
                }
            }

            // Layer 2: Premium HUD
            VStack(spacing: 0) {

                // Top bar: status + controls
                topBar
                    .padding(.horizontal, 20)
                    .padding(.top, 8)

                // Compass heading inline
                if engine.isRunning {
                    HStack {
                        CompassHeadingView(
                            heading: engine.locationManager.heading?.trueHeading ?? 0,
                            direction: engine.direction
                        )
                        Spacer()
                        // Safety score (compact, top-right)
                        SafetyScoreView(
                            hazardLevel: engine.hazardLevel,
                            nearestFeet: DistanceThreshold.feet(from: engine.nearestMeters)
                        )
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 6)
                }

                Spacer()

                // Center: Direction Arrow + Distance (FIXED SIZE)
                if engine.isRunning {
                    VStack(spacing: 12) {
                        directionArrow
                        centerReadout
                    }
                    .frame(width: 220, height: 250) // STRICT FIXED DIMENSIONS prevents all center jitter
                    .padding(.horizontal, 16)
                }

                Spacer()

                // Session stats bar
                if engine.isRunning {
                    SessionStatsBar(
                        objectCount: engine.sceneObjects.count,
                        personCount: engine.visionAnalyzer.personCount,
                        roomType: engine.sceneContext.roomType.rawValue,
                        isRunning: engine.isRunning
                    )
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                }

                // Emergency banner
                if engine.sceneContext.emergencyTriggered {
                    emergencyBanner
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }

                // Voice feedback
                if engine.voiceAssistant.isListening || !engine.voiceAssistant.lastResponse.isEmpty {
                    voiceChip
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }

                // Bottom controls
                bottomControls
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            withAnimation(.easeInOut(duration: 2.0).repeatForever(autoreverses: true)) {
                pulseAnimation = true
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environmentObject(engine)
        }
        .onReceive(engine.speechManager.$needsVoiceDownload) { needsDownload in
            if needsDownload {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    showVoiceAlert = true
                }
            }
        }
        .alert("High-Quality Voice Recommended", isPresented: $showVoiceAlert) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("Later", role: .cancel) { }
        } message: {
            Text("Eyesight sounds far more natural with a Premium or Enhanced voice. Download one free in Settings > Accessibility > Spoken Content > Voices, then pick it in Eyesight's settings.")
        }
    }

    // MARK: - Top Bar (Glassmorphism)

    private var topBar: some View {
        HStack(spacing: 10) {
            // Status pill with live indicator
            HStack(spacing: 7) {
                Circle()
                    .fill(engine.isRunning ? Color.green : Color.gray.opacity(0.4))
                    .frame(width: 7, height: 7)
                    .shadow(color: engine.isRunning ? .green.opacity(0.6) : .clear, radius: 4)
                    .scaleEffect(engine.isRunning && pulseAnimation ? 1.2 : 1.0)

                Text(engine.isRunning ? engine.statusText : "Ready")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(Capsule().stroke(glassBorder, lineWidth: 0.5))
            )
            .accessibilityLabel(engine.isRunning ? engine.statusText : "Eyesight ready")

            if engine.isRunning {
                Text("LENS: " + engine.activeLens)
                    .font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundStyle(accentCyan)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(.ultraThinMaterial)
                            .overlay(Capsule().stroke(accentCyan.opacity(0.4), lineWidth: 0.5))
                    )
            }

            Spacer()

            // Mode selector
            if engine.isRunning {
                Menu {
                    ForEach(GuidanceMode.allCases, id: \.self) { mode in
                        Button {
                            engine.guidanceMode = mode
                            engine.guidanceEngine.announceMode()
                            engine.savePreferences()
                        } label: {
                            Label(mode.rawValue, systemImage: mode.sfSymbol)
                        }
                    }
                } label: {
                    Image(systemName: engine.guidanceMode.sfSymbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 32, height: 32)
                        .background(
                            Circle()
                                .fill(.ultraThinMaterial)
                                .overlay(Circle().stroke(glassBorder, lineWidth: 0.5))
                        )
                }
                .accessibilityLabel("Mode: \(engine.guidanceMode.rawValue)")
            }

            // Settings
            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(width: 32, height: 32)
                    .background(
                        Circle()
                            .fill(.ultraThinMaterial)
                            .overlay(Circle().stroke(glassBorder, lineWidth: 0.5))
                    )
            }
            .accessibilityLabel("Settings")
        }
    }

    // MARK: - Center Readout (Premium)

    private var centerReadout: some View {
        let meters = engine.nearestMeters
        let feet = DistanceThreshold.feet(from: meters)
        let hasDist = meters < Float.infinity && meters > 0 && feet < 100
        let hazard = engine.hazardLevel

        return VStack(spacing: 6) {
            // Distance number — big, bold, glowing, MONOSPACED
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(hasDist ? String(format: "%.0f", feet) : "—")
                    .font(.system(size: 64, weight: .black, design: .rounded))
                    .monospacedDigit() // CRITICAL: Prevents horizontal jitter when numbers change
                    .foregroundStyle(hasDist ? hazard.color : .white.opacity(0.12))
                    .shadow(color: hasDist ? hazard.color.opacity(0.4) : .clear, radius: 12)
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hasDist ? Int(feet) : -1)

                Text("ft")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.2))
                    .offset(y: -4)
            }

            // Direction + hazard badges
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: engine.direction.sfSymbol)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(accentCyan)
                        .rotationEffect(.degrees(engine.direction.arrowRotation))
                        .animation(.spring(response: 0.3), value: engine.direction)

                    Text(engine.direction.label)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.5))
                }

                if engine.dropOffDetected {
                    hazardBadge("DROP-OFF", .red)
                } else if engine.stairsDetected {
                    hazardBadge("STAIRS", .yellow)
                }
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 24)
        .background(
            RoundedRectangle(cornerRadius: 20)
                .fill(.ultraThinMaterial.opacity(reduceTransparency ? 1 : 0.6))
                .overlay(
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(
                            hazard == .danger ? Color.red.opacity(0.4) :
                            hazard == .warn ? Color.orange.opacity(0.3) :
                            glassBorder,
                            lineWidth: hazard != .safe ? 1.5 : 0.5
                        )
                )
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(hasDist
            ? "\(Int(feet)) feet, \(engine.direction.label). \(hazard.label)"
            : "Scanning")
    }

    private func hazardBadge(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .black, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(color.opacity(0.85))
                    .shadow(color: color.opacity(0.5), radius: 6)
            )
    }

    // MARK: - Direction Arrow (Premium)

    private var directionArrow: some View {
        let color: Color = engine.hazardLevel == .danger ? .red
            : engine.hazardLevel == .warn ? .orange : accentCyan

        return ZStack {
            // Outer glow ring
            Circle()
                .stroke(color.opacity(0.15), lineWidth: 2)
                .frame(width: 70, height: 70)
                .scaleEffect(pulseAnimation ? 1.1 : 1.0)

            // Arrow
            Image(systemName: "chevron.up")
                .font(.system(size: 32, weight: .black))
                .foregroundStyle(color)
                .rotationEffect(.degrees(engine.direction.arrowRotation))
                .animation(.spring(response: 0.35, dampingFraction: 0.7), value: engine.direction)
                .shadow(color: color.opacity(0.5), radius: 10)
        }
        .accessibilityLabel("Walk \(engine.direction.label)")
    }

    // MARK: - Activity Log (Glassmorphism Card)

    private var activityLog: some View {
        VStack(alignment: .leading, spacing: 3) {
            // Header
            HStack(spacing: 5) {
                Image(systemName: "eye.circle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(accentCyan.opacity(0.7))
                Text("LIVE DETECTION")
                    .font(.system(size: 8, weight: .heavy, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.35))
                    .tracking(1.2)

                Spacer()

                Text("\(engine.sceneObjects.count)")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(accentCyan.opacity(0.5))
            }

            Divider().overlay(glassBorder)

            // Object list (persistent stream of everything detected)
            ForEach(engine.sceneObjects.prefix(12)) { obj in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(logColor(obj))
                        .frame(width: 3, height: 12)

                    Text(obj.label)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)

                    Spacer()

                    if let ft = obj.estimatedFeet {
                        Text("\(Int(ft))ft")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.35))
                    }

                    Text(obj.clock.spoken)
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.2))
                }
            }

            // Room + Light context
            HStack(spacing: 5) {
                Image(systemName: engine.sceneContext.roomType.icon)
                    .font(.system(size: 8))
                    .foregroundStyle(accentCyan.opacity(0.4))
                Text(engine.sceneContext.roomType.rawValue)
                    .font(.system(size: 8, weight: .semibold, design: .monospaced))
                    .foregroundStyle(accentCyan.opacity(0.4))
                Text("·")
                    .foregroundStyle(.white.opacity(0.15))
                Text(engine.sceneContext.lightLevel.rawValue)
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.25))
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 180, alignment: .top) // Taller for more objects
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(glassBorder, lineWidth: 0.5))
        )
        .accessibilityHidden(true)
    }

    private func logColor(_ obj: SceneObject) -> Color {
        if obj.hazardType != nil { return .red }
        switch obj.category {
        case .person: return .orange
        case .hazard: return .red
        case .text: return .purple
        case .scene: return accentCyan
        case .generic: return .gray
        }
    }

    // MARK: - Voice Chip (Premium)

    private var voiceChip: some View {
        Group {
            if engine.voiceAssistant.isListening {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(accentCyan)
                        .symbolEffect(.variableColor.iterative)
                    Text(engine.voiceAssistant.transcript.isEmpty
                         ? "Listening…"
                         : engine.voiceAssistant.transcript)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .overlay(Capsule().stroke(accentCyan.opacity(0.3), lineWidth: 1))
                )
                .accessibilityLabel(engine.voiceAssistant.transcript.isEmpty
                    ? "Listening" : engine.voiceAssistant.transcript)
            } else if !engine.voiceAssistant.lastResponse.isEmpty {
                Text(engine.voiceAssistant.lastResponse)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(.ultraThinMaterial)
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(glassBorder, lineWidth: 0.5))
                    )
                    .accessibilityLabel("Response: \(engine.voiceAssistant.lastResponse)")
            }
        }
    }

    // MARK: - Emergency Banner (Urgent)

    private var emergencyBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.white)
                .font(.system(size: 14, weight: .bold))
            Text("Emergency — Shake again for location")
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(.red.opacity(0.85))
                .shadow(color: .red.opacity(0.5), radius: 10)
        )
        .accessibilityLabel("Emergency mode. Shake again to hear your location.")
    }

    // MARK: - Bottom Controls (Premium Glass)

    private var bottomControls: some View {
        HStack(spacing: 12) {

            // Start / Stop — hero button
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) {
                    engine.isRunning ? engine.stop() : engine.start()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: engine.isRunning ? "stop.fill" : "eye.fill")
                        .font(.system(size: 16, weight: .bold))
                    Text(engine.isRunning ? "Stop" : "Start")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(
                    RoundedRectangle(cornerRadius: 16)
                        .fill(
                            engine.isRunning
                                ? LinearGradient(colors: [.red.opacity(0.8), .red.opacity(0.6)], startPoint: .top, endPoint: .bottom)
                                : LinearGradient(colors: [accentBlue, accentCyan.opacity(0.8)], startPoint: .leading, endPoint: .trailing)
                        )
                        .shadow(
                            color: engine.isRunning ? .red.opacity(0.3) : accentBlue.opacity(0.4),
                            radius: 12, y: 4
                        )
                )
            }
            .accessibilityLabel(engine.isRunning ? "Stop" : "Start")

            if engine.isRunning {
                // Scan
                glassActionBtn(
                    icon: engine.guidanceEngine.isScanning ? "viewfinder.circle.fill" : "viewfinder.circle",
                    active: engine.guidanceEngine.isScanning,
                    label: "Scan"
                ) {
                    engine.guidanceEngine.isScanning
                        ? engine.stopHoldToScan()
                        : engine.startHoldToScan()
                }

                // Mic
                if engine.voiceAssistant.isAuthorized {
                    glassActionBtn(
                        icon: engine.voiceAssistant.isListening ? "mic.fill" : "mic",
                        active: engine.voiceAssistant.isListening,
                        label: "Ask"
                    ) {
                        engine.voiceAssistant.isListening
                            ? engine.voiceAssistant.stopListening()
                            : engine.voiceAssistant.startListening()
                    }
                }
            }
        }
    }

    private func glassActionBtn(icon: String, active: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(active ? accentCyan : .white.opacity(0.7))
                .frame(width: 52, height: 52)
                .background(
                    Group {
                        if active {
                            RoundedRectangle(cornerRadius: 16)
                                .fill(accentCyan.opacity(0.15))
                        } else {
                            RoundedRectangle(cornerRadius: 16)
                                .fill(.black.opacity(0.3))
                        }
                    }
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(active ? accentCyan.opacity(0.4) : glassBorder, lineWidth: active ? 1.5 : 0.5)
                )
                .shadow(color: active ? accentCyan.opacity(0.2) : .clear, radius: 8)
        }
        .accessibilityLabel(label)
    }
}
