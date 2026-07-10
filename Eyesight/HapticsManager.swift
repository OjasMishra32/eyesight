//
//  HapticsManager.swift
//  Eyesight
//
//  Distance-proportional feedback with distinct patterns for each hazard type.
//  Haptics + proximity audio clicks + path alignment encoding.
//  Supports intensity calibration.
//

import AudioToolbox
import Combine
import CoreHaptics
import UIKit

@MainActor
final class HapticsManager: ObservableObject {

    @Published var isEnabled: Bool = true
    @Published var audioClicksEnabled: Bool = true
    @Published var intensityMultiplier: Float = 1.0  // 0.5 – 2.0 calibration
    @Published var isUserMoving: Bool = false  // Motion-aware: suppress pulse when standing still

    private var engine: CHHapticEngine?
    private var supportsHaptics: Bool = false
    private let impactLight = UIImpactFeedbackGenerator(style: .light)
    private let impactMedium = UIImpactFeedbackGenerator(style: .medium)
    private let impactHeavy = UIImpactFeedbackGenerator(style: .heavy)
    private let notificationGenerator = UINotificationFeedbackGenerator()

    private var currentHazard: HazardLevel = .safe
    private var currentDistance: Float = .infinity
    private var pulseTask: Task<Void, Never>?

    init() {
        supportsHaptics = CHHapticEngine.capabilitiesForHardware().supportsHaptics
        if supportsHaptics { setupEngine() }
        impactLight.prepare()
        impactMedium.prepare()
        impactHeavy.prepare()
        notificationGenerator.prepare()
    }

    // MARK: - Public

    func updateHazard(_ hazard: HazardLevel) {
        guard isEnabled else { stop(); return }
        guard hazard != currentHazard else { return }
        currentHazard = hazard
        restartPulse()
    }

    func updateDistance(_ meters: Float) {
        guard isEnabled else { return }
        currentDistance = meters
    }

    /// Play a distinct haptic pattern for a specific hazard type
    func playHazardPattern(_ type: HazardType) {
        guard isEnabled else { return }

        switch type {
        case .obstacle:
            // Sharp double transient
            fireOnePulse(intensity: 0.9 * intensityMultiplier)
            Task {
                try? await Task.sleep(for: .seconds(0.08))
                fireOnePulse(intensity: 0.9 * intensityMultiplier)
            }

        case .stairs, .stairsDown:
            // Ascending/descending 3-tap pattern
            playStairPattern(goingDown: type == .stairsDown)

        case .curb:
            // Medium buzz + tap
            notificationGenerator.notificationOccurred(.warning)
            Task {
                try? await Task.sleep(for: .seconds(0.15))
                fireOnePulse(intensity: 0.7 * intensityMultiplier)
            }

        case .dropOff:
            // Continuous strong buzz — DANGER
            playDropOffPattern()

        case .movingHazard:
            // Rhythmic double-tap
            playMovingHazardPattern()

        case .headLevel:
            // Two light taps then one strong — "up high" cue
            Task {
                fireOnePulse(intensity: 0.35 * intensityMultiplier)
                try? await Task.sleep(for: .seconds(0.09))
                fireOnePulse(intensity: 0.35 * intensityMultiplier)
                try? await Task.sleep(for: .seconds(0.09))
                fireOnePulse(intensity: 1.0 * intensityMultiplier)
            }
        }
    }

    /// Nudge haptic for path alignment (left/right correction)
    func playAlignmentNudge(direction: Direction) {
        guard isEnabled else { return }

        switch direction {
        case .farLeft, .left:
            // Gentle tap suggesting "go left"
            fireOnePulse(intensity: 0.3 * intensityMultiplier)
        case .farRight, .right:
            // Gentle tap suggesting "go right"
            fireOnePulse(intensity: 0.3 * intensityMultiplier)
        case .center:
            break // already aligned
        }
    }

    func stop() {
        pulseTask?.cancel()
        pulseTask = nil
        currentHazard = .safe
    }

    // MARK: - Engine Setup

    private func setupEngine() {
        do {
            engine = try CHHapticEngine()
            engine?.isAutoShutdownEnabled = true
            engine?.resetHandler = { [weak self] in
                try? self?.engine?.start()
            }
            engine?.stoppedHandler = { reason in
                print("[Haptics] Engine stopped: \(reason.rawValue)")
            }
            try engine?.start()
        } catch {
            supportsHaptics = false
        }
    }

    // MARK: - Proximity Pulse Loop

