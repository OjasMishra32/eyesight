//
//  SceneMeshAnalyzer.swift
//  Eyesight
//
//  Uses ARKit Scene Reconstruction to parse 3D room geometry in real-time.
//  Extracts semantic classifications, detects stairs, curbs, drop-offs,
//  and computes walkable path corridors from the Apple Neural Engine mesh.
//

import ARKit
import Accelerate

@MainActor
final class SceneMeshAnalyzer {

    // MARK: - Room Feature

    struct RoomFeature {
        let classification: ARMeshClassification
        let center: SIMD3<Float>
        let distance: Float
        let boundingBox: (min: SIMD3<Float>, max: SIMD3<Float>)
        let direction: Direction
    }

    // MARK: - Mesh Result

    struct MeshResult {
        let features: [RoomFeature]
        let nearestObstacleDistance: Float    // Nearest obstacle in forward cone
        let forwardClearDistance: Float       // How far ahead is clear (straight line)
        let safestDirection: Direction
        let isIndoors: Bool

        // Head-Level Hazard Detection
        let headLevelHazardDetected: Bool
        let headLevelHazardDistance: Float?

        // Stair Detection
        let stairsDetected: Bool
        let stairsGoingDown: Bool
        let stairDistance: Float?
        let stairConfidence: Float

        // Drop-off / Curb Detection
        let dropOffDetected: Bool
        let dropOffDistance: Float?
        let dropOffConfidence: Float

        // Walkable Path
        let walkablePathWidth: Float
        let walkablePathDirection: Direction
    }

    // MARK: - Internal State

    private var lastResult: MeshResult = MeshResult(
        features: [], nearestObstacleDistance: .infinity, forwardClearDistance: .infinity,
        safestDirection: .center, isIndoors: false,
        headLevelHazardDetected: false, headLevelHazardDistance: nil,
        stairsDetected: false, stairsGoingDown: false, stairDistance: nil, stairConfidence: 0,
        dropOffDetected: false, dropOffDistance: nil, dropOffConfidence: 0,
        walkablePathWidth: 10, walkablePathDirection: .center
    )

    private var floorHistory: [SIMD3<Float>] = []
    private let maxTrackingDistance: Float = 10.0

    // MARK: - Analyze

