//
//  VisionAnalyzer.swift
//  Eyesight
//
//  On-device scene understanding. Works on ALL iPhones (no LiDAR required).
//  Estimates distance from object bounding box sizes when depth data
//  is unavailable. 100% offline. Enhanced with object tracking,
//  stair/curb edge detection, and on-demand OCR.
//

import Combine
import CoreImage
import UIKit
import Vision

// MARK: - SceneObject

struct SceneObject: Identifiable, Sendable {
    let id = UUID()
    let label: String
    let confidence: Float
    let region: Direction
    let boundingBox: CGRect
    let category: ObjectCategory
    let estimatedFeet: Float?
    let hazardType: HazardType?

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

// MARK: - VisionAnalyzer

@MainActor
final class VisionAnalyzer: ObservableObject {

    private var processInterval: TimeInterval = 0.4
    private var lastProcessTime: Date = .distantPast
    private var isProcessing = false

    @Published private(set) var sceneObjects: [SceneObject] = []
    @Published private(set) var primaryCallout: String = ""
    @Published private(set) var detectedText: String = ""
    @Published private(set) var sceneDescription: String = ""
    @Published private(set) var estimatedHazard: HazardLevel = .safe
    @Published private(set) var estimatedDirection: Direction = .center
    @Published private(set) var personCount: Int = 0
    @Published private(set) var objectSummary: String = ""
    @Published private(set) var liveNarration: String = ""
    @Published private(set) var estimatedNearestFeet: Float = .infinity

    // Object tracking
    private var trackedObservations: [UUID: VNDetectedObjectObservation] = [:]

    // On-demand OCR
    var ocrEnabled: Bool = true

    // Dynamic quality
    var thermalThrottle: Int = 1  // multiply frame skip

    // Stair/rectangle detection state
    @Published private(set) var rectanglesDetected: Int = 0
    @Published private(set) var stairLikeEdges: Bool = false

