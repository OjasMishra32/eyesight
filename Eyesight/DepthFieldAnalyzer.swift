//
//  DepthFieldAnalyzer.swift
//  Eyesight
//
//  Reads the LiDAR depth map directly, every frame. The reconstruction
//  mesh lags seconds behind reality and misses moving obstacles; the
//  depth map is the ground truth at 60 Hz. Samples are unprojected into
//  gravity-aligned world space, so bearings and heights are exact no
//  matter how the phone is held.
//
//  Produces: per-sector clearances across a 105° forward fan, imminent
//  collision consensus, head-height obstacles (the cane can't feel
//  those), ground drop-off edges, and metric distance lookups for
//  Vision bounding boxes.
//

import ARKit
import simd

struct DepthField: Sendable {
    /// Nearest obstacle per 15°-sector, torso band, left→right (7 sectors, ±52.5°).
    let sectorDistances: [Float]
    /// Nearest obstacle in the central three sectors (the walking corridor).
    let nearestDistance: Float
    /// Bearing of that nearest obstacle, degrees, negative = left.
    let nearestBearing: Float
    /// Deepest clear sector to steer toward, if the corridor is blocked.
    let bestGapBearing: Float?
    /// ≥4 torso-band returns closer than 0.9 m in the corridor.
    let imminentCollision: Bool
    /// Nearest return in the head band (above camera), central cone.
    let headHeightDistance: Float?
    /// Distance to a confirmed sudden ground drop (curb edge, stair edge, ledge).
    let groundDropDistance: Float?
    let groundDropConfirmed: Bool
    /// Fraction of grid samples with usable confidence. Low = degraded sensing.
    let coverage: Float

    static let empty = DepthField(
        sectorDistances: Array(repeating: .infinity, count: 7),
        nearestDistance: .infinity, nearestBearing: 0, bestGapBearing: nil,
        imminentCollision: false, headHeightDistance: nil,
        groundDropDistance: nil, groundDropConfirmed: false, coverage: 0
    )
}

@MainActor
final class DepthFieldAnalyzer {

    private(set) var latest: DepthField = .empty

    // Retained for Vision box distance lookups between frames.
    private var lastDepthMap: CVPixelBuffer?
    private var lastConfidenceMap: CVPixelBuffer?

    // Temporal confirmation for ground drops.
    private var dropFrames: Int = 0
    private var lastDropDistance: Float?

    private static let sectorCount = 7
    private static let sectorSpanDeg: Float = 15
    private static let fanHalfDeg: Float = 52.5

    // MARK: - Analyze

