//
//  VisionAnalyzer.swift
//  Eyesight
//
//  Localized object detection, on-device, no external models.
//
//  The old pipeline ran a whole-image classifier and pretended its
//  labels were positioned objects (every "detection" was at center with
//  no box and no distance) — and it fed Vision landscape frames tagged
//  as upright, so left/right was actually up/down. This pipeline:
//
//  1. Orients the frame correctly, once, then works in upright space.
//  2. Proposes object regions with objectness saliency, classifies each
//     crop individually → labeled bounding boxes for arbitrary objects.
//  3. Detects humans, animals, hands, and text with their native
//     detectors.
//  4. Fuses every box with the LiDAR depth map for metric distance, and
//     computes a true bearing through the camera intrinsics.
//  5. Tracks objects across frames (IoU matching, EMA smoothing,
//     confirmation gating, closing-speed estimation) so nothing is
//     announced off a single flickery frame.
//

import Combine
import CoreImage
import UIKit
import Vision

// MARK: - SceneObject (published, tracked)

struct SceneObject: Identifiable, Sendable {
    let id: UUID                 // stable across frames while tracked
    let label: String
    let confidence: Float
    let region: Direction
    let clock: ClockDirection
    let boundingBox: CGRect      // Vision-normalized, upright space
    let category: ObjectCategory
    let distanceMeters: Float?
    let distanceIsMeasured: Bool // true = LiDAR, false = heuristic
    let bearingDegrees: Float
    let hazardType: HazardType?
    let closingSpeedMps: Float   // positive = approaching
    let firstSeen: Date

    var estimatedFeet: Float? { distanceMeters.map { $0 * 3.28084 } }
    var isApproaching: Bool { closingSpeedMps > 0.45 }

    enum ObjectCategory: String, Sendable {
        case person  = "Person"
        case text    = "Text"
        case scene   = "Scene"
        case hazard  = "Hazard"
        case generic = "Object"

        var priority: Int {
            switch self {
            case .hazard:  return 15
            case .person:  return 10
            case .scene:   return 5
            case .text:    return 4
            case .generic: return 1
            }
        }

        var sfSymbol: String {
            switch self {
            case .person:  return "figure.stand"
            case .text:    return "text.viewfinder"
            case .scene:   return "eye.fill"
            case .hazard:  return "exclamationmark.triangle.fill"
            case .generic: return "square.dashed"
            }
        }
    }
}

// MARK: - Raw detection (pre-tracking)

private struct RawDetection {
    let label: String
    let confidence: Float
    let boundingBox: CGRect          // upright Vision-normalized
    let category: SceneObject.ObjectCategory
    let hazardType: HazardType?
    /// Real-world height in meters if the object class has a canonical
    /// size (person ≈ 1.7 m), for distance fallback without LiDAR.
    let canonicalHeightMeters: Float?
}

// MARK: - VisionAnalyzer

@MainActor
final class VisionAnalyzer: ObservableObject {

    // Cadence control (engine adjusts for thermals)
    private var processInterval: TimeInterval = 0.3
    private var lastProcessTime: Date = .distantPast
    private var isProcessing = false
    var thermalThrottle: Int = 1

    // Injected by the engine
    var depthSampler: ((CGRect) -> Float?)?
    var horizontalFOVDegrees: Float = 58

    // On-demand OCR
    var ocrEnabled: Bool = true

    // Published state
    @Published private(set) var sceneObjects: [SceneObject] = []
    @Published private(set) var detectedText: String = ""
    @Published private(set) var personCount: Int = 0
    @Published private(set) var objectSummary: String = ""
    @Published private(set) var estimatedHazard: HazardLevel = .safe
    @Published private(set) var estimatedDirection: Direction = .center
    @Published private(set) var estimatedNearestFeet: Float = .infinity
    /// Whole-image classification labels — context only (room inference),
    /// never announced as positioned objects.
    @Published private(set) var sceneContextLabels: [(label: String, confidence: Float)] = []

    private let tracker = ObjectTracker()

    // MARK: - Label dictionary

