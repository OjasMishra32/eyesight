//
//  Models.swift
//  Eyesight
//
//  Core data types for the Eyesight engine.
//  Expanded: 5-way Direction, GuidanceMode, HazardType, WorldObject, TrackingState.
//

import SwiftUI
import simd

// MARK: - Direction (5-way)

enum Direction: String, Sendable, CaseIterable {
    case farLeft, left, center, right, farRight

    var label: String {
        switch self {
        case .farLeft:  return "Turn left"
        case .left:     return "Slight left"
        case .center:   return "Straight ahead"
        case .right:    return "Slight right"
        case .farRight: return "Turn right"
        }
    }

    var sfSymbol: String {
        switch self {
        case .farLeft:  return "arrow.left"
        case .left:     return "arrow.up.left"
        case .center:   return "arrow.up"
        case .right:    return "arrow.up.right"
        case .farRight: return "arrow.right"
        }
    }

    var arrowRotation: Double {
        switch self {
        case .farLeft:  return -90
        case .left:     return -45
        case .center:   return 0
        case .right:    return 45
        case .farRight: return 90
        }
    }

    var spokenDirection: String {
        switch self {
        case .farLeft:  return "on your left"
        case .left:     return "slightly left"
        case .center:   return "ahead"
        case .right:    return "slightly right"
        case .farRight: return "on your right"
        }
    }

    var walkCommand: String {
        switch self {
        case .farLeft:  return "Turn left"
        case .left:     return "Bear left"
        case .center:   return "Go straight"
        case .right:    return "Bear right"
        case .farRight: return "Turn right"
        }
    }

    /// Convert from a right-dot value (-1..1) to a Direction
    nonisolated static func from(rightDot: Float, forwardDot: Float) -> Direction {
        guard forwardDot > -0.2 else { return .center }
        if rightDot < -0.6 { return .farLeft }
        if rightDot < -0.2 { return .left }
        if rightDot > 0.6  { return .farRight }
        if rightDot > 0.2  { return .right }
        return .center
    }

    /// Convert from bounding box center X (0..1) to Direction
    nonisolated static func from(boxCenterX: CGFloat) -> Direction {
        if boxCenterX < 0.15 { return .farLeft }
        if boxCenterX < 0.35 { return .left }
        if boxCenterX > 0.85 { return .farRight }
        if boxCenterX > 0.65 { return .right }
        return .center
    }

    /// Opposite direction for evasion
    var opposite: Direction {
        switch self {
        case .farLeft: return .farRight
        case .left: return .right
        case .center: return .right // default evasion
        case .right: return .left
        case .farRight: return .farLeft
        }
    }
}

// MARK: - HazardLevel

enum HazardLevel: Int, Comparable, Sendable {
    case safe = 0
    case warn = 1
    case danger = 2

    static func < (lhs: HazardLevel, rhs: HazardLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var label: String {
        switch self {
        case .safe:   return "Clear"
        case .warn:   return "Caution"
        case .danger: return "Danger"
        }
    }

    var color: Color {
        switch self {
        case .safe:   return .green
        case .warn:   return .orange
        case .danger: return .red
        }
    }

    var hapticInterval: TimeInterval {
        switch self {
        case .danger: return 0.15
        case .warn:   return 0.4
        case .safe:   return 0
        }
    }

    var hapticIntensity: Float {
        switch self {
        case .danger: return 1.0
        case .warn:   return 0.6
        case .safe:   return 0.0
        }
    }
}

// MARK: - HazardType

enum HazardType: String, Sendable, CaseIterable {
    case obstacle      = "Obstacle"
    case stairs        = "Stairs"
    case stairsDown    = "Stairs Down"
    case curb          = "Curb"
    case dropOff       = "Drop-Off"
    case movingHazard  = "Moving Hazard"

    var priority: Int {
        switch self {
        case .dropOff:       return 100
        case .movingHazard:  return 90
        case .stairsDown:    return 85
        case .stairs:        return 80
        case .curb:          return 70
        case .obstacle:      return 50
        }
    }

    var sfSymbol: String {
        switch self {
        case .obstacle:     return "exclamationmark.triangle.fill"
        case .stairs:       return "stairs"
        case .stairsDown:   return "stairs"
        case .curb:         return "arrow.down.right.and.arrow.up.left"
        case .dropOff:      return "arrow.down.to.line"
        case .movingHazard: return "figure.walk.motion"
        }
    }

    var spokenWarning: String {
        switch self {
        case .obstacle:     return "Obstacle"
        case .stairs:       return "Stairs ahead"
        case .stairsDown:   return "Stairs going down"
        case .curb:         return "Curb"
        case .dropOff:      return "Drop-off. Stop."
        case .movingHazard: return "Moving object"
        }
    }