    func analyze(anchors: [ARMeshAnchor], cameraTransform: simd_float4x4) -> MeshResult {
        let cameraPosition = cameraTransform.columns.3.xyz
        let cameraForward = -cameraTransform.columns.2.xyz
        let cameraRight = cameraTransform.columns.0.xyz

        var detectedFeatures: [RoomFeature] = []
        var wallCount = 0
        var ceilingCount = 0
        var closestDist: Float = .infinity
        var forwardClearDist: Float = .infinity  // Straight-ahead clearance
        var closestHeadHazardDist: Float = .infinity

        // Floor analysis for stairs + drop-offs
        var floorPoints: [(worldPos: SIMD3<Float>, distance: Float, direction: Direction)] = []
        var floorYValues: [(y: Float, dist: Float)] = []

        for anchor in anchors {
            let geometry = anchor.geometry
            let transform = anchor.transform

            guard let classificationMap = geometry.classification else { continue }

            let faceStride = 10
            let faceCount = geometry.faces.count

            for i in stride(from: 0, to: faceCount, by: faceStride) {
                let classificationIndex = i
                guard classificationIndex < classificationMap.count else { continue }

                let rawValue = classificationMap.buffer.contents()
                    .advanced(by: classificationIndex * classificationMap.stride)
                    .assumingMemoryBound(to: UInt8.self).pointee
                guard let cls = ARMeshClassification(rawValue: Int(rawValue)) else { continue }

                if cls == .wall { wallCount += 1 }
                if cls == .ceiling { ceilingCount += 1 }

                // Get vertex position
                let vertexIndices = geometry.faces.buffer.contents()
                    .advanced(by: i * geometry.faces.bytesPerIndex * geometry.faces.indexCountPerPrimitive)
                let v0Index = Int(vertexIndices.assumingMemoryBound(to: UInt32.self)[0])

                let vertexPointer = geometry.vertices.buffer.contents()
                    .advanced(by: v0Index * geometry.vertices.stride)
                    .assumingMemoryBound(to: SIMD3<Float>.self)
                let localVertex = vertexPointer.pointee

                let localPos4 = SIMD4<Float>(localVertex.x, localVertex.y, localVertex.z, 1.0)
                let worldPos4 = transform * localPos4
                let worldPos = worldPos4.xyz

                let diff = worldPos - cameraPosition
                let dist = length(diff)

                if dist > maxTrackingDistance { continue }

                // Direction calculation
                let dirVector = normalize(diff)
                let rightDot = dot(dirVector, cameraRight)
                let fwdDot = dot(dirVector, cameraForward)
                if fwdDot < 0.0 { continue }  // Include everything in front half-sphere

                let direction = Direction.from(rightDot: rightDot, forwardDot: fwdDot)

                // Floor analysis
                if cls == .floor {
                    floorPoints.append((worldPos: worldPos, distance: dist, direction: direction))
                    floorYValues.append((y: worldPos.y, dist: dist))
                }

                // FORWARD DISTANCE CALCULATION
                // This is the KEY fix: walls on your side in a hallway should NOT
                // count as "nearest obstacle". Only things DIRECTLY AHEAD matter.
                
                switch cls {
                case .floor, .ceiling:
                    break
                case .wall:
                    // Hallway side walls (90° off-axis) are not obstacles;
                    // walls count only inside a ~53° forward cone.
                    if fwdDot > 0.6 && dist < closestDist {
                        closestDist = dist
                    }
                default:
                    // Everything else you can physically hit — door, table,
                    // seat, window, and crucially `.none` (boxes, cabinets,
                    // plants: most real furniture classifies as none).
                    if fwdDot > 0.5 && dist < closestDist {
                        closestDist = dist
                    }
                }

                // Straight-ahead clearance (within 25° cone, fwdDot > 0.9)
                // This answers: "how far can I walk in a straight line?"
                if cls != .floor && cls != .ceiling && fwdDot > 0.9 && dist < forwardClearDist {
                    forwardClearDist = dist
                }

                // HEAD LEVEL HAZARD CALCULATION
                // Overhangs, branches, open upper cabinets (things the cane misses!)
                // If it's roughly above camera height (chest -> head level) and directly in front
                if cls != .floor && cls != .ceiling && fwdDot > 0.8 {
                    // Check if Y is between camera level and slightly above head (+0.8m)
                    if worldPos.y > cameraPosition.y + 0.1 && worldPos.y < cameraPosition.y + 0.8 {
                        if dist < closestHeadHazardDist {
                            closestHeadHazardDist = dist
                        }
                    }
                }

                guard cls == .door || cls == .seat || cls == .table || cls == .wall || cls == .window else { continue }

                detectedFeatures.append(RoomFeature(
                    classification: cls,
                    center: worldPos,
                    distance: dist,
                    boundingBox: (worldPos, worldPos),
                    direction: direction
                ))
            }
        }

        // Post-process
        let clustered = clusterFeatures(detectedFeatures)
        let safest = calculateSafestDirection(features: clustered, nearestDist: closestDist)
        let indoors = (wallCount > 50 && ceilingCount > 10)

        // Stair Detection
        let stairResult = detectStairs(floorYValues: floorYValues)

        // Drop-off Detection
        let dropResult = detectDropOff(floorYValues: floorYValues, cameraY: cameraPosition.y)

        // Walkable Path
        let pathWidth = computeWalkableWidth(features: clustered, nearestDist: closestDist)

        floorHistory = floorPoints.map { $0.worldPos }
        
        let headHazardDetected = closestHeadHazardDist < 1.2 // Warn if head-level object is within 1.2m

        lastResult = MeshResult(
            features: clustered,
            nearestObstacleDistance: closestDist,
            forwardClearDistance: forwardClearDist,
            safestDirection: safest,
            isIndoors: indoors,
            headLevelHazardDetected: headHazardDetected,
            headLevelHazardDistance: headHazardDetected ? closestHeadHazardDist : nil,
            stairsDetected: stairResult.detected,
            stairsGoingDown: stairResult.goingDown,
            stairDistance: stairResult.distance,
            stairConfidence: stairResult.confidence,
            dropOffDetected: dropResult.detected,
            dropOffDistance: dropResult.distance,
            dropOffConfidence: dropResult.confidence,
            walkablePathWidth: pathWidth,
            walkablePathDirection: safest
        )
        return lastResult
    }

    // MARK: - Stair Detection

    private struct StairResult {
        let detected: Bool
        let goingDown: Bool
        let distance: Float?
        let confidence: Float
    }