    // Label map — 120+ everyday objects for comprehensive detection
    nonisolated private static let labelMap: [String: String] = [
        // 🚗 Vehicles & Traffic
        "car": "car", "sports_car": "sports car", "truck": "truck",
        "bus": "bus", "school_bus": "school bus", "taxi": "taxi",
        "ambulance": "ambulance", "motorcycle": "motorcycle", "bicycle": "bicycle",
        "scooter": "scooter", "skateboard": "skateboard", "train": "train",
        "boat": "boat", "airplane": "airplane", "helicopter": "helicopter",
        "traffic_light": "traffic light", "stop_sign": "stop sign",
        "street_sign": "street sign", "parking_meter": "parking meter",
        "fire_hydrant": "fire hydrant", "crosswalk": "crosswalk",
        "sidewalk": "sidewalk", "road": "road", "vehicle": "vehicle",
        "van": "van", "pickup": "pickup truck", "suv": "SUV",
        "tractor": "tractor", "forklift": "forklift",

        // 🏢 Buildings & Infrastructure
        "building": "building", "house": "house", "skyscraper": "tall building",
        "door": "door", "window": "window", "wall": "wall",
        "staircase": "stairs", "escalator": "escalator", "elevator": "elevator",
        "fence": "fence", "gate": "gate", "bridge": "bridge",
        "tunnel": "tunnel", "handrail": "handrail", "ceiling": "ceiling",
        "floor": "floor", "roof": "roof", "pillar": "pillar",
        "column": "column", "arch": "arch", "balcony": "balcony",

        // 🌳 Outdoor & Nature
        "tree": "tree", "bench": "bench", "lamp_post": "lamp post",
        "sign": "sign", "mailbox": "mailbox", "trash_can": "trash can",
        "park": "park", "garden": "garden", "fountain": "fountain",
        "statue": "statue", "playground": "playground", "rock": "rock",
        "stone": "stone", "plant": "plant", "bush": "bush",
        "hedge": "hedge", "lawn": "lawn", "path": "path",
        "driveway": "driveway", "garage": "garage", "porch": "porch",
        "deck": "deck", "patio": "patio", "pool": "pool",
        "swing": "swing", "slide": "slide", "tent": "tent",
        "fire_pit": "fire pit", "grill": "grill", "bbq": "barbecue",
        "mountain": "mountain", "beach": "beach", "sand": "sand",
        "water": "water", "river": "river", "lake": "lake",

        // 🛋️ Furniture & Home
        "chair": "chair",
        "table": "table", "dining_table": "table", "coffee_table": "coffee table",
        "desk": "desk", "shelf": "shelf", "bookshelf": "bookshelf",
        "cabinet": "cabinet", "dresser": "dresser", "nightstand": "nightstand",
        "wardrobe": "wardrobe", "closet": "closet", "stool": "stool",
        "carpet": "carpet", "rug": "rug", "curtain": "curtain", "blind": "blinds",
        "mirror": "mirror", "lamp": "lamp", "clock": "clock",
        "chandelier": "light fixture", "fan": "ceiling fan",
        "vase": "vase", "picture_frame": "picture frame",
        "painting": "painting", "poster": "poster", "art": "art",
        "cushion": "cushion", "pillow": "pillow", "blanket": "blanket",
        "sheet": "sheet", "comforter": "comforter", "mattress": "mattress",
        "piano": "piano", "guitar": "guitar", "drum": "drum",

        // 💻 Electronics & Devices
        "laptop_computer": "laptop",
        "computer_monitor": "monitor", "keyboard": "keyboard",
        "phone": "phone", "cell_phone": "phone", "smartphone": "phone",
        "cellular_telephone": "phone", "tablet": "tablet",
        "television": "TV", "tv_monitor": "TV", "screen": "screen",
        "speaker": "speaker", "camera": "camera",
        "remote_control": "remote", "printer": "printer",
        "headphones": "headphones", "earphones": "earphones",
        "mouse": "mouse", "charger": "charger", "cable": "cable",
        "cord": "cord", "adapter": "adapter", "power_strip": "power strip",
        "router": "router", "modem": "modem", "game_controller": "game controller",
        "joystick": "joystick", "usb": "USB drive", "hard_drive": "hard drive",
        "webcam": "webcam", "microphone": "microphone", "projector": "projector",
        "calculator": "calculator", "smartwatch": "smartwatch",
        "laptop": "laptop", "computer": "computer", "desktop": "desktop computer", "monitor": "monitor",

        // 🛋️ Significant Furniture & Recreation
        "sofa": "sofa", "couch": "couch", "armchair": "armchair",
        "bed": "bed", "massage_chair": "massage chair",
        "pool_table": "pool table", "billiards": "pool table", "ping_pong_table": "ping pong table",

        // 🍳 Kitchen & Appliances
        "refrigerator": "fridge", "fridge": "fridge", "oven": "oven",
        "stove": "stove", "microwave": "microwave", "microwave_oven": "microwave",
        "sink": "sink", "dishwasher": "dishwasher", "toaster": "toaster",
        "blender": "blender", "coffee_maker": "coffee maker",
        "kettle": "kettle", "mixer": "mixer", "food_processor": "food processor",
        "pot": "pot", "pan": "pan", "skillet": "skillet",
        "cutting_board": "cutting board", "whisk": "whisk",
        "spatula": "spatula", "ladle": "ladle", "grater": "grater",
        "peeler": "peeler", "colander": "colander", "tongs": "tongs",

        // 🍔 Food & Drink
        "bottle": "bottle", "water_bottle": "water bottle", "cup": "cup",
        "plate": "plate", "bowl": "bowl", "glass": "glass",
        "mug": "mug", "can": "can", "jar": "jar",
        "wine_glass": "wine glass", "fork": "fork", "knife": "knife",
        "spoon": "spoon", "chopsticks": "chopsticks", "straw": "straw",
        "pizza": "pizza", "sandwich": "sandwich", "cake": "cake",
        "burger": "burger", "hamburger": "hamburger", "hot_dog": "hot dog",
        "fries": "fries", "salad": "salad", "soup": "soup",
        "bread": "bread", "fruit": "fruit", "vegetable": "vegetable",
        "meat": "meat", "cheese": "cheese", "egg": "egg",
        "cereal": "cereal", "snack": "snack", "candy": "candy",
        "chocolate": "chocolate", "ice_cream": "ice cream",
        "cookie": "cookie", "chips": "chips", "apple": "apple",
        "banana": "banana", "orange": "orange", "donut": "donut",

        // 🎒 Personal Items & Clothing
        "book": "book", "magazine": "magazine", "newspaper": "newspaper",
        "backpack": "backpack", "handbag": "bag", "purse": "purse",
        "suitcase": "suitcase", "luggage": "luggage", "briefcase": "briefcase",
        "umbrella": "umbrella", "sunglasses": "sunglasses", "glasses": "glasses",
        "hat": "hat", "cap": "cap", "helmet": "helmet",
        "shoe": "shoe", "boot": "boot", "sneaker": "sneaker",
        "watch": "watch", "cane": "cane", "keys": "keys",
        "wallet": "wallet", "ring": "ring", "necklace": "necklace",
        "shirt": "shirt", "t_shirt": "t-shirt", "pants": "pants",
        "jeans": "jeans", "shorts": "shorts", "dress": "dress",
        "skirt": "skirt", "jacket": "jacket", "coat": "coat",
        "sweater": "sweater", "sock": "sock", "glove": "glove",

        // 🛁 Bathroom & Cleaning
        "toilet": "toilet", "bathtub": "bathtub", "shower": "shower",
        "towel": "towel", "soap": "soap", "toothbrush": "toothbrush",
        "toothpaste": "toothpaste", "shampoo": "shampoo", "lotion": "lotion",
        "toilet_paper": "toilet paper", "tissue": "tissue", "napkin": "napkin",
        "sponge": "sponge", "detergent": "detergent", "spray_bottle": "spray bottle",
        "trash_bag": "trash bag", "recycling_bin": "recycling bin",
        "laundry_basket": "laundry basket", "iron": "iron", "hanger": "hanger",
        "vacuum": "vacuum cleaner", "mop": "mop", "broom": "broom",
        "dustpan": "dustpan", "bucket": "bucket",

        // 🩺 Medical & Safety
        "wheelchair": "wheelchair", "walker": "walker", "crutch": "crutch",
        "cane_stick": "white cane", "hearing_aid": "hearing aid",
        "pills": "pills", "medicine": "medicine", "syringe": "syringe",
        "bandage": "bandage", "first_aid_kit": "first aid kit",
        "fire_extinguisher": "fire extinguisher",

        // 🐶 Animals
        "dog": "dog", "cat": "cat", "bird": "bird",
        "horse": "horse", "cow": "cow", "sheep": "sheep",
        "pig": "pig", "chicken": "chicken", "duck": "duck",
        "bear": "bear", "deer": "deer", "elephant": "elephant",
        "giraffe": "giraffe", "zebra": "zebra", "lion": "lion",

        // ⚽ Sports & Hobby
        "ball": "ball", "tennis_racket": "tennis racket",
        "baseball_bat": "baseball bat", "frisbee": "frisbee",
        "surfboard": "surfboard",
        "snowboard": "snowboard", "skis": "skis",
        "kites": "kite", "dumbbell": "dumbbell",
        "weights": "weights", "treadmill": "treadmill",

        // 🛠️ Tools & Hardware
        "hammer": "hammer", "screwdriver": "screwdriver", "wrench": "wrench",
        "pliers": "pliers", "drill": "drill", "saw": "saw",
        "nails": "nails", "screws": "screws", "nut": "nut",
        "bolt": "bolt", "tape_measure": "tape measure", "level": "level",
        "ladder": "ladder", "flashlight": "flashlight", "battery": "battery",
        "rope": "rope", "chain": "chain", "wire": "wire",

        // ⚠️ Hazard-related
        "pole": "pole", "bollard": "bollard",
        "cone": "traffic cone", "barricade": "barricade",
        "manhole": "manhole cover", "grate": "grate",
        "puddle": "puddle", "curb": "curb",
        "ramp": "ramp", "wet_floor": "wet floor sign",

        // 🧑 Body parts & Actions
        "hand": "hand", "arm": "arm", "finger": "finger",
        "face": "face", "leg": "leg", "foot": "foot",

        // 🚪 Handles & Controls
        "door_handle": "door handle", "doorknob": "door handle",
        "handle": "handle", "knob": "knob",
        "light_switch": "light switch", "power_switch": "switch",
        "faucet": "faucet", "tap": "tap",
        "drawer": "drawer", "lever": "lever"
    ]