    private func restartPulse() {
        pulseTask?.cancel()
        guard currentHazard != .safe else { return }

        pulseTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self else { break }
                guard self.currentHazard != .safe else { break }

                let dist = self.currentDistance
                let mult = self.intensityMultiplier
                let moving = self.isUserMoving
                let intensity: Float
                let interval: TimeInterval

                // SMART HAPTICS
                // When STANDING STILL: Only pulse for very close objects (< 1.5m / 5ft)
                // When MOVING: Full distance-based pulsing
                // This prevents annoying constant beeping near walls/furniture

                if !moving && dist > 1.5 {
                    // User is stationary and obstacle is not very close → suppress
                    intensity = 0.0
                    interval = 1.0
                } else if dist < 1.0 {
                    // Very close (< 3 ft) — always pulse
                    let urgency = min(1.0, max(0.0, (1.0 - dist) / 1.0))
                    intensity = (0.6 + Float(urgency) * 0.3) * mult
                    interval = 0.25 + (1.0 - Double(urgency)) * 0.2
                } else if dist < 3.0 {
                    // Warning (3 - 10 ft) — gentle, only when moving
                    let urgency = min(1.0, max(0.0, (3.0 - dist) / 2.0))
                    intensity = (0.25 + Float(urgency) * 0.2) * mult
                    interval = 0.6 + (1.0 - Double(urgency)) * 0.4
                } else if dist < 6.0 {
                    // Background — very subtle, only when moving
                    let urgency = min(1.0, max(0.0, (6.0 - dist) / 3.0))
                    intensity = (0.1 + Float(urgency) * 0.1) * mult
                    interval = 0.8 + (1.0 - Double(urgency)) * 0.5
                } else {
                    intensity = 0.0
                    interval = 1.5
                }

                let clampedIntensity = min(1.0, intensity)
                if clampedIntensity > 0 {
                    self.fireOnePulse(intensity: clampedIntensity)
                    // Only audio clicks when moving AND obstacle is close
                    if self.audioClicksEnabled && moving && dist < 3.0 {
                        self.playProximityClick(intensity: clampedIntensity)
                    }
                }

                try? await Task.sleep(for: .seconds(max(0.1, interval)))
            }
        }
    }

    // MARK: - Hazard-Specific Patterns

    private func playStairPattern(goingDown: Bool) {
        Task {
            let intensities: [Float] = goingDown ? [0.8, 0.5, 0.3] : [0.3, 0.5, 0.8]
            for intensity in intensities {
                fireOnePulse(intensity: intensity * intensityMultiplier)
                try? await Task.sleep(for: .seconds(0.12))
            }
        }
    }

    private func playDropOffPattern() {
        Task {
            for _ in 0..<5 {
                fireOnePulse(intensity: 1.0 * intensityMultiplier)
                if audioClicksEnabled { AudioServicesPlaySystemSound(1057) }
                try? await Task.sleep(for: .seconds(0.06))
            }
        }
    }

    private func playMovingHazardPattern() {
        Task {
            for _ in 0..<3 {
                fireOnePulse(intensity: 0.6 * intensityMultiplier)
                try? await Task.sleep(for: .seconds(0.08))
                fireOnePulse(intensity: 0.8 * intensityMultiplier)
                try? await Task.sleep(for: .seconds(0.25))
            }
        }
    }

    // MARK: - Core Haptic Pulse

    private func fireOnePulse(intensity: Float) {
        guard isEnabled else { return }
        let clampedIntensity = min(1.0, max(0.0, intensity))

        if supportsHaptics, let engine = engine {
            do {
                let sharpness = CHHapticEventParameter(
                    parameterID: .hapticSharpness,
                    value: min(1.0, clampedIntensity * 0.8)
                )
                let intensityParam = CHHapticEventParameter(
                    parameterID: .hapticIntensity,
                    value: clampedIntensity
                )
                let event = CHHapticEvent(
                    eventType: .hapticTransient,
                    parameters: [intensityParam, sharpness],
                    relativeTime: 0
                )
                let pattern = try CHHapticPattern(events: [event], parameters: [])
                let player = try engine.makePlayer(with: pattern)
                try player.start(atTime: CHHapticTimeImmediate)
            } catch {
                fallbackImpact(intensity: clampedIntensity)
            }
        } else {
            fallbackImpact(intensity: clampedIntensity)
        }
    }

    private func fallbackImpact(intensity: Float) {
        if intensity > 0.7 {
            impactHeavy.impactOccurred(intensity: CGFloat(intensity))
        } else if intensity > 0.4 {
            impactMedium.impactOccurred(intensity: CGFloat(intensity))
        } else {
            impactLight.impactOccurred(intensity: CGFloat(intensity))
        }
    }

    private func playProximityClick(intensity: Float) {
        if intensity > 0.7 {
            AudioServicesPlaySystemSound(1057)  // Tock
        } else {
            AudioServicesPlaySystemSound(1104)  // Tick
        }
    }
}