    nonisolated private static let labelMap: [String: String] = [
        "sports_car": "car", "truck": "truck", "bus": "bus", "school_bus": "bus",
        "taxi": "taxi", "ambulance": "ambulance", "motorcycle": "motorcycle",
        "bicycle": "bicycle", "scooter": "scooter", "skateboard": "skateboard",
        "train": "train", "van": "van", "pickup": "truck", "suv": "SUV",
        "traffic_light": "traffic light", "stop_sign": "stop sign",
        "street_sign": "sign", "parking_meter": "parking meter",
        "fire_hydrant": "fire hydrant", "crosswalk": "crosswalk",
        "staircase": "stairs", "escalator": "escalator", "elevator": "elevator",
        "handrail": "handrail", "lamp_post": "pole", "trash_can": "trash can",
        "dining_table": "table", "coffee_table": "table", "bookshelf": "shelf",
        "nightstand": "nightstand", "wardrobe": "wardrobe",
        "laptop_computer": "laptop", "computer_monitor": "monitor",
        "cell_phone": "phone", "smartphone": "phone", "cellular_telephone": "phone",
        "television": "TV", "tv_monitor": "TV", "remote_control": "remote",
        "game_controller": "controller",
        "refrigerator": "fridge", "microwave_oven": "microwave",
        "coffee_maker": "coffee maker", "cutting_board": "cutting board",
        "water_bottle": "bottle", "wine_glass": "glass",
        "hot_dog": "hot dog", "ice_cream": "ice cream",
        "handbag": "bag", "suitcase": "suitcase", "backpack": "backpack",
        "wheelchair": "wheelchair", "walker": "walker",
        "fire_extinguisher": "fire extinguisher",
        "tennis_racket": "tennis racket", "baseball_bat": "bat",
        "door_handle": "door handle", "doorknob": "door handle",
        "light_switch": "light switch", "power_switch": "switch",
        "picture_frame": "picture", "pool_table": "pool table",
        "washing_machine": "washing machine", "vacuum": "vacuum",
        "massage_chair": "chair", "armchair": "chair", "couch": "sofa"
    ]

    /// Abstract concepts, image-quality descriptors, and broad hypernyms
    /// that must never be spoken as physical objects.
    nonisolated private static let ignoredLabels: Set<String> = [
        "no_person", "abstract", "texture", "pattern", "material", "color",
        "light", "shadow", "blurry", "dark", "bright", "close_up",
        "screenshot", "selfie", "photo", "indoor", "outdoor", "sky",
        "nature", "background", "foreground", "room", "space", "area",
        "place", "scene", "view", "landscape", "cityscape", "panorama",
        "vintage", "retro", "modern", "minimalist", "professional",
        "artistic", "elegant", "rustic", "industrial", "symmetry",
        "reflection", "silhouette", "contrast", "gradient", "monochrome",
        "black_and_white", "colorful", "horizontal", "vertical", "diagonal",
        "geometric", "structure", "conveyance", "wood_processed", "portal",
        "furniture", "appliance", "container", "electronic_device",
        "instrument", "tool", "vessel", "food", "object", "thing", "item",
        "stuff", "misc", "decoration", "ornament", "display", "text",
        "floor", "wall", "ceiling", "carpet", "pavement", "ground",
        "grass", "dirt", "people", "person", "human", "face", "clothing",
        "document", "paper", "art", "design", "still_life", "macro",
        "detail", "surface", "interior", "exterior"
    ]

    nonisolated private static let vehicleKeywords = [
        "car", "truck", "bus", "taxi", "ambulance", "van", "motorcycle",
        "vehicle", "suv"
    ]

    // MARK: - Process