    private func detectStairs(floorYValues: [(y: Float, dist: Float)]) -> StairResult {
        guard floorYValues.count > 40 else {
            stairConfirmationFrames = 0
            return StairResult(detected: false, goingDown: false, distance: nil, confidence: 0)
        }

        // Step 1: Bin floor points into 0.3m distance bands
        // This averages out noise within each band
        let binSize: Float = 0.3
        var bins: [Int: [Float]] = [:]
        for point in floorYValues {
            if point.dist < 0.5 || point.dist > 6.0 { continue }  // Ignore very close/far
            let binIndex = Int(point.dist / binSize)
            bins[binIndex, default: []].append(point.y)
        }

        // Need at least 6 distance bands to detect a stair pattern
        guard bins.count >= 6 else {
            stairConfirmationFrames = 0
            return StairResult(detected: false, goingDown: false, distance: nil, confidence: 0)
        }

        // Step 2: Compute median Y per band
        let sortedBins = bins.sorted { $0.key < $1.key }
        let medians: [(dist: Float, y: Float)] = sortedBins.compactMap { (key, values) in
            guard values.count >= 3 else { return nil }  // Require 3+ points per band for reliability
            let sorted = values.sorted()
            let median = sorted[sorted.count / 2]
            return (dist: Float(key) * binSize, y: median)
        }

        guard medians.count >= 5 else {
            stairConfirmationFrames = 0
            return StairResult(detected: false, goingDown: false, distance: nil, confidence: 0)
        }

        // Step 3: Look for consistent step pattern in medians
        // Real stairs: 3+ consecutive bands with Y changes of 12-22cm, ALL in same direction
        let stepRange: ClosedRange<Float> = 0.12...0.22
        var bestRunLength = 0
        var bestRunStart = 0
        var bestRunDown = false

        var currentRun = 0
        var runStart = 0
        var runDirection: Int = 0  // -1 = down, 1 = up, 0 = unset

        for i in 1..<medians.count {
            let yDiff = medians[i].y - medians[i-1].y
            let absYDiff = abs(yDiff)

            if stepRange.contains(absYDiff) {
                let dir = yDiff < 0 ? -1 : 1
                if runDirection == 0 || runDirection == dir {
                    currentRun += 1
                    runDirection = dir
                } else {
                    // Direction changed — not consistent stairs
                    currentRun = 1
                    runDirection = dir
                    runStart = i
                }
            } else {
                if currentRun > bestRunLength {
                    bestRunLength = currentRun
                    bestRunStart = runStart
                    bestRunDown = runDirection < 0
                }
                currentRun = 0
                runDirection = 0
                runStart = i
            }
        }
        // Final check
        if currentRun > bestRunLength {
            bestRunLength = currentRun
            bestRunStart = runStart
            bestRunDown = runDirection < 0
        }

        // Step 4: Require 3+ consistent steps
        let isStairPattern = bestRunLength >= 3

        if isStairPattern {
            stairConfirmationFrames += 1
        } else {
            stairConfirmationFrames = max(0, stairConfirmationFrames - 1)
        }

        // Step 5: Temporal confirmation — require 5+ consecutive frames
        let confirmed = stairConfirmationFrames >= 5
        let confidence = min(1.0, Float(bestRunLength) / 5.0)
        let firstStepDist = confirmed ? medians[bestRunStart].dist : nil

        return StairResult(
            detected: confirmed,
            goingDown: bestRunDown,
            distance: firstStepDist,
            confidence: confidence
        )
    }

    private var stairConfirmationFrames: Int = 0

    // MARK: - Drop-off Detection

    private struct DropOffResult {
        let detected: Bool
        let distance: Float?
        let confidence: Float
    }

    private var dropOffConfirmationFrames: Int = 0

