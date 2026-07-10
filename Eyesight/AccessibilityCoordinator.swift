//
//  AccessibilityCoordinator.swift
//  Eyesight
//
//  Centralized VoiceOver and accessibility management.
//  Posts priority-ordered accessibility announcements, provides
//  custom rotor actions, and respects system accessibility settings.
//

import UIKit
import SwiftUI
import Combine

@MainActor
final class AccessibilityCoordinator: ObservableObject {

    // MARK: - System Settings

    @Published private(set) var isVoiceOverRunning: Bool = UIAccessibility.isVoiceOverRunning
    @Published private(set) var reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled
    @Published private(set) var reduceTransparency: Bool = UIAccessibility.isReduceTransparencyEnabled
    @Published private(set) var differentiateWithoutColor: Bool = UIAccessibility.shouldDifferentiateWithoutColor
    @Published private(set) var isBoldTextEnabled: Bool = UIAccessibility.isBoldTextEnabled

    // MARK: - Announcement Queue

    enum AnnouncementPriority: Int, Comparable {
        case danger = 100
        case navigation = 80
        case hazard = 70
        case information = 40
        case ambient = 20

        static func < (lhs: AnnouncementPriority, rhs: AnnouncementPriority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    private struct QueuedAnnouncement {
        let message: String
        let priority: AnnouncementPriority
        let timestamp: Date
    }

    private var announcementQueue: [QueuedAnnouncement] = []
    private var lastAnnouncement: Date = .distantPast
    private let minAnnouncementInterval: TimeInterval = 1.5
    private var drainTask: Task<Void, Never>?

    // MARK: - Init

    init() {
        observeSystemSettings()
        startDraining()
    }

    deinit {
        drainTask?.cancel()
    }

    // MARK: - Observe System Settings

    private func observeSystemSettings() {
        NotificationCenter.default.addObserver(
            forName: UIAccessibility.voiceOverStatusDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isVoiceOverRunning = UIAccessibility.isVoiceOverRunning
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceMotionStatusDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reduceMotion = UIAccessibility.isReduceMotionEnabled
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reduceTransparency = UIAccessibility.isReduceTransparencyEnabled
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIAccessibility.boldTextStatusDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isBoldTextEnabled = UIAccessibility.isBoldTextEnabled
            }
        }
    }

    // MARK: - Post Announcement

    /// Queue a VoiceOver announcement with priority
    func announce(_ message: String, priority: AnnouncementPriority) {
        guard isVoiceOverRunning else { return }

        let announcement = QueuedAnnouncement(
            message: message,
            priority: priority,
            timestamp: Date()
        )

        // Danger announcements skip the queue
        if priority == .danger {
            postNow(message)
            return
        }

        // Remove lower-priority queued items if we're adding a higher-priority one
        announcementQueue.removeAll { $0.priority < priority }
        announcementQueue.append(announcement)
        announcementQueue.sort { $0.priority > $1.priority }

        // Cap queue
        if announcementQueue.count > 5 {
            announcementQueue = Array(announcementQueue.prefix(5))
        }
    }

    /// Post a screen change announcement for VoiceOver
    func announceScreenChange(_ message: String) {
        guard isVoiceOverRunning else { return }
        UIAccessibility.post(notification: .screenChanged, argument: message)
    }

    /// Post a layout change announcement
    func announceLayoutChange(_ element: Any? = nil) {
        guard isVoiceOverRunning else { return }
        UIAccessibility.post(notification: .layoutChanged, argument: element)
    }

    // MARK: - Drain Queue

    private func startDraining() {
        drainTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self else { break }

                let now = Date()
                if !self.announcementQueue.isEmpty && now.timeIntervalSince(self.lastAnnouncement) >= self.minAnnouncementInterval {
                    let next = self.announcementQueue.removeFirst()
                    self.postNow(next.message)
                }

                try? await Task.sleep(for: .seconds(0.5))
            }
        }
    }

    private func postNow(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
        lastAnnouncement = Date()
    }

    // MARK: - Helpers

    /// Whether animations should be shown
    var shouldAnimate: Bool {
        !reduceMotion
    }

    /// Background material opacity (respects reduce transparency)
    var materialOpacity: Double {
        reduceTransparency ? 1.0 : 0.85
    }

    /// Preferred animation duration
    var animationDuration: Double {
        reduceMotion ? 0 : 0.3
    }
}

// MARK: - Custom Rotor Support

extension AccessibilityCoordinator {

    /// Create rotor actions for the main view
    func makeRotorActions(
        scanAction: @escaping () -> Void,
        nextHazardAction: @escaping () -> Void,
        changeModeAction: @escaping () -> Void
    ) -> [UIAccessibilityCustomRotor] {
        let scanRotor = UIAccessibilityCustomRotor(name: "Scan Environment") { _ in
            scanAction()
            return nil
        }

        let hazardRotor = UIAccessibilityCustomRotor(name: "Next Hazard") { _ in
            nextHazardAction()
            return nil
        }

        let modeRotor = UIAccessibilityCustomRotor(name: "Change Mode") { _ in
            changeModeAction()
            return nil
        }

        return [scanRotor, hazardRotor, modeRotor]
    }
}