    func processFrame(_ pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation = .right) {
        let now = Date()
        let effectiveInterval = processInterval * Double(thermalThrottle)
        guard now.timeIntervalSince(lastProcessTime) >= effectiveInterval,
              !isProcessing else { return }

        isProcessing = true
        lastProcessTime = now

        // Orient once; every request and every box lives in upright space.
        let upright = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
        let doOCR = ocrEnabled

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let (raw, context) = await Self.analyze(upright, includeOCR: doOCR)
            await MainActor.run {
                self.handleResults(raw, contextLabels: context)
                self.isProcessing = false
            }
        }
    }

    func reset() {
        sceneObjects = []
        detectedText = ""
        personCount = 0
        objectSummary = ""
        estimatedHazard = .safe
        estimatedDirection = .center
        estimatedNearestFeet = .infinity
        sceneContextLabels = []
        isProcessing = false
        tracker.reset()
    }

    // MARK: - Detection (off-main)

    nonisolated private static func analyze(
        _ image: CIImage,
        includeOCR: Bool
    ) async -> ([RawDetection], [(String, Float)]) {

        var detections: [RawDetection] = []
        var contextLabels: [(String, Float)] = []

        let handler = VNImageRequestHandler(ciImage: image, orientation: .up, options: [:])

        let personReq = VNDetectHumanRectanglesRequest()
        personReq.upperBodyOnly = true   // catch partially visible people too

        let animalReq = VNRecognizeAnimalsRequest()

        let saliencyReq = VNGenerateObjectnessBasedSaliencyImageRequest()

        let classifyReq = VNClassifyImageRequest()

        let handReq = VNDetectHumanHandPoseRequest()
        handReq.maximumHandCount = 1

        var requests: [VNRequest] = [personReq, animalReq, saliencyReq, classifyReq, handReq]

        let textReq = VNRecognizeTextRequest()
        if includeOCR {
            textReq.recognitionLevel = .fast
            textReq.usesLanguageCorrection = true
            requests.append(textReq)
        }

        do {
            try handler.perform(requests)
        } catch {
            return ([], [])
        }

        // People
        if let people = personReq.results {
            for obs in people where obs.confidence > 0.5 {
                detections.append(RawDetection(
                    label: "person",
                    confidence: obs.confidence,
                    boundingBox: obs.boundingBox,
                    category: .person,
                    hazardType: nil,
                    canonicalHeightMeters: 1.5   // upper-body boxes run short
                ))
            }
        }

        // Animals
        if let animals = animalReq.results {
            for obs in animals where obs.confidence > 0.5 {
                let label = obs.labels.first?.identifier.lowercased() ?? "animal"
                detections.append(RawDetection(
                    label: label,
                    confidence: obs.confidence,
                    boundingBox: obs.boundingBox,
                    category: .scene,
                    hazardType: nil,
                    canonicalHeightMeters: 0.5
                ))
            }
        }

        // Hand (used for reach confirmation in find mode)
        if let hands = handReq.results, let obs = hands.first, obs.confidence > 0.4 {
            if let joints = try? obs.recognizedPoints(.all), !joints.isEmpty {
                let xs = joints.values.map { $0.location.x }
                let ys = joints.values.map { $0.location.y }
                if let minX = xs.min(), let maxX = xs.max(),
                   let minY = ys.min(), let maxY = ys.max(),
                   maxX > minX, maxY > minY {
                    detections.append(RawDetection(
                        label: "hand",
                        confidence: obs.confidence,
                        boundingBox: CGRect(x: minX, y: minY,
                                            width: maxX - minX, height: maxY - minY),
                        category: .person,
                        hazardType: nil,
                        canonicalHeightMeters: nil
                    ))
                }
            }
        }

        // Objectness saliency → per-crop classification.
        // This is what turns "the image contains a chair somewhere" into
        // "chair, THERE" — real localized detection without shipping a model.
        if let salient = saliencyReq.results?.first?.salientObjects {
            let extent = image.extent
            for region in salient.prefix(4) where region.confidence > 0.5 {
                let box = region.boundingBox
                // Skip near-full-frame regions; those are scenes, not objects.
                guard box.width * box.height < 0.75 else { continue }

                let pad: CGFloat = 0.04
                let padded = box.insetBy(dx: -pad, dy: -pad)
                    .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                let cropRect = CGRect(
                    x: padded.minX * extent.width + extent.minX,
                    y: padded.minY * extent.height + extent.minY,
                    width: padded.width * extent.width,
                    height: padded.height * extent.height
                )
                guard cropRect.width > 32, cropRect.height > 32 else { continue }

                let crop = image.cropped(to: cropRect)
                let cropHandler = VNImageRequestHandler(ciImage: crop, orientation: .up, options: [:])
                let cropClassify = VNClassifyImageRequest()
                try? cropHandler.perform([cropClassify])

                guard let results = cropClassify.results else { continue }
                let best = results
                    .filter { !isIgnored($0.identifier) && $0.confidence >= 0.3 }
                    .max(by: { $0.confidence < $1.confidence })

                if let best {
                    let label = clean(best.identifier)
                    detections.append(RawDetection(
                        label: label,
                        confidence: best.confidence,
                        boundingBox: box,
                        category: .scene,
                        hazardType: classifyHazard(best.identifier),
                        canonicalHeightMeters: nil
                    ))
                }
            }
        }

        // OCR
        if includeOCR, let texts = textReq.results {
            for obs in texts {
                guard let candidate = obs.topCandidates(1).first,
                      candidate.confidence > 0.6 else { continue }
                let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard text.count >= 3, text.count <= 40, isReadable(text) else { continue }
                detections.append(RawDetection(
                    label: text,
                    confidence: candidate.confidence,
                    boundingBox: obs.boundingBox,
                    category: .text,
                    hazardType: nil,
                    canonicalHeightMeters: nil
                ))
            }
        }

        // Whole-image labels: context only.
        if let results = classifyReq.results {
            contextLabels = results
                .filter { $0.confidence > 0.25 }
                .prefix(12)
                .map { ($0.identifier.lowercased(), $0.confidence) }
        }

        return (detections, contextLabels)
    }

    // MARK: - Results (main actor: depth fusion + tracking + publish)

    private func handleResults(_ raw: [RawDetection], contextLabels: [(String, Float)]) {
        sceneContextLabels = contextLabels

        let fovRad = horizontalFOVDegrees * .pi / 180
        let halfTan = tan(fovRad / 2)

        // Fuse each detection with LiDAR distance and a true bearing.
        let fused: [ObjectTracker.Measurement] = raw.map { det in
            var distance = depthSampler?(det.boundingBox)
            var measured = distance != nil

            if distance == nil, let realH = det.canonicalHeightMeters {
                let h = Float(det.boundingBox.height)
                if h > 0.02 {
                    distance = min(12, max(0.5, realH / (h * 2 * Float(halfTan))))
                    measured = false
                }
            }

            let cx = Float(det.boundingBox.midX)
            let bearing = atan((cx * 2 - 1) * Float(halfTan)) * 180 / .pi

            return ObjectTracker.Measurement(
                label: det.label,
                confidence: det.confidence,
                boundingBox: det.boundingBox,
                category: det.category,
                hazardType: det.hazardType,
                distanceMeters: distance,
                distanceIsMeasured: measured,
                bearingDegrees: bearing
            )
        }

        let tracks = tracker.update(with: fused)

        var objects: [SceneObject] = tracks.map { track in
            var hazard = track.hazardType
            // A person or vehicle on a closing course inside 4 m is a moving hazard.
            if hazard == nil, track.category == .person, track.label != "hand",
               let d = track.distanceMeters, d < 4.0, track.closingSpeed > 0.4 {
                hazard = .movingHazard
            }
            return SceneObject(
                id: track.id,
                label: track.label,
                confidence: track.confidence,
                region: Direction.from(bearingDegrees: track.bearingDegrees),
                clock: ClockDirection(bearingDegrees: track.bearingDegrees),
                boundingBox: track.boundingBox,
                category: track.category,
                distanceMeters: track.distanceMeters,
                distanceIsMeasured: track.distanceIsMeasured,
                bearingDegrees: track.bearingDegrees,
                hazardType: hazard,
                closingSpeedMps: track.closingSpeed,
                firstSeen: track.firstSeen
            )
        }

        objects.sort { a, b in
            if a.category.priority != b.category.priority {
                return a.category.priority > b.category.priority
            }
            return (a.distanceMeters ?? 99) < (b.distanceMeters ?? 99)
        }

        sceneObjects = objects
        personCount = objects.filter { $0.category == .person && $0.label != "hand" }.count
        detectedText = objects.first(where: { $0.category == .text })?.label ?? ""

        // Vision-only fallback state (no LiDAR devices)
        let nearestObj = objects
            .filter { $0.category != .text && $0.label != "hand" }
            .compactMap { o in o.distanceMeters.map { (o, $0) } }
            .min { $0.1 < $1.1 }

        if let (obj, meters) = nearestObj {
            estimatedNearestFeet = meters * 3.28084
            estimatedHazard = DistanceThreshold.hazardLevel(for: meters)
            estimatedDirection = estimatedHazard == .safe ? .center : obj.region.opposite
        } else {
            estimatedNearestFeet = .infinity
            estimatedHazard = .safe
            estimatedDirection = .center
        }

        // Status line for the HUD
        let parts = objects.prefix(4).map { obj -> String in
            if let ft = obj.estimatedFeet, obj.category != .text {
                return "\(obj.label) \(Int(ft))ft"
            }
            return obj.category == .text ? "\"\(obj.label)\"" : obj.label
        }
        objectSummary = parts.joined(separator: " · ")
    }

    // MARK: - Helpers

    nonisolated private static func isReadable(_ text: String) -> Bool {
        let good = text.filter { $0.isLetter || $0.isNumber || $0.isWhitespace }.count
        return Double(good) / Double(max(text.count, 1)) > 0.7
    }

    nonisolated private static func isIgnored(_ id: String) -> Bool {
        let l = id.lowercased()
        return ignoredLabels.contains(l) || l.hasPrefix("no_") || l.count < 3
    }

    nonisolated private static func clean(_ id: String) -> String {
        let l = id.lowercased()
        if let mapped = labelMap[l] { return mapped }
        return l.replacingOccurrences(of: "_", with: " ")
    }

    nonisolated private static func classifyHazard(_ identifier: String) -> HazardType? {
        let lower = identifier.lowercased()
        if lower.contains("stair") || lower.contains("escalat") { return .stairs }
        if lower.contains("curb") || lower.contains("ledge") { return .curb }
        if lower.contains("cliff") || lower.contains("hole") || lower.contains("pit") { return .dropOff }
        if vehicleKeywords.contains(where: { lower.contains($0) }) { return .movingHazard }
        if lower.contains("bicycle") || lower.contains("bike") { return .movingHazard }
        if lower.contains("pole") || lower.contains("bollard") || lower.contains("hydrant") ||
           lower.contains("cone") || lower.contains("barricade") { return .obstacle }
        if lower.contains("puddle") || lower.contains("wet") || lower.contains("slippery") { return .obstacle }
        return nil
    }
}