    // Labels to IGNORE — these are abstract concepts, not physical objects
    // Everything NOT in this list gets detected and announced
    nonisolated private static let ignoredLabels: Set<String> = [
        // Meta / abstract
        "no_person", "abstract", "texture", "pattern", "material",
        "color", "light", "shadow", "blurry", "dark", "bright",
        "close_up", "screenshot", "selfie", "photo", "indoor",
        "outdoor", "sky", "nature", "background", "foreground",
        // Scene-level (not individual objects)
        "room", "space", "area", "place", "scene", "view",
        "landscape", "cityscape", "panorama",
        // Quality descriptors
        "vintage", "retro", "modern", "minimalist", "professional",
        "artistic", "elegant", "rustic", "industrial",
        // Visual properties (not useful for blind users)
        "symmetry", "reflection", "silhouette", "contrast",
        "gradient", "monochrome", "black_and_white", "colorful",
        "horizontal", "vertical", "diagonal", "geometric",
        // Broad Taxonomy / Hypernyms
        "structure", "conveyance", "wood_processed", "portal",
        "building", "vehicle", "furniture", "appliance", "container",
        "electronic_device", "instrument", "tool", "vessel", "food",
        // Too generic
        "object", "thing", "item", "stuff", "misc",
        "decoration", "ornament", "display", "text",
        // Architectural/Surface (handled by Mesh, don't need boxes)
        "floor", "wall", "ceiling", "carpet", "window", "doorway",
        "pavement", "sidewalk", "ground", "road", "street", "grass", "dirt",
        // Small clutter and office items (insignificant)
        "pencil", "pen", "marker", "crayon", "eraser", "ruler", "paper", "envelope", "folder",
        "notebook", "binder", "stapler", "tape", "clip", "post_it", "scissors", "wrapper",
        "candle", "money", "coin", "card", "tag", "sticker", "piece_of_paper", "tissue", "napkin",
        "bag", "box", "container", "basket", "crate", "carton"
    ]