    func analyze(frame: ARFrame) -> DepthField {
        guard let depth = frame.smoothedSceneDepth ?? frame.sceneDepth else {
            latest = .empty
            return latest
        }

        let depthMap = depth.depthMap
        let confMap = depth.confidenceMap
        lastDepthMap = depthMap
        lastConfidenceMap = confMap

        let width = CVPixelBufferGetWidth(depthMap)
        let height = CVPixelBufferGetHeight(depthMap)

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        guard let depthBase = CVPixelBufferGetBaseAddress(depthMap) else {
            latest = .empty
            return latest
        }
        let depthStride = CVPixelBufferGetBytesPerRow(depthMap) / MemoryLayout<Float32>.stride
        let depthPtr = depthBase.assumingMemoryBound(to: Float32.self)

        var confPtr: UnsafeMutablePointer<UInt8>?
        var confStride = 0
        if let confMap {
            CVPixelBufferLockBaseAddress(confMap, .readOnly)
            confPtr = CVPixelBufferGetBaseAddress(confMap)?.assumingMemoryBound(to: UInt8.self)
            confStride = CVPixelBufferGetBytesPerRow(confMap)
        }
        defer { if let confMap { CVPixelBufferUnlockBaseAddress(confMap, .readOnly) } }

        // Intrinsics are for the full-res captured image; scale to depth-map res.
        let intrinsics = frame.camera.intrinsics
        let imageSize = frame.camera.imageResolution
        let sx = Float(width) / Float(imageSize.width)
        let sy = Float(height) / Float(imageSize.height)
        let fx = intrinsics[0][0] * sx
        let fy = intrinsics[1][1] * sy
        let cx = intrinsics[2][0] * sx
        let cy = intrinsics[2][1] * sy

        let camTransform = frame.camera.transform
        let camPos = camTransform.columns.3.xyz

        // Horizontal forward/right basis from the camera, gravity-aligned.
        var fwd = -camTransform.columns.2.xyz
        fwd.y = 0
        let fwdLen = simd_length(fwd)
        // Camera pointing straight down/up: no meaningful horizontal fan.
        guard fwdLen > 0.2 else {
            latest = .empty
            return latest
        }
        fwd = fwd / fwdLen
        // cross(forward, up) = camera-right in a gravity-aligned world:
        // for fwd = (0,0,-1), up = (0,1,0) this yields (+1,0,0).
        let right = simd_normalize(simd_cross(fwd, SIMD3<Float>(0, 1, 0)))

        var sectorMins = [[Float]](repeating: [], count: Self.sectorCount)
        var corridorClose = 0
        var nearest: Float = .infinity
        var nearestBearing: Float = 0
        var headSamples: [Float] = []
        var groundSamples: [(dist: Float, y: Float)] = []
        var validCount = 0
        var totalCount = 0

        let step = max(4, width / 48)

        for py in stride(from: 0, to: height, by: step) {
            for px in stride(from: 0, to: width, by: step) {
                totalCount += 1

                if let confPtr {
                    let c = confPtr[py * confStride + px]
                    guard c >= UInt8(ARConfidenceLevel.medium.rawValue) else { continue }
                }

                let d = depthPtr[py * depthStride + px]
                guard d > 0.15, d < 8.0, d.isFinite else { continue }
                validCount += 1

                // Unproject to camera space (+X right, +Y up, -Z forward),
                // then to gravity-aligned world space.
                let xc = (Float(px) - cx) * d / fx
                let yc = -(Float(py) - cy) * d / fy
                let pCam = SIMD4<Float>(xc, yc, -d, 1)
                let pWorld = (camTransform * pCam).xyz

                let rel = pWorld - camPos
                let fDist = simd_dot(rel, fwd)
                guard fDist > 0.05 else { continue }
                let rDist = simd_dot(rel, right)
                let horizontal = sqrt(fDist * fDist + rDist * rDist)
                let bearing = atan2(rDist, fDist) * 180 / .pi
                let relHeight = rel.y   // vs camera height

                guard abs(bearing) <= Self.fanHalfDeg + 10 else { continue }

                // Ground band: well below the camera (held chest-high).
                if relHeight < -1.05 {
                    if abs(bearing) < 26 {
                        groundSamples.append((dist: horizontal, y: pWorld.y))
                    }
                    continue
                }

                // Head band: from just above the camera to +0.65 m.
                if relHeight > 0.08 && relHeight < 0.65 {
                    if abs(bearing) < 20 && horizontal < 2.0 {
                        headSamples.append(horizontal)
                    }
                    continue
                }

                // Torso/leg band: cane-and-body collision zone.
                guard relHeight <= 0.08, relHeight >= -1.05,
                      abs(bearing) <= Self.fanHalfDeg else { continue }

                let sector = min(Self.sectorCount - 1,
                                 max(0, Int((bearing + Self.fanHalfDeg) / Self.sectorSpanDeg)))
                sectorMins[sector].append(horizontal)

                if abs(bearing) < 22.5 {
                    if horizontal < 0.9 { corridorClose += 1 }
                    if horizontal < nearest {
                        nearest = horizontal
                        nearestBearing = bearing
                    }
                }
            }
        }

        // Robust per-sector clearance: 3rd-closest return, so a single
        // noisy pixel can't fake a wall.
        let sectorDistances: [Float] = sectorMins.map { arr in
            guard arr.count >= 3 else { return .infinity }
            return arr.sorted()[2]
        }

        let imminent = corridorClose >= 4

        var headDistance: Float?
        if headSamples.count >= 3 {
            headDistance = headSamples.sorted()[2]
        }

        let drop = detectGroundDrop(groundSamples: groundSamples)

        // When the corridor is blocked, pick the deepest sector, with a
        // mild preference for staying close to straight ahead.
        var bestGap: Float?
        if nearest < 2.5 {
            var bestScore: Float = -.infinity
            for (i, clear) in sectorDistances.enumerated() {
                let bearing = (Float(i) + 0.5) * Self.sectorSpanDeg - Self.fanHalfDeg
                let score = min(clear, 5.0) - abs(bearing) * 0.02
                if score > bestScore {
                    bestScore = score
                    bestGap = bearing
                }
            }
        }

        let field = DepthField(
            sectorDistances: sectorDistances,
            nearestDistance: nearest,
            nearestBearing: nearestBearing,
            bestGapBearing: bestGap,
            imminentCollision: imminent,
            headHeightDistance: headDistance,
            groundDropDistance: drop.distance,
            groundDropConfirmed: drop.confirmed,
            coverage: totalCount > 0 ? Float(validCount) / Float(totalCount) : 0
        )
        latest = field
        return field
    }