// MARK: - ObjectTracker

/// IoU tracker with confirmation gating. An object must be re-detected
/// across frames before it exists; positions/distances are EMA-smoothed;
/// closing speed comes from the distance derivative.
@MainActor
final class ObjectTracker {

    struct Measurement {
        let label: String
        let confidence: Float
        let boundingBox: CGRect
        let category: SceneObject.ObjectCategory
        let hazardType: HazardType?
        let distanceMeters: Float?
        let distanceIsMeasured: Bool
        let bearingDegrees: Float
    }

    struct Track {
        let id: UUID
        var label: String
        var labelVotes: [String: Int]
        var confidence: Float
        var boundingBox: CGRect
        var category: SceneObject.ObjectCategory
        var hazardType: HazardType?
        var distanceMeters: Float?
        var distanceIsMeasured: Bool
        var bearingDegrees: Float
        var closingSpeed: Float
        var framesSeen: Int
        var missedFrames: Int
        var firstSeen: Date
        var lastMeasuredDistance: (value: Float, at: Date)?

        var isConfirmed: Bool {
            // Text is precise on one hit; everything else needs two.
            category == .text ? framesSeen >= 1 : framesSeen >= 2
        }
    }

    private var tracks: [Track] = []

    func reset() { tracks.removeAll() }