    // Hazard keywords for scene classification
    nonisolated private static let hazardKeywords: Set<String> = [
        "staircase", "stairs", "curb", "ledge", "cliff", "hole",
        "construction", "barrier", "puddle", "wet_floor",
        "manhole", "grate", "bollard", "barricade", "cone",
        "fire_hydrant", "pole", "ramp", "slope",
        "caution", "warning", "danger", "wet", "slippery",
    ]

    // MARK: - Process

    func processFrame(_ pixelBuffer: CVPixelBuffer) {
        let now = Date()
        let effectiveInterval = processInterval * Double(thermalThrottle)
        guard now.timeIntervalSince(lastProcessTime) >= effectiveInterval,
              !isProcessing else { return }

        isProcessing = true
        lastProcessTime = now

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let doOCR = ocrEnabled
        Task.detached { [weak self] in
            guard let self = self else { return }
            let results = await self.analyze(ciImage, includeOCR: doOCR)
            await MainActor.run {
                self.handleResults(results)
                self.isProcessing = false
            }
        }
    }

    func reset() {
        sceneObjects = []; primaryCallout = ""; detectedText = ""
        sceneDescription = ""; estimatedHazard = .safe
        estimatedDirection = .center; personCount = 0
        objectSummary = ""; liveNarration = ""; isProcessing = false
        estimatedNearestFeet = .infinity
        trackedObservations.removeAll()
        rectanglesDetected = 0; stairLikeEdges = false
    }