    var color: Color {
        switch self {
        case .obstacle:     return .orange
        case .stairs:       return .yellow
        case .stairsDown:   return .yellow
        case .curb:         return .orange
        case .dropOff:      return .red
        case .movingHazard: return .red
        }
    }
}

// MARK: - GuidanceMode

enum GuidanceMode: String, CaseIterable, Sendable {
    case minimal     = "Minimal"
    case standard    = "Standard"
    case exploratory = "Exploratory"

    var description: String {
        switch self {
        case .minimal:     return "Hazards & path only"
        case .standard:    return "Hazards & key objects"
        case .exploratory: return "Full scene description"
        }
    }

    var sfSymbol: String {
        switch self {
        case .minimal:     return "shield.fill"
        case .standard:    return "eye.fill"
        case .exploratory: return "binoculars.fill"
        }
    }

    /// Max announcements per 10-second window
    var announcementBudget: Int {
        switch self {
        case .minimal:     return 2
        case .standard:    return 4
        case .exploratory: return 8
        }
    }
}

// MARK: - TrackingState

enum TrackingState: Sendable {
    case normal
    case limited(reason: String)
    case notAvailable

    var isReliable: Bool {
        if case .normal = self { return true }
        return false
    }

    var statusMessage: String {
        switch self {
        case .normal:             return "Tracking stable"
        case .limited(let reason): return "Limited: \(reason)"
        case .notAvailable:       return "Tracking unavailable"
        }
    }

    var sfSymbol: String {
        switch self {
        case .normal:        return "checkmark.circle.fill"
        case .limited:       return "exclamationmark.triangle.fill"
        case .notAvailable:  return "xmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .normal:        return .green
        case .limited:       return .orange
        case .notAvailable:  return .red
        }
    }
}

// MARK: - WorldObject (tracked across frames)

struct WorldObject: Identifiable, Sendable {
    let id: UUID
    let label: String
    let category: WorldObjectCategory
    let direction: Direction
    let distanceMeters: Float?
    let confidence: Float
    let hazardType: HazardType?
    let boundingBox: CGRect
    let lastSeen: Date
    let velocity: SIMD3<Float>?   // meters/sec, nil if stationary

    var distanceFeet: Float? {
        guard let m = distanceMeters else { return nil }
        return m * 3.28084
    }

    var isMoving: Bool {
        guard let v = velocity else { return false }
        return simd_length(v) > 0.3
    }

    var ageSeconds: TimeInterval {
        Date().timeIntervalSince(lastSeen)
    }
}

// MARK: - WorldObjectCategory

enum WorldObjectCategory: String, Sendable {
    case person  = "Person"
    case text    = "Text"
    case scene   = "Scene"
    case hazard  = "Hazard"
    case generic = "Object"
}

// MARK: - EngineMode

enum EngineMode: String, Sendable {
    case depth
    case vision

    var label: String {
        switch self {
        case .depth:  return "Depth + AI"
        case .vision: return "AI Vision"
        }
    }

    var sfSymbol: String {
        switch self {
        case .depth:  return "cube.transparent"
        case .vision: return "eye.fill"
        }
    }
}

// MARK: - DepthResult

struct DepthResult: Sendable {
    let nearestCenter: Float
    let leftMin: Float
    let centerMin: Float
    let rightMin: Float
    let safestDirection: Direction
    let dropOffDetected: Bool

    /// Normalized proximity 0…1 where 1 = touching, 0 = far away
    var normalizedProximity: CGFloat {
        let clamped = max(0.3, min(nearestCenter, 5.0))
        return CGFloat(1.0 - (clamped - 0.3) / 4.7)
    }

    static let empty = DepthResult(
        nearestCenter: .infinity,
        leftMin: .infinity,
        centerMin: .infinity,
        rightMin: .infinity,
        safestDirection: .center,
        dropOffDetected: false
    )
}

// MARK: - Distance Thresholds

enum DistanceThreshold {
    static let danger: Float  = 0.8
    static let warn: Float    = 2.0
    static let safe: Float    = 5.0

    static func hazardLevel(for distance: Float) -> HazardLevel {
        if distance < danger { return .danger }
        if distance < warn   { return .warn }
        return .safe
    }

    /// Returns a 0…1 value: 1 = at danger threshold, 0 = at safe threshold
    static func normalizedUrgency(for distance: Float) -> CGFloat {
        let clamped = max(danger, min(distance, safe))
        return CGFloat(1.0 - (clamped - danger) / (safe - danger))
    }

    /// Convert meters to feet
    static func feet(from meters: Float) -> Float {
        return meters * 3.28084
    }

    /// Formatted feet string (e.g. "4.2 ft")
    static func feetString(from meters: Float) -> String {
        let ft = feet(from: meters)
        if ft >= 100 { return "—" }
        return String(format: "%.1f ft", ft)
    }
}
