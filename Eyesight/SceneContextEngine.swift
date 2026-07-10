//
//  SceneContextEngine.swift
//  Eyesight
//
//  Intelligent scene understanding:
//  - Room type detection (kitchen, bedroom, office, outdoor, store, bathroom, etc.)
//  - Context-adaptive guidance priorities
//  - Light level monitoring (dark/dim/normal/bright)
//  - Activity inference (walking, standing, sitting)
//  - Color detection for environment description
//  - Emergency shake detection
//  - Path breadcrumbs for backtracking
//  100% offline, on-device.
//

import ARKit
import CoreMotion
import UIKit
import Combine

@MainActor
final class SceneContextEngine: ObservableObject {

    // MARK: - Published State

    @Published private(set) var roomType: RoomType = .unknown
    @Published private(set) var lightLevel: LightLevel = .normal
    @Published private(set) var dominantColors: [DetectedColor] = []
    @Published private(set) var activity: UserActivity = .standing
    @Published private(set) var breadcrumbs: [Breadcrumb] = []
    @Published private(set) var emergencyTriggered: Bool = false
    @Published private(set) var surfaceType: SurfaceType = .unknown
    @Published private(set) var isNearEdge: Bool = false

    // MARK: - Room Type

    enum RoomType: String, Sendable {
        case kitchen    = "Kitchen"
        case bedroom    = "Bedroom"
        case bathroom   = "Bathroom"
        case office     = "Office"
        case livingRoom = "Living Room"
        case hallway    = "Hallway"
        case store      = "Store"
        case restaurant = "Restaurant"
        case outdoor    = "Outdoor"
        case vehicle    = "Vehicle"
        case elevator   = "Elevator"
        case stairwell  = "Stairwell"
        case unknown    = "Unknown"

        var contextHints: [String] {
            switch self {
            case .kitchen:    return ["Watch for countertop edges", "Hot surfaces may be nearby"]
            case .bathroom:   return ["Floor may be wet", "Watch for fixtures"]
            case .stairwell:  return ["Use handrails", "Count steps"]
            case .outdoor:    return ["Watch for curbs and traffic", "Uneven surfaces possible"]
            case .elevator:   return ["Feel for button panel on right", "Listen for floor announcements"]
            case .vehicle:    return ["Watch your step getting out", "Mind the door"]
            case .store:      return ["Shelves and displays on both sides", "Watch for other shoppers"]
            case .restaurant: return ["Tables and chairs nearby", "Watch for servers"]
            default:          return []
            }
        }

        var icon: String {
            switch self {
            case .kitchen:    return "fork.knife"
            case .bedroom:    return "bed.double.fill"
            case .bathroom:   return "shower.fill"
            case .office:     return "desktopcomputer"
            case .livingRoom: return "sofa.fill"
            case .hallway:    return "arrow.left.and.right"
            case .store:      return "cart.fill"
            case .restaurant: return "cup.and.saucer.fill"
            case .outdoor:    return "sun.max.fill"
            case .vehicle:    return "car.fill"
            case .elevator:   return "arrow.up.arrow.down"
            case .stairwell:  return "stairs"
            case .unknown:    return "questionmark.circle"
            }
        }
    }

    // MARK: - Light Level

    enum LightLevel: String, Sendable {
        case dark   = "Very Dark"
        case dim    = "Dim"
        case normal = "Normal"
        case bright = "Bright"

        var icon: String {
            switch self {
            case .dark:   return "moon.fill"
            case .dim:    return "sun.min.fill"
            case .normal: return "sun.max.fill"
            case .bright: return "sun.max.trianglebadge.exclamationmark.fill"
            }
        }

        var guidance: String? {
            switch self {
            case .dark:   return "Very dark. Sensing degraded."
            case .dim:    return "Dim light."
            case .normal: return nil
            case .bright: return nil
            }
        }
    }

    // MARK: - Surface Type