    // MARK: - Analysis

    nonisolated private func analyze(_ image: CIImage, includeOCR: Bool) async -> [SceneObject] {
        var objects: [SceneObject] = []

        let handler = VNImageRequestHandler(ciImage: image, orientation: .up, options: [:])

        // Requests
        let personReq = VNDetectHumanRectanglesRequest()
        personReq.upperBodyOnly = false

        let faceReq = VNDetectFaceRectanglesRequest()

        let classifyReq = VNClassifyImageRequest()

        // Hand tracking for interactions
        let handReq = VNDetectHumanHandPoseRequest()
        handReq.maximumHandCount = 1

        // Rectangle detection for stair edges
        let rectReq = VNDetectRectanglesRequest()
        rectReq.minimumAspectRatio = 0.3
        rectReq.maximumAspectRatio = 1.0
        rectReq.minimumSize = 0.1
        rectReq.maximumObservations = 10

        var requests: [VNRequest] = [personReq, faceReq, classifyReq, handReq, rectReq]

        // OCR only if enabled
        if includeOCR {
            let textReq = VNRecognizeTextRequest()
            textReq.recognitionLevel = .fast
            textReq.usesLanguageCorrection = true
            requests.append(textReq)
        }

        do {
            try handler.perform(requests)

            // People — estimate distance from bounding box height
            if let results = personReq.results {
                for obs in results where obs.confidence > 0.55 {
                    let dir = Direction.from(boxCenterX: obs.boundingBox.midX)
                    let height = obs.boundingBox.height
                    let estimatedFt = Self.estimatePersonDistance(boxHeight: height)

                    let prox: String
                    if estimatedFt < 3 { prox = "very close" }
                    else if estimatedFt < 6 { prox = "nearby" }
                    else if estimatedFt < 12 { prox = "" }
                    else { prox = "far" }

                    let hazard: HazardType? = estimatedFt < 4 ? .movingHazard : nil

                    objects.append(SceneObject(
                        label: prox.isEmpty ? "person" : "person \(prox)",
                        confidence: obs.confidence, region: dir,
                        boundingBox: obs.boundingBox, category: .person,
                        estimatedFeet: estimatedFt,
                        hazardType: hazard
                    ))
                }
            }

            // Faces
            if let results = faceReq.results {
                for obs in results {
                    objects.append(SceneObject(
                        label: "face",
                        confidence: obs.confidence,
                        region: Direction.from(boxCenterX: obs.boundingBox.midX),
                        boundingBox: obs.boundingBox, category: .person,
                        estimatedFeet: nil,
                        hazardType: nil
                    ))
                }
            }

            // Text (OCR)
            if includeOCR {
                let textResults = requests.compactMap { $0 as? VNRecognizeTextRequest }.first?.results
                if let results = textResults {
                    for obs in results {
                        guard let c = obs.topCandidates(1).first,
                              c.confidence > 0.65 else { continue }
                        let text = c.string.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard text.count >= 3, text.count <= 40,
                              !text.contains("<"), !text.contains("{"),
                              !text.contains("//"), !text.contains("http"),
                              isReadable(text) else { continue }

                        objects.append(SceneObject(
                            label: text, confidence: c.confidence,
                            region: Direction.from(boxCenterX: obs.boundingBox.midX),
                            boundingBox: obs.boundingBox, category: .text,
                            estimatedFeet: nil,
                            hazardType: nil
                        ))
                    }
                }
            }

            // Scene classification — DETECT EVERYTHING
            // Apple's Vision classifier has 1000+ labels. We accept ALL of them.
            // Known objects get friendly names from labelMap, unknown ones get
            // auto-cleaned names (underscores → spaces). This means literally
            // anything Vision can see gets detected and announced.
            if let results = classifyReq.results {
                let detectable = results.filter { obs in
                    obs.confidence >= 0.15 && !Self.isIgnored(obs.identifier)
                }
                .prefix(25)  // Up to 25 objects per frame

                for obs in detectable {
                    let cleanLabel = Self.clean(obs.identifier)
                    let isHazard = Self.hazardKeywords.contains(obs.identifier.lowercased())
                    let hazardType = Self.classifySceneHazard(obs.identifier)

                    objects.append(SceneObject(
                        label: cleanLabel,
                        confidence: obs.confidence, region: .center,
                        boundingBox: .zero,
                        category: isHazard ? .hazard : .scene,
                        estimatedFeet: nil,
                        hazardType: hazardType
                    ))
                }
            }

            // Animal detection with bounding boxes (dogs, cats on sidewalks)
            let animalReq = VNRecognizeAnimalsRequest()
            try? handler.perform([animalReq])
            if let animals = animalReq.results {
                for obs in animals where obs.confidence > 0.4 {
                    let label = obs.labels.first?.identifier ?? "animal"
                    let estimatedFt = Self.estimateDistanceFromRectSize(obs.boundingBox)

                    objects.append(SceneObject(
                        label: label.lowercased(),
                        confidence: obs.confidence,
                        region: Direction.from(boxCenterX: obs.boundingBox.midX),
                        boundingBox: obs.boundingBox,
                        category: .scene,
                        estimatedFeet: estimatedFt,
                        hazardType: nil
                    ))
                }
            }

            // Hand detection
            if let results = handReq.results {
                for obs in results {
                    // Extract hand bounding box from joints
                    if let joints = try? obs.recognizedPoints(.all) {
                        let xs = joints.values.map { $0.location.x }
                        let ys = joints.values.map { $0.location.y }
                        guard let minX = xs.min(), let maxX = xs.max(),
                              let minY = ys.min(), let maxY = ys.max() else { continue }
                        
                        // Convert Vision flipped Y coordinate back
                        let handBox = CGRect(
                            x: minX,
                            y: 1.0 - maxY,
                            width: maxX - minX,
                            height: maxY - minY
                        )
                        
                        // Infer distance from bounding box size (bigger = closer)
                        let estimatedFt = Self.estimateDistanceFromRectSize(handBox)

                        objects.append(SceneObject(
                            label: "hand",
                            confidence: obs.confidence,
                            region: Direction.from(boxCenterX: handBox.midX),
                            boundingBox: handBox,
                            category: .person, // Treated as person category for priority
                            estimatedFeet: estimatedFt,
                            hazardType: nil
                        ))
                    }
                }
            }

            // Rectangle detection — DISABLED
            // 2D rectangle detection is fundamentally unreliable for stairs.
            // Floor tiles, shelves, baseboards all trigger false positives.
            // Stair detection is handled by SceneMeshAnalyzer using 3D mesh data.
            // VisionAnalyzer only reports stairs if the AI classifier says "staircase".

        } catch { /* non-fatal */ }

        return objects
    }

