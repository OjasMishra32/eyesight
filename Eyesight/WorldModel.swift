//
//  WorldModel.swift
//  Eyesight
//
//  Fused world state combining mesh features, vision objects, and depth data.
//  Maintains object tracking across frames, walkable path computation,
//  and thermal/battery-aware quality throttling.
//

import Foundation
import Combine
import ARKit

@MainActor
final class WorldModel: ObservableObject {

    // MARK: - Published State

    @Published private(set) var trackedObjects: [WorldObject] = []
    @Published private(set) var activeHazards: [WorldObject] = []
    @Published private(set) var walkablePath: WalkablePath = .clear
    @Published private(set) var stairsDetected: Bool = false
    @Published private(set) var dropOffDetected: Bool = false
    @Published private(set) var trackingState: TrackingState = .normal
    @Published private(set) var thermalLevel: ThermalLevel = .nominal

    // MARK: - Tracked Object History

    private var objectHistory: [UUID: WorldObject] = [:]
    private let maxObjectAge: TimeInterval = 3.0
    private let matchRadius: Float = 1.5  // meters

    // MARK: - Thermal Throttling

    enum ThermalLevel: Int, Sendable {
        case nominal = 0
        case fair = 1
        case serious = 2
        case critical = 3

        var frameSkipMultiplier: Int {
            switch self {
            case .nominal:  return 1
            case .fair:     return 2
            case .serious:  return 3
            case .critical: return 5
            }
        }

        var shouldReduceQuality: Bool {
            return self.rawValue >= ThermalLevel.serious.rawValue
        }
    }

    // MARK: - Walkable Path

    struct WalkablePath: Sendable {
        let direction: Direction
        let widthMeters: Float
        let depthMeters: Float
        let confidence: Float

        static let clear = WalkablePath(
            direction: .center, widthMeters: 10, depthMeters: 10, confidence: 1.0
        )

        var isSafe: Bool { widthMeters > 0.8 && depthMeters > 1.0 }
        var isNarrow: Bool { widthMeters < 1.5 && widthMeters > 0.8 }
    }

    // MARK: - Fusion

    func fuse(
        meshResult: SceneMeshAnalyzer.MeshResult?,
        visionObjects: [SceneObject],
        nearestMeters: Float,
        currentDirection: Direction
    ) {
        let now = Date()

        // 1. Convert vision objects to world objects
        var newWorldObjects: [WorldObject] = []
        for obj in visionObjects {
            let distM: Float? = obj.estimatedFeet.map { $0 / 3.28084 }
            let worldCategory = mapCategory(obj.category)
            let hazardType = classifyHazard(label: obj.label, category: worldCategory, distM: distM)

            let worldObj = WorldObject(
                id: matchExisting(label: obj.label, direction: obj.region, distM: distM) ?? UUID(),
                label: obj.label,
                category: worldCategory,
                direction: obj.region,
                distanceMeters: distM,
                confidence: obj.confidence,
                hazardType: hazardType,
                boundingBox: obj.boundingBox,
                lastSeen: now,
                velocity: nil
            )
            newWorldObjects.append(worldObj)
        }

        // 2. Merge mesh features as world objects
        if let mesh = meshResult {
            stairsDetected = mesh.stairsDetected
            dropOffDetected = mesh.dropOffDetected

            for feature in mesh.features {
                let hazardType = meshClassToHazard(feature.classification.rawValue, distance: feature.distance)
                let label = meshClassLabel(feature.classification.rawValue)
                let worldObj = WorldObject(
                    id: matchExisting(label: label, direction: feature.direction, distM: feature.distance) ?? UUID(),
                    label: label,
                    category: .scene,
                    direction: feature.direction,
                    distanceMeters: feature.distance,
                    confidence: 0.9,
                    hazardType: hazardType,
                    boundingBox: .zero,
                    lastSeen: now,
                    velocity: nil
                )
                newWorldObjects.append(worldObj)
            }

            // Compute walkable path
            walkablePath = computeWalkablePath(from: mesh, direction: currentDirection)

            // Stair / drop-off injection
            if mesh.stairsDetected {
                let stairObj = WorldObject(
                    id: UUID(), label: "Stairs",
                    category: .scene, direction: .center,
                    distanceMeters: mesh.stairDistance,
                    confidence: mesh.stairConfidence,
                    hazardType: mesh.stairsGoingDown ? .stairsDown : .stairs,
                    boundingBox: .zero, lastSeen: now, velocity: nil
                )
                newWorldObjects.append(stairObj)
            }
            if mesh.dropOffDetected {
                let dropObj = WorldObject(
                    id: UUID(), label: "Drop-off",
                    category: .scene, direction: .center,
                    distanceMeters: mesh.dropOffDistance,
                    confidence: mesh.dropOffConfidence,
                    hazardType: .dropOff,
                    boundingBox: .zero, lastSeen: now, velocity: nil
                )
                newWorldObjects.append(dropObj)
            }
        }

        // 3. Update tracking history
        for obj in newWorldObjects {
            objectHistory[obj.id] = obj
        }

        // 4. Prune stale objects
        objectHistory = objectHistory.filter { now.timeIntervalSince($0.value.lastSeen) < maxObjectAge }

        // 5. Publish
        trackedObjects = Array(objectHistory.values)
            .sorted { ($0.hazardType?.priority ?? 0) > ($1.hazardType?.priority ?? 0) }

        activeHazards = trackedObjects.filter { $0.hazardType != nil }
            .sorted { ($0.hazardType?.priority ?? 0) > ($1.hazardType?.priority ?? 0) }
    }