    private func detectDropOff(floorYValues: [(y: Float, dist: Float)], cameraY: Float) -> DropOffResult {
        // Need substantial floor data to make any judgment
        guard floorYValues.count > 20 else {
            dropOffConfirmationFrames = max(0, dropOffConfirmationFrames - 1)
            return DropOffResult(detected: false, distance: nil, confidence: 0)
        }

        let sorted = floorYValues.sorted { $0.dist < $1.dist }

        // Establish baseline floor Y from nearest floor points (robust median)
        let nearPoints = sorted.prefix(min(15, sorted.count))
        let nearYValues = nearPoints.map { $0.y }.sorted()
        let baselineY = nearYValues[nearYValues.count / 2]

        // Look for REAL drop-offs (HARDENED)
        // Requirements to avoid false positives:
        // 1. Drop must be > 1.2m (4 feet) — only genuine cliffs/stairs down, not ramps
        // 2. Must have 3+ points confirming the drop (not just one outlier)
        // 3. Points must be within reasonable forward distance (1-6m)

        let dropThreshold: Float = 1.2  // Hardened from 0.6m to 1.2m to stop false positives
        var dropPoints: [(dist: Float, drop: Float)] = []

        for point in sorted {
            guard point.dist > 0.8 && point.dist < 6.0 else { continue }
            let drop = baselineY - point.y
            if drop > dropThreshold {
                dropPoints.append((dist: point.dist, drop: drop))
            }
        }

        // Require 3+ points confirming the drop (consensus, not single outlier)
        let isDropPattern = dropPoints.count >= 3

        if isDropPattern {
            dropOffConfirmationFrames += 1
        } else {
            dropOffConfirmationFrames = max(0, dropOffConfirmationFrames - 1)
        }

        // Temporal confirmation: require 10+ consecutive frames
        // This is critical — LiDAR mesh can be noisy, especially at edges. Hardened from 5 to 10.
        let confirmed = dropOffConfirmationFrames >= 10

        if confirmed, let nearest = dropPoints.min(by: { $0.dist < $1.dist }) {
            let maxDrop = dropPoints.max(by: { $0.drop < $1.drop })?.drop ?? 0.6
            let confidence: Float = maxDrop > 1.0 ? 0.95 : 0.7
            return DropOffResult(detected: true, distance: nearest.dist, confidence: confidence)
        }

        return DropOffResult(detected: false, distance: nil, confidence: 0)
    }

    // MARK: - Walkable Width

    private func computeWalkableWidth(features: [RoomFeature], nearestDist: Float) -> Float {
        let nearWalls = features.filter { ($0.classification == .wall) && $0.distance < 5.0 }
        let leftWalls = nearWalls.filter { $0.direction == .farLeft || $0.direction == .left }
        let rightWalls = nearWalls.filter { $0.direction == .farRight || $0.direction == .right }

        if let leftDist = leftWalls.min(by: { $0.distance < $1.distance })?.distance,
           let rightDist = rightWalls.min(by: { $0.distance < $1.distance })?.distance {
            return leftDist + rightDist
        }
        return 10.0 // assume wide open
    }

    // MARK: - Clustering

    private func clusterFeatures(_ raw: [RoomFeature]) -> [RoomFeature] {
        var clusters: [RoomFeature] = []
        let mergeRadius: Float = 1.0

        for feature in raw {
            if let idx = clusters.firstIndex(where: {
                $0.classification == feature.classification && length($0.center - feature.center) < mergeRadius
            }) {
                let existing = clusters[idx]
                let newMin = min(existing.boundingBox.min, feature.center)
                let newMax = max(existing.boundingBox.max, feature.center)
                let avgDist = (existing.distance + feature.distance) / 2

                clusters[idx] = RoomFeature(
                    classification: existing.classification,
                    center: (existing.center + feature.center) / 2,
                    distance: avgDist,
                    boundingBox: (newMin, newMax),
                    direction: existing.direction
                )
            } else {
                clusters.append(feature)
            }
        }

        return clusters.sorted { $0.distance < $1.distance }
    }

    // MARK: - Safest Direction

    private func calculateSafestDirection(features: [RoomFeature], nearestDist: Float) -> Direction {
        if nearestDist > 3.0 { return .center }

        var weights: [Direction: Float] = [:]
        for d in Direction.allCases { weights[d] = 0 }

        for f in features where f.distance < 4.0 {
            let w = 1.0 / max(0.1, f.distance * f.distance)
            weights[f.direction, default: 0] += w
        }

        // Pick direction with least obstacle weight
        let sorted = weights.sorted { $0.value < $1.value }
        return sorted.first?.key ?? .center
    }

    func reset() {
        lastResult = MeshResult(
            features: [], nearestObstacleDistance: .infinity, forwardClearDistance: .infinity,
            safestDirection: .center, isIndoors: false,
            headLevelHazardDetected: false, headLevelHazardDistance: nil,
            stairsDetected: false, stairsGoingDown: false, stairDistance: nil, stairConfidence: 0,
            dropOffDetected: false, dropOffDistance: nil, dropOffConfidence: 0,
            walkablePathWidth: 10, walkablePathDirection: .center
        )
        floorHistory = []
    }
}

// ARKit extensions for simd clarity
extension simd_float4 {
    var xyz: SIMD3<Float> { return SIMD3<Float>(x, y, z) }
}
