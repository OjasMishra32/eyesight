//
//  Models.swift
//  Eyesight
//
//  Core data types. The callout grammar lives here: clock-face
//  directions, distance phrasing, and speech priorities. One fixed
//  grammar — "<what>, <clock>, <feet>" — so a listener learns it once
//  and parses it instantly at high speech rates.
//

import SwiftUI
import simd

// MARK: - Direction (5-way, drives the UI arrow and mesh sectors)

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
        case .farLeft:  return "left"
        case .left:     return "slightly left"
        case .center:   return "ahead"
        case .right:    return "slightly right"
        case .farRight: return "right"
        }
    }

    var walkCommand: String {
        switch self {
        case .farLeft:  return "Turn left"
        case .left:     return "Bear left"
        case .center:   return "Straight"
        case .right:    return "Bear right"
        case .farRight: return "Turn right"
        }
    }

    /// From dot products against the camera axes (mesh features).
    nonisolated static func from(rightDot: Float, forwardDot: Float) -> Direction {
        guard forwardDot > -0.2 else { return .center }
        if rightDot < -0.6 { return .farLeft }
        if rightDot < -0.2 { return .left }
        if rightDot > 0.6  { return .farRight }
        if rightDot > 0.2  { return .right }
        return .center
    }

    /// From a signed bearing in degrees (negative = left).
    nonisolated static func from(bearingDegrees: Float) -> Direction {
        if bearingDegrees < -35 { return .farLeft }
        if bearingDegrees < -10 { return .left }
        if bearingDegrees > 35  { return .farRight }
        if bearingDegrees > 10  { return .right }
        return .center
    }

    var opposite: Direction {
        switch self {
        case .farLeft: return .farRight
        case .left: return .right
        case .center: return .right
        case .right: return .left
        case .farRight: return .farLeft
        }
    }
}

// MARK: - ClockDirection (spoken directions, O&M convention)

/// Orientation-and-mobility standard: positions called as clock hours.
/// 12 is dead ahead, 9 is hard left, 3 is hard right.
enum ClockDirection: Int, Sendable, CaseIterable {
    case nine = 9, ten = 10, eleven = 11, twelve = 12, one = 1, two = 2, three = 3

    /// Signed bearing in degrees: 0 = ahead, negative = left, positive = right.
    init(bearingDegrees: Float) {
        switch bearingDegrees {
        case ..<(-55):   self = .nine
        case ..<(-27.5): self = .ten
        case ..<(-9):    self = .eleven
        case ...9:       self = .twelve
        case ...27.5:    self = .one
        case ...55:      self = .two
        default:         self = .three
        }
    }

    init(direction: Direction) {
        switch direction {
        case .farLeft:  self = .nine
        case .left:     self = .ten
        case .center:   self = .twelve
        case .right:    self = .two
        case .farRight: self = .three
        }
    }

    var spoken: String { "\(rawValue) o'clock" }

    var direction: Direction {
        switch self {
        case .nine:           return .farLeft
        case .ten, .eleven:   return .left
        case .twelve:         return .center
        case .one, .two:      return .right
        case .three:          return .farRight
        }
    }
}

// MARK: - Spoken distance phrasing

enum Phrase {
    /// One rounding rule for the whole app: exact under 10 ft,
    /// nearest 5 to 30 ft, nearest 10 beyond.
    static func feet(_ ft: Float) -> String {
        if ft < 1.8 { return "arm's reach" }
        if ft < 10 { return "\(Int(ft.rounded())) feet" }
        if ft < 30 { return "\(Int((ft / 5).rounded()) * 5) feet" }
        return "\(Int((ft / 10).rounded()) * 10) feet"
    }

    static func feet(meters: Float) -> String {
        feet(meters * 3.28084)
    }
}

// MARK: - SpeechPriority

enum SpeechPriority: Int, Comparable, Sendable {
    /// Life safety. Interrupts anything, bypasses all pacing.
    case critical = 3
    /// Navigation-relevant now (approaching person, door you asked for).
    case high = 2
    /// Awareness (new object, room change). Queues, coalesces.
    case normal = 1
    /// Ambient (reassurance, context). Dropped if anything else is talking.
    case low = 0