    // MARK: - Thermal Monitoring

    func updateThermalState() {
        let state = ProcessInfo.processInfo.thermalState
        switch state {
        case .nominal:  thermalLevel = .nominal
        case .fair:     thermalLevel = .fair
        case .serious:  thermalLevel = .serious
        case .critical: thermalLevel = .critical
        @unknown default: thermalLevel = .fair
        }
    }

    func reset() {
        trackedObjects = []
        activeHazards = []
        objectHistory.removeAll()
        walkablePath = .clear
        stairsDetected = false
        dropOffDetected = false
        trackingState = .normal
    }

    // MARK: - Object Matching

    private func matchExisting(label: String, direction: Direction, distM: Float?) -> UUID? {
        for (id, existing) in objectHistory {
            guard existing.label == label else { continue }
            guard existing.direction == direction || adjacent(existing.direction, direction) else { continue }
            if let d1 = existing.distanceMeters, let d2 = distM {
                if abs(d1 - d2) < matchRadius { return id }
            } else {
                return id
            }
        }
        return nil
    }

    private func adjacent(_ a: Direction, _ b: Direction) -> Bool {
        let order: [Direction] = [.farLeft, .left, .center, .right, .farRight]
        guard let ai = order.firstIndex(of: a), let bi = order.firstIndex(of: b) else { return false }
        return abs(ai - bi) <= 1
    }

    // MARK: - Hazard Classification

    private func classifyHazard(label: String, category: WorldObjectCategory, distM: Float?) -> HazardType? {
        let lower = label.lowercased()
        if lower.contains("stair") || lower.contains("step") { return .stairs }
        if lower.contains("curb") || lower.contains("kerb") { return .curb }
        if lower.contains("drop") || lower.contains("ledge") || lower.contains("edge") { return .dropOff }
        if category == .person, let d = distM, d < 3.0 { return .movingHazard }
        if let d = distM, d < DistanceThreshold.warn { return .obstacle }
        return nil
    }

    private func mapCategory(_ cat: SceneObject.ObjectCategory) -> WorldObjectCategory {
        switch cat {
        case .person:  return .person
        case .text:    return .text
        case .scene:   return .scene
        case .hazard:  return .hazard
        case .generic: return .generic
        }
    }

    private func meshClassToHazard(_ rawValue: Int, distance: Float) -> HazardType? {
        // ARMeshClassification raw values: 0=none, 1=wall, 2=floor, 3=ceiling, 4=table, 5=seat, 6=window, 7=door
        if distance < DistanceThreshold.warn {
            if rawValue == 1 || rawValue == 4 || rawValue == 5 { return .obstacle }
            if rawValue == 7 { return nil } // doors are paths
        }
        return nil
    }

    private func meshClassLabel(_ rawValue: Int) -> String {
        switch rawValue {
        case 1: return "Wall"
        case 2: return "Floor"
        case 3: return "Ceiling"
        case 4: return "Table"
        case 5: return "Seat"
        case 6: return "Window"
        case 7: return "Door"
        default: return "Surface"
        }
    }

    // MARK: - Walkable Path

    private func computeWalkablePath(from mesh: SceneMeshAnalyzer.MeshResult, direction: Direction) -> WalkablePath {
        return WalkablePath(
            direction: mesh.safestDirection,
            widthMeters: mesh.walkablePathWidth,
            depthMeters: min(mesh.nearestObstacleDistance, 10.0),
            confidence: mesh.nearestObstacleDistance < .infinity ? 0.9 : 0.3
        )
    }
}