    /// Estimate person distance from bounding box height
    nonisolated private static func estimatePersonDistance(boxHeight: CGFloat) -> Float {
        if boxHeight <= 0.01 { return 30 }
        let estimated = Float(2.5 / boxHeight)
        return max(1, min(estimated, 30))
    }

    /// Estimate distance from rectangle size in frame
    nonisolated private static func estimateDistanceFromRectSize(_ box: CGRect) -> Float {
        let area = Float(box.width * box.height)
        if area <= 0.001 { return 20 }
        return max(2, min(Float(0.5 / area), 25))
    }

    /// Classify scene label to HazardType
    nonisolated private static func classifySceneHazard(_ identifier: String) -> HazardType? {
        let lower = identifier.lowercased()
        // Stairs / Escalators
        if lower.contains("stair") || lower.contains("escalat") { return .stairs }
        // Curbs / Ledges
        if lower.contains("curb") || lower.contains("ledge") { return .curb }
        // Drop-offs
        if lower.contains("cliff") || lower.contains("hole") || lower.contains("pit") { return .dropOff }
        // Construction / Barriers
        if lower.contains("construction") || lower.contains("barrier") || lower.contains("barricade") { return .obstacle }
        // VEHICLES — MOVING HAZARD (critical for outdoor)
        if lower.contains("car") || lower.contains("truck") || lower.contains("bus") ||
           lower.contains("taxi") || lower.contains("ambulance") || lower.contains("van") ||
           lower.contains("vehicle") || lower.contains("motorcycle") || lower.contains("scooter") { return .movingHazard }
        // Bicycles — moving hazard
        if lower.contains("bicycle") || lower.contains("bike") || lower.contains("skateboard") { return .movingHazard }
        // Street obstacles you can walk into
        if lower.contains("pole") || lower.contains("bollard") || lower.contains("hydrant") ||
           lower.contains("cone") || lower.contains("parking_meter") { return .obstacle }
        // Wet/slippery surfaces
        if lower.contains("puddle") || lower.contains("wet") || lower.contains("slippery") { return .obstacle }
        return nil
    }