    func update(with measurements: [Measurement]) -> [Track] {
        let now = Date()
        var unmatched = measurements
        var matchedTrackIDs = Set<UUID>()

        // Pass 1: same-label IoU. Pass 2: any-label high IoU (classifier
        // flicker: "cup" one frame, "mug" the next — same object).
        for pass in 0..<2 {
            let iouFloor: CGFloat = pass == 0 ? 0.2 : 0.45
            var stillUnmatched: [Measurement] = []

            for m in unmatched {
                var bestIdx: Int?
                var bestIoU: CGFloat = iouFloor
                for (i, t) in tracks.enumerated() {
                    guard !matchedTrackIDs.contains(t.id) else { continue }
                    guard t.category == m.category else { continue }
                    if pass == 0 && t.label != m.label { continue }
                    let iou = Self.iou(t.boundingBox, m.boundingBox)
                    if iou > bestIoU { bestIoU = iou; bestIdx = i }
                }

                if let i = bestIdx {
                    apply(measurement: m, to: &tracks[i], now: now)
                    matchedTrackIDs.insert(tracks[i].id)
                } else {
                    stillUnmatched.append(m)
                }
            }
            unmatched = stillUnmatched
        }

        // New tracks for whatever's left.
        for m in unmatched {
            tracks.append(Track(
                id: UUID(),
                label: m.label,
                labelVotes: [m.label: 1],
                confidence: m.confidence,
                boundingBox: m.boundingBox,
                category: m.category,
                hazardType: m.hazardType,
                distanceMeters: m.distanceMeters,
                distanceIsMeasured: m.distanceIsMeasured,
                bearingDegrees: m.bearingDegrees,
                closingSpeed: 0,
                framesSeen: 1,
                missedFrames: 0,
                firstSeen: now,
                lastMeasuredDistance: m.distanceMeters.map { ($0, now) }
            ))
        }

        // Age out the unmatched.
        for i in tracks.indices where !matchedTrackIDs.contains(tracks[i].id) {
            tracks[i].missedFrames += 1
        }
        tracks.removeAll { track in
            let limit = track.category == .person ? 8 : 5
            return track.missedFrames > limit
        }

        return tracks.filter { $0.isConfirmed && $0.missedFrames == 0 }
    }