    static func < (lhs: SpeechPriority, rhs: SpeechPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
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
}

// MARK: - HazardType

enum HazardType: String, Sendable, CaseIterable {
    case obstacle      = "Obstacle"
    case stairs        = "Stairs"
    case stairsDown    = "Stairs Down"
    case curb          = "Curb"
    case dropOff       = "Drop-Off"
    case movingHazard  = "Moving Hazard"
    case headLevel     = "Head Level"

    var priority: Int {
        switch self {
        case .dropOff:       return 100
        case .movingHazard:  return 90
        case .stairsDown:    return 85
        case .stairs:        return 80
        case .headLevel:     return 75
        case .curb:          return 70
        case .obstacle:      return 50
        }
    }

    var sfSymbol: String {
        switch self {
        case .obstacle:     return "exclamationmark.triangle.fill"
        case .stairs, .stairsDown: return "stairs"
        case .curb:         return "arrow.down.right.and.arrow.up.left"
        case .dropOff:      return "arrow.down.to.line"
        case .movingHazard: return "figure.walk.motion"
        case .headLevel:    return "arrow.up.to.line"
        }
    }

    var color: Color {
        switch self {
        case .obstacle:     return .orange
        case .stairs, .stairsDown: return .yellow
        case .curb:         return .orange
        case .dropOff:      return .red
        case .movingHazard: return .red
        case .headLevel:    return .yellow
        }
    }
}

// MARK: - GuidanceMode

enum GuidanceMode: String, CaseIterable, Sendable {
    case minimal     = "Minimal"
    case standard    = "Standard"
    case exploratory = "Explore"

    var description: String {
        switch self {
        case .minimal:     return "Hazards and path only"
        case .standard:    return "Hazards, people, doors, close objects"
        case .exploratory: return "Everything, including signs and rooms"
        }
    }

    var sfSymbol: String {
        switch self {
        case .minimal:     return "shield.fill"
        case .standard:    return "eye.fill"
        case .exploratory: return "binoculars.fill"
        }
    }

    /// Minimum score a callout needs to be spoken in this mode.
    var scoreFloor: Float {
        switch self {
        case .minimal:     return 0.75
        case .standard:    return 0.45
        case .exploratory: return 0.2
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
        case .normal:              return "Tracking stable"
        case .limited(let reason): return "Limited: \(reason)"
        case .notAvailable:        return "Tracking unavailable"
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

// MARK: - WorldObject (fused, tracked across frames)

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
    let velocity: SIMD3<Float>?

    var distanceFeet: Float? {
        guard let m = distanceMeters else { return nil }
        return m * 3.28084
    }

    var isMoving: Bool {
        guard let v = velocity else { return false }
        return simd_length(v) > 0.3
    }
}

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
        case .depth:  return "LiDAR + Vision"
        case .vision: return "Vision"
        }
    }

    var sfSymbol: String {
        switch self {
        case .depth:  return "cube.transparent"
        case .vision: return "eye.fill"
        }
    }
}

// MARK: - Distance thresholds

enum DistanceThreshold {
    static let danger: Float  = 0.9
    static let warn: Float    = 2.0
    static let safe: Float    = 5.0

    static func hazardLevel(for distance: Float) -> HazardLevel {
        if distance < danger { return .danger }
        if distance < warn   { return .warn }
        return .safe
    }

    static func normalizedUrgency(for distance: Float) -> CGFloat {
        let clamped = max(danger, min(distance, safe))
        return CGFloat(1.0 - (clamped - danger) / (safe - danger))
    }

    static func feet(from meters: Float) -> Float {
        meters * 3.28084
    }

    static func feetString(from meters: Float) -> String {
        let ft = feet(from: meters)
        if ft >= 100 { return "—" }
        return String(format: "%.1f ft", ft)
    }
}