    enum SurfaceType: String, Sendable {
        case carpet    = "Carpet"
        case hardFloor = "Hard Floor"
        case wet       = "Wet Surface"
        case grass     = "Grass"
        case gravel    = "Gravel"
        case unknown   = "Unknown"
    }

    // MARK: - User Activity

    enum UserActivity: String, Sendable {
        case walking  = "Walking"
        case standing = "Standing"
        case sitting  = "Sitting"

        var icon: String {
            switch self {
            case .walking:  return "figure.walk"
            case .standing: return "figure.stand"
            case .sitting:  return "figure.seated.seatbelt"
            }
        }
    }

    // MARK: - Detected Color

    struct DetectedColor: Identifiable, Sendable {
        let id = UUID()
        let name: String
        let percentage: Float
    }

    // MARK: - Breadcrumb

    struct Breadcrumb: Identifiable, Sendable {
        let id = UUID()
        let position: SIMD3<Float>
        let timestamp: Date
        let roomType: RoomType
        let note: String?
    }

    // MARK: - Internals

    private let motionManager = CMMotionManager()
    private var shakeThreshold: Double = 2.5
    private var lastShakeTime: Date = .distantPast
    private var recentAccelerations: [Double] = []
    private var lastBreadcrumbTime: Date = .distantPast
    private let breadcrumbInterval: TimeInterval = 5.0

    // Scene classification history for smoothing
    private var classificationHistory: [String: Int] = [:]
    private var lastRoomUpdate: Date = .distantPast

    init() {
        startMotionDetection()
    }

    // MARK: - Room Type Detection

    func updateFromSceneObjects(_ objects: [SceneObject],
                                meshFeatures: [SceneMeshAnalyzer.RoomFeature],
                                contextLabels: [(label: String, confidence: Float)] = []) {
        let now = Date()
        guard now.timeIntervalSince(lastRoomUpdate) > 3.0 else { return }
        lastRoomUpdate = now

        // Collect scene evidence from tracked objects plus whole-image
        // classification labels (which is where scene-level labels belong —
        // they are context, not positioned objects).
        var evidence: [RoomType: Int] = [:]

        let labelStream = objects.map { ($0.label.lowercased(), Float(1.0)) }
            + contextLabels.map { ($0.label.lowercased(), $0.confidence) }

        for (lower, _) in labelStream {

            // Kitchen evidence
            if ["oven", "microwave", "fridge", "refrigerator", "sink", "kitchen", "stove", "blender", "toaster", "dishwasher"].contains(where: { lower.contains($0) }) {
                evidence[.kitchen, default: 0] += 3
            }

            // Bathroom evidence
            if ["toilet", "shower", "bathtub", "bath", "towel", "soap"].contains(where: { lower.contains($0) }) {
                evidence[.bathroom, default: 0] += 3
            }

            // Bedroom evidence
            if ["bed", "pillow", "mattress", "nightstand", "alarm", "dresser", "wardrobe", "closet"].contains(where: { lower.contains($0) }) {
                evidence[.bedroom, default: 0] += 3
            }

            // Office evidence
            if ["desk", "computer", "monitor", "keyboard", "laptop", "printer", "office"].contains(where: { lower.contains($0) }) {
                evidence[.office, default: 0] += 3
            }

            // Living room / Recreation evidence
            if ["sofa", "couch", "tv", "television", "remote", "coffee table", "bookshelf", "pool table", "billiards"].contains(where: { lower.contains($0) }) {
                evidence[.livingRoom, default: 0] += 3
            }

            // Store evidence
            if ["shelf", "product", "cart", "checkout", "price", "aisle", "display"].contains(where: { lower.contains($0) }) {
                evidence[.store, default: 0] += 2
            }

            // Restaurant evidence
            if ["menu", "plate", "glass", "waiter", "dining", "restaurant", "booth"].contains(where: { lower.contains($0) }) {
                evidence[.restaurant, default: 0] += 3
            }

            // Outdoor evidence
            if ["tree", "sky", "road", "sidewalk", "car", "truck", "bus", "bicycle", "crosswalk",
                "traffic", "fire hydrant", "bench", "lamp post", "street", "grass", "park"].contains(where: { lower.contains($0) }) {
                evidence[.outdoor, default: 0] += 2
            }

            // Vehicle evidence
            if ["steering", "dashboard", "seatbelt", "car interior"].contains(where: { lower.contains($0) }) {
                evidence[.vehicle, default: 0] += 4
            }
        }

        // Mesh features also provide evidence
        let hasMultipleWalls = meshFeatures.filter { $0.classification == .wall }.count > 20
        let hasDoors = meshFeatures.contains { $0.classification == .door }

        if hasMultipleWalls && !hasDoors {
            let narrowCorridor = meshFeatures.filter { $0.classification == .wall && $0.distance < 2.0 }.count > 10
            if narrowCorridor {
                evidence[.hallway, default: 0] += 3
            }
        }

        // Pick highest evidence
        if let best = evidence.max(by: { $0.value < $1.value }), best.value >= 3 {
            roomType = best.key
        }
    }