    private func apply(measurement m: Measurement, to track: inout Track, now: Date) {
        let boxAlpha: CGFloat = 0.45
        track.boundingBox = CGRect(
            x: track.boundingBox.minX + (m.boundingBox.minX - track.boundingBox.minX) * boxAlpha,
            y: track.boundingBox.minY + (m.boundingBox.minY - track.boundingBox.minY) * boxAlpha,
            width: track.boundingBox.width + (m.boundingBox.width - track.boundingBox.width) * boxAlpha,
            height: track.boundingBox.height + (m.boundingBox.height - track.boundingBox.height) * boxAlpha
        )
        track.bearingDegrees += (m.bearingDegrees - track.bearingDegrees) * 0.5
        track.confidence = max(m.confidence, track.confidence * 0.9)
        track.framesSeen += 1
        track.missedFrames = 0
        if let h = m.hazardType { track.hazardType = h }

        // Majority label vote
        track.labelVotes[m.label, default: 0] += 1
        if let winner = track.labelVotes.max(by: { $0.value < $1.value }) {
            track.label = winner.key
        }

        // Distance + closing speed (only from measured LiDAR pairs)
        if let newDist = m.distanceMeters {
            if let old = track.distanceMeters {
                track.distanceMeters = old + (newDist - old) * 0.5
            } else {
                track.distanceMeters = newDist
            }
            if m.distanceIsMeasured, let last = track.lastMeasuredDistance {
                let dt = Float(now.timeIntervalSince(last.at))
                if dt > 0.1 {
                    let speed = (last.value - newDist) / dt
                    track.closingSpeed += (speed - track.closingSpeed) * 0.4
                }
            }
            if m.distanceIsMeasured {
                track.lastMeasuredDistance = (newDist, now)
                track.distanceIsMeasured = true
            }
        }
    }

    nonisolated private static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
        let interArea = inter.width * inter.height
        let unionArea = a.width * a.height + b.width * b.height - interArea
        guard unionArea > 0 else { return 0 }
        return interArea / unionArea
    }
}