    // MARK: - Ground drop detection

    /// Bins ground returns by forward distance and looks for a sudden
    /// floor-height fall, or the floor vanishing beyond an edge while the
    /// scene continues above it (looking out over a drop).
    private func detectGroundDrop(groundSamples: [(dist: Float, y: Float)]) -> (distance: Float?, confirmed: Bool) {
        guard groundSamples.count >= 12 else {
            dropFrames = max(0, dropFrames - 1)
            return (nil, false)
        }

        let binSize: Float = 0.4
        var bins: [Int: [Float]] = [:]
        for s in groundSamples where s.dist > 0.4 && s.dist < 5.0 {
            bins[Int(s.dist / binSize), default: []].append(s.y)
        }

        let ordered = bins.sorted { $0.key < $1.key }
            .compactMap { (key, ys) -> (dist: Float, y: Float)? in
                guard ys.count >= 3 else { return nil }
                return (dist: (Float(key) + 0.5) * binSize, y: ys.sorted()[ys.count / 2])
            }

        guard ordered.count >= 3 else {
            dropFrames = max(0, dropFrames - 1)
            return (nil, false)
        }

        var candidate: Float?
        for i in 1..<ordered.count {
            let fall = ordered[i - 1].y - ordered[i].y
            // Consecutive bins with the floor ≥ 22 cm lower = an edge.
            if fall > 0.22 && ordered[i].dist - ordered[i - 1].dist < 1.0 {
                candidate = ordered[i - 1].dist
                break
            }
        }

        if let candidate {
            dropFrames = min(dropFrames + 1, 12)
            lastDropDistance = candidate
        } else {
            dropFrames = max(0, dropFrames - 1)
        }

        // ~6 confirmations (≈ a third of a second at full rate) before alarming.
        let confirmed = dropFrames >= 6
        return (confirmed ? lastDropDistance : candidate, confirmed)
    }

    // MARK: - Vision box distance lookup

    /// Median LiDAR distance inside a Vision bounding box.
    /// `visionRect` is Vision-normalized (origin bottom-left) in the
    /// *upright portrait* frame; the depth buffer is landscape, so the
    /// mapping is: bufferX = (1 - v) * W, bufferY = (1 - u) * H.
    func sampleDistanceMeters(visionRect: CGRect) -> Float? {
        guard let depthMap = lastDepthMap else { return nil }

        let width = CVPixelBufferGetWidth(depthMap)
        let height = CVPixelBufferGetHeight(depthMap)

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depthMap) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(depthMap) / MemoryLayout<Float32>.stride
        let ptr = base.assumingMemoryBound(to: Float32.self)

        var confPtr: UnsafeMutablePointer<UInt8>?
        var confStride = 0
        if let confMap = lastConfidenceMap {
            CVPixelBufferLockBaseAddress(confMap, .readOnly)
            confPtr = CVPixelBufferGetBaseAddress(confMap)?.assumingMemoryBound(to: UInt8.self)
            confStride = CVPixelBufferGetBytesPerRow(confMap)
        }
        defer {
            if let confMap = lastConfidenceMap {
                CVPixelBufferUnlockBaseAddress(confMap, .readOnly)
            }
        }

        // Sample the central region of the box on a 4×4 grid.
        let inset = visionRect.insetBy(dx: visionRect.width * 0.2,
                                       dy: visionRect.height * 0.2)
        var samples: [Float] = []
        for gy in 0..<4 {
            for gx in 0..<4 {
                let u = Float(inset.minX) + Float(inset.width) * (Float(gx) + 0.5) / 4
                let vVision = Float(inset.minY) + Float(inset.height) * (Float(gy) + 0.5) / 4
                let vTop = 1 - vVision   // top-left-origin upright space

                // Inverse of the 90° CW display rotation:
                // raw column = vTop·W, raw row = (1−u)·H.
                let bx = Int(vTop * Float(width))
                let by = Int((1 - u) * Float(height))
                guard bx >= 0, bx < width, by >= 0, by < height else { continue }

                if let confPtr {
                    guard confPtr[by * confStride + bx] >= UInt8(ARConfidenceLevel.medium.rawValue) else { continue }
                }
                let d = ptr[by * stride + bx]
                if d > 0.15, d < 10, d.isFinite { samples.append(d) }
            }
        }

        guard samples.count >= 4 else { return nil }
        return samples.sorted()[samples.count / 2]
    }

    func reset() {
        latest = .empty
        lastDepthMap = nil
        lastConfidenceMap = nil
        dropFrames = 0
        lastDropDistance = nil
    }
}