    // MARK: - Light Level Detection

    func updateLightLevel(from frame: ARFrame) {
        guard let lightEstimate = frame.lightEstimate else { return }
        let ambientIntensity = lightEstimate.ambientIntensity

        if ambientIntensity < 50 {
            lightLevel = .dark
        } else if ambientIntensity < 200 {
            lightLevel = .dim
        } else if ambientIntensity < 1500 {
            lightLevel = .normal
        } else {
            lightLevel = .bright
        }
    }

    // MARK: - Color Detection

    func detectColors(from pixelBuffer: CVPixelBuffer) {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)

        Task.detached { [weak self] in
            let context = CIContext()
            // Sample center region
            let extent = ciImage.extent
            let sampleRect = CGRect(
                x: extent.width * 0.3, y: extent.height * 0.3,
                width: extent.width * 0.4, height: extent.height * 0.4
            )

            guard let cgImage = context.createCGImage(ciImage, from: sampleRect) else { return }

            let width = cgImage.width
            let height = cgImage.height
            guard let data = cgImage.dataProvider?.data,
                  let ptr = CFDataGetBytePtr(data) else { return }

            // Sample every 20th pixel for speed
            var colorBuckets: [String: Int] = [:]
            let sampleStep = 20
            let bytesPerPixel = cgImage.bitsPerPixel / 8

            for y in stride(from: 0, to: height, by: sampleStep) {
                for x in stride(from: 0, to: width, by: sampleStep) {
                    let offset = (y * cgImage.bytesPerRow) + (x * bytesPerPixel)
                    let r = Int(ptr[offset])
                    let g = Int(ptr[offset + 1])
                    let b = Int(ptr[offset + 2])

                    let colorName = Self.classifyColor(r: r, g: g, b: b)
                    colorBuckets[colorName, default: 0] += 1
                }
            }

            let totalSamples = colorBuckets.values.reduce(0, +)
            guard totalSamples > 0 else { return }

            let detected = colorBuckets
                .map { DetectedColor(name: $0.key, percentage: Float($0.value) / Float(totalSamples) * 100) }
                .filter { $0.percentage > 10 }
                .sorted { $0.percentage > $1.percentage }
                .prefix(3)

            let detectedColors = Array(detected)
            await MainActor.run { [weak self] in
                self?.dominantColors = detectedColors
            }
        }
    }

    nonisolated private static func classifyColor(r: Int, g: Int, b: Int) -> String {
        let maxC = max(r, g, b)
        let minC = min(r, g, b)
        let brightness = (r + g + b) / 3

        if brightness < 40 { return "black" }
        if brightness > 220 && (maxC - minC) < 30 { return "white" }
        if (maxC - minC) < 30 { return "gray" }

        if r > g && r > b {
            if g > 180 && r > 200 { return "yellow" }
            if b > 100 { return "pink" }
            return "red"
        }
        if g > r && g > b {
            if r > 150 { return "yellow" }
            if b > 150 { return "teal" }
            return "green"
        }
        if b > r && b > g {
            if r > 150 { return "purple" }
            if g > 150 { return "cyan" }
            return "blue"
        }

        if r > 180 && g > 100 && b < 80 { return "orange" }
        if r > 150 && g < 50 && b > 150 { return "purple" }
        return "mixed"
    }

    // MARK: - Motion / Emergency Detection

    private func startMotionDetection() {
        guard motionManager.isAccelerometerAvailable else { return }
        motionManager.accelerometerUpdateInterval = 0.1

        motionManager.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let self = self, let data = data else { return }
            let total = sqrt(
                data.acceleration.x * data.acceleration.x +
                data.acceleration.y * data.acceleration.y +
                data.acceleration.z * data.acceleration.z
            )

            self.recentAccelerations.append(total)
            if self.recentAccelerations.count > 30 {
                self.recentAccelerations.removeFirst()
            }

            // Activity detection
            let avg = self.recentAccelerations.reduce(0, +) / Double(self.recentAccelerations.count)
            let variance = self.recentAccelerations.map { ($0 - avg) * ($0 - avg) }.reduce(0, +) / Double(self.recentAccelerations.count)

            if variance > 0.1 {
                self.activity = .walking
            } else if total < 0.85 {
                self.activity = .sitting
            } else {
                self.activity = .standing
            }

            // Shake detection for emergency
            if total > self.shakeThreshold {
                let now = Date()
                if now.timeIntervalSince(self.lastShakeTime) > 5.0 {
                    self.lastShakeTime = now
                    self.emergencyTriggered = true

                    // Auto-reset after 10 seconds
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(10))
                        self.emergencyTriggered = false
                    }
                }
            }
        }
    }

    // MARK: - Breadcrumbs

    func dropBreadcrumb(at position: SIMD3<Float>, note: String? = nil) {
        let now = Date()
        guard now.timeIntervalSince(lastBreadcrumbTime) >= breadcrumbInterval else { return }
        lastBreadcrumbTime = now

        let crumb = Breadcrumb(
            position: position,
            timestamp: now,
            roomType: roomType,
            note: note
        )
        breadcrumbs.append(crumb)

        // Keep last 200 breadcrumbs (roughly 15 minutes of walking)
        if breadcrumbs.count > 200 {
            breadcrumbs.removeFirst()
        }
    }

    func backtrackDescription() -> String {
        guard breadcrumbs.count >= 2 else {
            return "No path recorded yet. Walk around for a bit and I'll remember where you've been."
        }

        let last5 = breadcrumbs.suffix(5).reversed()
        var parts: [String] = ["To go back the way you came:"]
        var prevRoom: RoomType?

        for crumb in last5 {
            if crumb.roomType != prevRoom && crumb.roomType != .unknown {
                parts.append("Through the \(crumb.roomType.rawValue.lowercased())")
            }
            if let note = crumb.note {
                parts.append(note)
            }
            prevRoom = crumb.roomType
        }

        let totalCrumbs = breadcrumbs.count
        let estimatedFeet = totalCrumbs * 12  // ~12 feet per breadcrumb at 5 sec intervals
        parts.append("Total distance: roughly \(estimatedFeet) feet.")

        return parts.joined(separator: ". ")
    }

    // MARK: - Cleanup

    func reset() {
        classificationHistory.removeAll()
        breadcrumbs.removeAll()
        dominantColors = []
        roomType = .unknown
        lightLevel = .normal
        activity = .standing
        emergencyTriggered = false
        lastRoomUpdate = .distantPast
        lastBreadcrumbTime = .distantPast
    }

    func stopMotion() {
        motionManager.stopAccelerometerUpdates()
    }
}