    // MARK: - Handle Results

    private func handleResults(_ objects: [SceneObject]) {
        let sorted = objects.sorted { a, b in
            if a.category.priority != b.category.priority { return a.category.priority > b.category.priority }
            return a.confidence > b.confidence
        }

        self.sceneObjects = sorted
        // Filter out hands/body parts from person count — MY hand is not a person!
        let bodyParts: Set<String> = ["hand", "arm", "finger"]
        personCount = sorted.filter { $0.category == .person && !bodyParts.contains($0.label.lowercased()) }.count
        detectedText = sorted.first(where: { $0.category == .text })?.label ?? ""

        // Stair edge info — only from AI classifier, not rectangles
        rectanglesDetected = sorted.filter { $0.hazardType == .stairs }.count
        stairLikeEdges = false  // Disabled rectangle-based detection

        // Estimated nearest distance
        let personDistances = sorted.compactMap { $0.estimatedFeet }
        estimatedNearestFeet = personDistances.min() ?? .infinity

        // Narration
        var parts: [String] = []

        // Hazards first
        for h in sorted.filter({ $0.category == .hazard }).prefix(2) {
            let dist = h.estimatedFeet.map { "~\(Int($0))ft" } ?? ""
            parts.append("⚠ \(h.label) \(dist)".trimmingCharacters(in: .whitespaces))
        }

        for p in sorted.filter({ $0.category == .person }).prefix(2) {
            if let ft = p.estimatedFeet {
                parts.append("\(p.label), ~\(Int(ft))ft")
            } else {
                parts.append(p.label)
            }
        }
        for s in sorted.filter({ $0.category == .scene }).prefix(3) {
            parts.append(s.label)
        }
        if let t = sorted.first(where: { $0.category == .text }) {
            parts.append("\"\(t.label)\"")
        }

        let narration = parts.isEmpty ? "" : parts.joined(separator: " · ")
        objectSummary = narration; sceneDescription = narration; liveNarration = narration

        if let primary = sorted.first {
            primaryCallout = primary.label

            // Hazard from hazard objects or proximity
            if sorted.contains(where: { $0.category == .hazard }) {
                estimatedHazard = .warn
            } else if estimatedNearestFeet < 5 {
                estimatedHazard = .warn
            } else {
                estimatedHazard = .safe
            }

            // Safe direction is away from the primary obstacle
            estimatedDirection = primary.region.opposite
        } else {
            primaryCallout = ""; estimatedHazard = .safe; estimatedDirection = .center
        }
    }

    // MARK: - Helpers

    nonisolated private func isReadable(_ text: String) -> Bool {
        let good = text.filter { $0.isLetter || $0.isNumber || $0.isWhitespace }.count
        return Double(good) / Double(max(text.count, 1)) > 0.7
    }

    nonisolated private static func isIgnored(_ id: String) -> Bool {
        let l = id.lowercased()
        return ignoredLabels.contains(l) || l.hasPrefix("no_") || l.count < 3
    }

    nonisolated private static func clean(_ id: String) -> String {
        let l = id.lowercased()
        if let m = labelMap[l] { return m }
        if let m = labelMap[id] { return m }
        return id.replacingOccurrences(of: "_", with: " ").lowercased()
    }
}
