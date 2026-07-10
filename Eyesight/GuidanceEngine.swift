//
//  GuidanceEngine.swift
//  Eyesight
//
//  Acts as LITERAL EYES for a blind person. This is not a GPS —
//  it's a human-like guide that narrates EVERYTHING:
//  - What's directly in front, left, right
//  - Every object it can see with distance
//  - Room/environment changes
//  - Approaching people, furniture, doors
//  - Path options ("you can go left or straight")
//  - Immediate danger interrupts ALWAYS
//  - Surface awareness (stairs, drop-offs, curbs)
//

import ARKit
import Combine
import Foundation

@MainActor
final class GuidanceEngine: ObservableObject {

    @Published private(set) var currentPhrase: String = ""
    @Published private(set) var hazardLevel: HazardLevel = .safe
    @Published private(set) var direction: Direction = .center
    @Published var guidanceMode: GuidanceMode = .standard
    @Published var verbosity: Float = 0.5

    // Target Tracking (Explorer Mode)
    @Published private(set) var activeTarget: String? = nil
    private var lastTargetSeenTime: Date = .distantPast
    private var targetDistance: Float? = nil

    // Hold-to-Scan
    @Published private(set) var isScanning: Bool = false
    private var scanTask: Task<Void, Never>?

    private let speechManager: SpeechManager
    private let hapticsManager: HapticsManager

    // State tracking
    private var previousHazard: HazardLevel = .safe
    private var previousDirection: Direction = .center
    private var previousDropOff: Bool = false
    private var previousStairs: Bool = false
    private var previousHeadHazard: Bool = false
    private var announcedDanger: Bool = false
    private var announcedPersonNearby: Bool = false
    private var stairWarningCount: Int = 0
    private var isIndoors: Bool = false
    private var previousRoomIndoors: Bool? = nil

    // Object awareness (narrate everything)
    private var announcedObjectLabels: [String: Date] = [:] // label -> last announced time
    private var previousObjectSet: Set<String> = [] // Track what was visible last frame
    private var previousPersonCount: Int = 0
    private var lastEnvironmentNarration: Date = .distantPast

    // Motion + Room awareness
    private var isUserMoving: Bool = false
    private var currentRoom: SceneContextEngine.RoomType = .unknown
    private var previousRoom: SceneContextEngine.RoomType = .unknown

    // Hand-task intelligence
    private var lastHandNearObject: String? = nil
    private var handTaskAnnounced: Set<String> = []

    // Speech variation
    private var phraseIndex: [String: Int] = [:]  // Track which variant we used last

    // MARK: - Speech Variety (never repeat the same phrase)

    private func varied(_ key: String, _ options: [String]) -> String {
        let idx = (phraseIndex[key, default: -1] + 1) % options.count
        phraseIndex[key] = idx
        return options[idx]
    }

    private func objectPhrase(_ label: String, _ dir: String, _ ft: Int) -> String {
        return varied("obj_\(label)", [
            "\(label.capitalized) \(dir), \(ft) feet.",
            "There's a \(label) \(dir), about \(ft) feet away.",
            "I see a \(label) to your \(dir), \(ft) feet.",
            "\(label.capitalized) detected \(dir), \(ft) feet out.",
            "\(label.capitalized) \(dir) at \(ft) feet."
        ])
    }

    private func personPhrase(_ dir: String, _ dist: String) -> String {
        return varied("person", [
            "Person \(dir), \(dist).",
            "Someone \(dir), \(dist).",
            "There's a person \(dir), about \(dist).",
            "I see someone \(dir), \(dist) away.",
            "Person detected \(dir), \(dist)."
        ])
    }

    private func closePersonPhrase(_ dir: String) -> String {
        return varied("close_person", [
            "Someone very close \(dir). Watch out.",
            "Person right \(dir). Be careful.",
            "Heads up, someone's very close \(dir).",
            "Careful, person right \(dir).",
            "Watch it, someone's close \(dir)."
        ])
    }

    private func dangerPhrase(_ who: String, _ dir: String) -> String {
        return varied("danger", [
            "Stop. \(who) directly \(dir).",
            "Careful! \(who) right \(dir).",
            "Watch out. \(who) \(dir), very close.",
            "Hold on. \(who) blocking \(dir).",
            "Stop! \(who) right in front of you \(dir)."
        ])
    }

    // Cooldowns
    private var lastAnnounced: [String: Date] = [:]
    private var lastGlobalSpeech: Date = .distantPast
    private var currentTrackingState: TrackingState = .normal
    private var lastTrackingWarning: Date = .distantPast

    init(speechManager: SpeechManager, hapticsManager: HapticsManager) {
        self.speechManager = speechManager
        self.hapticsManager = hapticsManager
    }

    // MARK: - Cooldown

    private func cooldown(for key: String) -> TimeInterval {
        switch key {
        case "stairs":       return 3.0   // AGGRESSIVE — life safety
        case "dropOff":      return 3.0   // AGGRESSIVE — life safety
        case "danger":       return 3.0   // AGGRESSIVE
        case "vehicle":      return 3.0   // AGGRESSIVE — cars can kill
        case "curb":         return 5.0   // Trip hazard
        case "road_context":  return 12.0
        case "street_obstacle": return 6.0
        case "person":       return 6.0
        case "navigation":   return 5.0
        case "door":         return 8.0
        case "multipath":    return 12.0
        case "newObject":    return 6.0   // New object entering view
        case "object":       return 8.0   // Less spam for objects
        case "text":         return 12.0
        case "environment":  return 15.0  // Room/environment change
        case "approaching":  return 5.0   // Getting closer to something
        case "target":       return 6.0
        case "target_lost":  return 10.0
        case "hand_touch":   return 5.0
        case "clear":        return 20.0  // Much less "path is clear" spam
        case "handTask":     return 10.0
        case "room_change":  return 15.0  // Don't spam room changes
        case "roomTask":     return 20.0  // Room tasks are one-time guidance
        default:             return 8.0
        }
    }

    private func canSpeak(_ key: String) -> Bool {
        let now = Date()
        // For life-threatening situations, ALWAYS allow speech
        if key == "stairs" || key == "dropOff" || key == "danger" || key == "vehicle" {
            if let last = lastAnnounced[key],
               now.timeIntervalSince(last) < cooldown(for: key) {
                return false
            }
            return true
        }
        // SMART THROTTLING: When standing still, speak much less
        // When still: 5s gap (way less spam). When moving: 2s gap.
        let globalGap: TimeInterval = isUserMoving ? 2.0 : 5.0
        if now.timeIntervalSince(lastGlobalSpeech) < globalGap { return false }
        if let last = lastAnnounced[key],
           now.timeIntervalSince(last) < cooldown(for: key) {
            return false
        }
        return true
    }

    private func didSpeak(_ key: String) {
        lastAnnounced[key] = Date()
        lastGlobalSpeech = Date()
    }

    // MARK: - LiDAR Mesh Navigation

    func processMeshResult(_ mesh: SceneMeshAnalyzer.MeshResult, visionContext: [SceneObject]) {
        let newHazard = DistanceThreshold.hazardLevel(for: mesh.nearestObstacleDistance)
        self.hazardLevel = newHazard
        self.direction = mesh.safestDirection
        self.isIndoors = mesh.isIndoors

        hapticsManager.updateHazard(newHazard)
        hapticsManager.updateDistance(mesh.nearestObstacleDistance)

        // STAIRS — ALWAYS INTERRUPT, ALWAYS WARN
        //  Require high confidence to avoid false alarms
        if mesh.stairsDetected && mesh.stairConfidence > 0.5 {
            if !previousStairs || canSpeak("stairs") {
                let type = mesh.stairsGoingDown ? "Stairs going down" : "Stairs"
                let dist = mesh.stairDistance.map { "\(Int($0 * 3.28)) feet" } ?? "very close"
                hapticsManager.playHazardPattern(mesh.stairsGoingDown ? .stairsDown : .stairs)
                say("Stop. \(type), \(dist) ahead. Use the railing.", interrupt: true)
                didSpeak("stairs")
                stairWarningCount += 1
                previousStairs = true
                previousHazard = newHazard
                return
            }
        } else {
            previousStairs = false
            stairWarningCount = 0
        }

        // DROP-OFF — WARN ONLY WITH HIGH CONFIDENCE
        //  Requires 5-frame confirmation + 60cm+ drop from SceneMeshAnalyzer
        if mesh.dropOffDetected && mesh.dropOffConfidence > 0.6 {
            if !previousDropOff || canSpeak("dropOff") {
                hapticsManager.playHazardPattern(.dropOff)
                say("Stop. Drop off ahead. Do not step forward.", interrupt: true)
                didSpeak("dropOff")
                previousDropOff = true
                previousHazard = newHazard
                return
            }
        } else { previousDropOff = false }

        // HEAD-LEVEL HAZARD — CAN NOT BE FELT BY CANE
        if mesh.headLevelHazardDetected, let hazardDist = mesh.headLevelHazardDistance {
            if !previousHeadHazard || canSpeak("headHazard") {
                let distDesc = "\(Int(hazardDist * 3.28)) feet"
                hapticsManager.playHazardPattern(.obstacle)
                say("Stop. Head-level obstacle ahead, \(distDesc). Duck or go around.", interrupt: true)
                didSpeak("headHazard")
                previousHeadHazard = true
                previousHazard = newHazard
                return
            }
        } else { previousHeadHazard = false }

        // OBSTACLE VERY CLOSE
        if newHazard == .danger && !announcedDanger {
            let who = identifyObstacle(meshFeatures: mesh.features, vision: visionContext)
            hapticsManager.playHazardPattern(.obstacle)
            say(dangerPhrase(who, direction.spokenDirection), interrupt: true)
            didSpeak("danger")
            announcedDanger = true
            previousHazard = newHazard
            return
        }
        if newHazard != .danger { announcedDanger = false }

        // VEHICLES & ROAD HAZARDS — CAN KILL
        narrateOutdoorHazards(visionContext)

        // TARGET TRACKING
        if let target = activeTarget {
            trackTarget(target, in: visionContext, hazard: newHazard)
        }

        // PEOPLE AWARENESS
        narratePeople(visionContext)

        // NAVIGATION — TELL THEM WHERE TO GO
        if self.direction != previousDirection && self.direction != .center && canSpeak("navigation") {
            say("\(self.direction.walkCommand).")
            didSpeak("navigation")
        }

        // Path just cleared — reassure them
        if newHazard == .safe && previousHazard != .safe && canSpeak("navigation") {
            say("Clear ahead. Go straight.")
            didSpeak("navigation")
        }

        // CLEAR SPACE (Reassurance)
        if newHazard == .safe {
            let clearDist = mesh.forwardClearDistance
            let noObstaclesNearby = !mesh.features.contains { 
                $0.distance < 3.0 && ($0.classification == .wall || $0.classification == .door || $0.classification == .table || $0.classification == .seat) 
            }
            
            if clearDist == .infinity || (clearDist > 4.0 && noObstaclesNearby) {
                if canSpeak("clear") {
                    say("Wide open space. Nothing around you.")
                    didSpeak("clear")
                }
            } else if clearDist > 3.0 && clearDist != .infinity {
                if canSpeak("clear") {
                    let ft = Int(clearDist * 3.28)
                    say("Clear ahead for \(ft) feet.")
                    didSpeak("clear")
                }
            }
        }

        // MULTI-PATH OPTIONS
        if newHazard == .safe && canSpeak("multipath") {
            let clearDirs = findClearDirections(mesh.features)
            if clearDirs.count >= 2 {
                let named = clearDirs.prefix(3).map { $0.walkCommand.lowercased() }
                if named.count == 2 {
                    say("You can \(named[0]) or \(named[1]).")
                } else if named.count >= 3 {
                    say("You can \(named[0]), \(named[1]), or \(named[2]).")
                }
                didSpeak("multipath")
            }
        }

        // ROOM FEATURES — DOORS, FURNITURE
        narrateRoomFeatures(mesh.features)

        // EVERY OBJECT IN VIEW — BE THEIR EYES
        narrateVisibleObjects(visionContext)

        // ENVIRONMENT CHANGES
        if previousRoomIndoors != isIndoors {
            if canSpeak("room_change") {
                say(isIndoors ? "You've moved indoors." : "You're now outside.")
                didSpeak("room_change")
            }
            previousRoomIndoors = isIndoors
        }

        previousHazard = newHazard
        previousDirection = self.direction
    }

    // MARK: - Vision Fallback (No LiDAR)

    func processVisionResult(objects: [SceneObject], hazard: HazardLevel, direction: Direction, isVisionMode: Bool) {
        let newHazard = hazard
        
        // Only let Vision dictate pathfinding and haptic danger levels if we are explicitly in Vision Mode
        // Otherwise (LiDAR Depth mode), we just narrate the objects but don't hijack the navigation arrow
        if isVisionMode {
            self.hazardLevel = newHazard
            self.direction = direction
            hapticsManager.updateHazard(newHazard)
        }

        // Target tracking
        if let target = activeTarget {
            trackTarget(target, in: objects, hazard: newHazard)
        }

        // Drop-off from vision
        if let _ = objects.first(where: { $0.hazardType == .dropOff }) {
            if !previousDropOff || canSpeak("dropOff") {
                hapticsManager.playHazardPattern(.dropOff)
                say("Stop. Drop off ahead.", interrupt: true)
                didSpeak("dropOff")
                previousDropOff = true
                previousHazard = newHazard
                return
            }
        } else { previousDropOff = false }

        // Stairs from vision
        if let stairs = objects.first(where: { $0.hazardType == .stairs || $0.hazardType == .stairsDown }) {
            if !previousStairs || canSpeak("stairs") {
                hapticsManager.playHazardPattern(stairs.hazardType ?? .stairs)
                say("Stop. Stairs ahead.", interrupt: true)
                didSpeak("stairs")
                previousStairs = true
                previousHazard = newHazard
                return
            }
        } else { previousStairs = false }

        // Danger
        if newHazard == .danger && !announcedDanger {
            let who = objects.first?.label.capitalized ?? "Obstacle"
            hapticsManager.playHazardPattern(.obstacle)
            say("Stop. \(who) directly \(direction.spokenDirection).", interrupt: true)
            didSpeak("danger")
            announcedDanger = true
            previousHazard = newHazard
            return
        }
        if newHazard != .danger { announcedDanger = false }

        // People
        narratePeople(objects)

        // Outdoor hazards (vehicles, curbs, etc)
        narrateOutdoorHazards(objects)

        // Navigation
        if self.direction != previousDirection && self.direction != .center && canSpeak("navigation") {
            say("\(self.direction.walkCommand).")
            didSpeak("navigation")
        }

        // Objects — be their eyes
        narrateVisibleObjects(objects)

        previousHazard = newHazard
        previousDirection = direction
    }

    
    // MARK: - Narrate People (detailed)

    private func narratePeople(_ objects: [SceneObject]) {
        let people = objects.filter { $0.category == .person && $0.label != "hand" }
        let count = people.count

        // Person count changed
        if count != previousPersonCount && count > 0 && canSpeak("person") {
            if count == 1, let p = people.first {
                let dist = p.estimatedFeet.map { "\(Int($0)) feet" } ?? "nearby"
                let close = (p.estimatedFeet ?? 30) < 5
                if close {
                    say(closePersonPhrase(p.region.spokenDirection))
                } else {
                    say(personPhrase(p.region.spokenDirection, dist))
                }
            } else {
                let nearest = people.min(by: { ($0.estimatedFeet ?? 100) < ($1.estimatedFeet ?? 100) })
                let dist = nearest?.estimatedFeet.map { "\(Int($0)) feet" } ?? ""
                say(varied("people_group", [
                    "\(count) people around you. Nearest \(nearest?.region.spokenDirection ?? "ahead")\(dist.isEmpty ? "" : ", \(dist)").",
                    "I see \(count) people nearby. Closest one \(nearest?.region.spokenDirection ?? "ahead").",
                    "There are \(count) people around. Watch for the one \(nearest?.region.spokenDirection ?? "ahead")."
                ]))
            }
            didSpeak("person")
            previousPersonCount = count
        }

        // Person very close and approaching
        if let closest = people.first(where: { ($0.estimatedFeet ?? 30) < 4 }) {
            if !announcedPersonNearby && canSpeak("approaching") {
                say(closePersonPhrase(closest.region.spokenDirection))
                didSpeak("approaching")
                announcedPersonNearby = true
            }
        } else {
            announcedPersonNearby = false
        }

        if count == 0 { previousPersonCount = 0 }
    }

    // MARK: - Narrate Room Features (LiDAR mesh)

    private func narrateRoomFeatures(_ features: [SceneMeshAnalyzer.RoomFeature]) {
        let nearby = features.filter { $0.distance < 4.0 }
            .sorted { $0.distance < $1.distance }

        // Doors — critical for blind navigation
        if let door = nearby.first(where: { $0.classification == .door }) {
            let key = "door_\(door.direction.rawValue)"
            if canSpeak(key) {
                let ft = Int(door.distance * 3.28)
                say("Door \(door.direction.spokenDirection), \(ft) feet.")
                didSpeak(key)
            }
        }

        // Tables — trip hazard
        if let table = nearby.first(where: { $0.classification == .table }) {
            let key = "table_\(table.direction.rawValue)"
            if canSpeak(key) {
                let ft = Int(table.distance * 3.28)
                say("Table \(table.direction.spokenDirection), \(ft) feet. Watch your legs.")
                didSpeak(key)
            }
        }

        // Chairs/seats — trip hazard
        if let seat = nearby.first(where: { $0.classification == .seat && $0.distance < 2.0 }) {
            let key = "seat_\(seat.direction.rawValue)"
            if canSpeak(key) {
                let ft = Int(seat.distance * 3.28)
                say("Chair or seat \(seat.direction.spokenDirection), \(ft) feet.")
                didSpeak(key)
            }
        }

        // Windows — orientation context
        if let window = nearby.first(where: { $0.classification == .window }) {
            let key = "window_\(window.direction.rawValue)"
            if canSpeak(key) {
                say("Window \(window.direction.spokenDirection).")
                didSpeak(key)
            }
        }

        // Walls — announce when approaching (within 2.5m / 8ft)
        if let wall = nearby.first(where: { $0.classification == .wall && $0.distance < 2.5 }) {
            let key = "wall_close"
            if canSpeak(key) {
                let ft = Int(wall.distance * 3.28)
                say("Wall \(wall.direction.spokenDirection), \(ft) feet.")
                didSpeak(key)
            }
        }
    }

    // MARK: - Narrate Visible Objects (AI Vision)

    private func narrateVisibleObjects(_ objects: [SceneObject]) {
        // Filter to objects that have at least 0.10 confidence to match VisionAnalyzer
        let meaningful = objects.filter {
            $0.category == .scene &&
            $0.confidence >= 0.10 &&
            $0.label.lowercased() != "hand"  // Hands handled separately
        }

        let currentLabels = Set(meaningful.map { $0.label.lowercased() })
        let now = Date()

        // HAND INTELLIGENCE
        // Detect MY hand near objects and provide task-specific guidance
        let hands = objects.filter { $0.label.lowercased() == "hand" }
        if let hand = hands.first {
            narrateHandTask(hand: hand, nearbyObjects: objects)
        }

        // Find NEW objects that just appeared in the scene
        let reAnnounceInterval: TimeInterval = isUserMoving ? 20.0 : 60.0
        let maxPerCycle = isUserMoving ? 2 : 1

        let newObjects = meaningful.filter { obj in
            let label = obj.label.lowercased()
            if let lastTime = announcedObjectLabels[label] {
                return now.timeIntervalSince(lastTime) > reAnnounceInterval
            }
            return true
        }

        // Announce new objects with VARIED phrasing
        for obj in newObjects.prefix(maxPerCycle) {
            let label = obj.label.lowercased()
            if canSpeak("newObject") {
                if let ft = obj.estimatedFeet {
                    say(objectPhrase(label, obj.region.spokenDirection, Int(ft)))
                } else {
                    say(varied("obj_norange", [
                        "\(obj.label.capitalized) \(obj.region.spokenDirection).",
                        "I see a \(obj.label) \(obj.region.spokenDirection).",
                        "There's a \(obj.label) to your \(obj.region.spokenDirection).",
                        "\(obj.label.capitalized) detected \(obj.region.spokenDirection)."
                    ]))
                }
                didSpeak("newObject")
                announcedObjectLabels[label] = now
            }
        }

        // Also announce TEXT that's visible — read signs for them
        let textObjects = objects.filter { $0.category == .text && !$0.label.isEmpty }
        for text in textObjects.prefix(1) {
            let key = "text_\(text.label.prefix(10))"
            if canSpeak(key) {
                say(varied("text_read", [
                    "I can read: \"\(text.label)\".",
                    "There's text that says \"\(text.label)\".",
                    "Sign reads: \"\(text.label)\".",
                    "I see written: \"\(text.label)\"."
                ]))
                didSpeak(key)
            }
        }

        previousObjectSet = currentLabels

        // Periodically clean up old announcements
        if announcedObjectLabels.count > 30 {
            announcedObjectLabels = announcedObjectLabels.filter {
                now.timeIntervalSince($0.value) < 30.0
            }
        }
    }

    // MARK: - Hand-Task Intelligence

    private static let doorLabels: Set<String> = [
        "door", "door handle", "doorknob", "handle", "door_handle"
    ]
    private static let switchLabels: Set<String> = [
        "light switch", "switch", "button", "power button", "elevator button"
    ]
    private static let faucetLabels: Set<String> = [
        "faucet", "tap", "sink", "water"
    ]
    private static let containerLabels: Set<String> = [
        "drawer", "cabinet", "refrigerator", "fridge", "microwave", "oven",
        "washing machine", "dryer", "dishwasher"
    ]

    private func narrateHandTask(hand: SceneObject, nearbyObjects: [SceneObject]) {
        // Find objects close to the hand (overlapping or nearby bounding boxes)
        let handBox = hand.boundingBox
        guard handBox != .zero else { return }

        // Look for objects whose bounding box is near the hand
        let nearHand = nearbyObjects.filter { obj in
            obj.label.lowercased() != "hand" &&
            obj.category == .scene &&
            obj.boundingBox != .zero &&
            obj.boundingBox.intersects(handBox.insetBy(dx: -0.08, dy: -0.08))
        }

        guard let target = nearHand.first else {
            lastHandNearObject = nil
            return
        }

        let label = target.label.lowercased()
        let handKey = "hand_\(label)"

        // Don't repeat hand guidance for the same object within 15 seconds
        guard canSpeak(handKey) else { return }
        guard lastHandNearObject != label else { return }

        lastHandNearObject = label

        // Context-specific hand guidance
        if Self.doorLabels.contains(label) {
            say(varied("hand_door", [
                "Your hand is near the door. Push forward or pull to open.",
                "That's the door handle. Turn and push.",
                "You've found the door. Grip the handle and push.",
                "Door handle right there. Twist and push forward."
            ]))
        } else if Self.switchLabels.contains(label) {
            say(varied("hand_switch", [
                "Your hand is on a switch. Flip it up or down.",
                "That's a switch. Toggle it.",
                "Found the switch. Flip it.",
                "Light switch right there. Press it."
            ]))
        } else if Self.faucetLabels.contains(label) {
            say(varied("hand_faucet", [
                "That's the faucet. Turn the handle to start water.",
                "You've found the tap. Twist to turn on.",
                "Faucet right there. Turn the knob."
            ]))
        } else if Self.containerLabels.contains(label) {
            say(varied("hand_container", [
                "Your hand is on the \(label). Pull to open.",
                "That's the \(label). Pull the handle toward you.",
                "Found the \(label). Grip and pull."
            ]))
        } else if label.contains("cup") || label.contains("mug") || label.contains("glass") || label.contains("bottle") {
            say(varied("hand_drink", [
                "Your hand is near a \(label). Careful, it might have liquid.",
                "That's a \(label). Grip it gently.",
                "\(label.capitalized) right there. Pick it up carefully."
            ]))
        } else if label.contains("phone") || label.contains("remote") || label.contains("mouse") {
            say(varied("hand_device", [
                "Your hand is on the \(label). Pick it up.",
                "That's your \(label). Got it.",
                "Found the \(label) right there."
            ]))
        } else {
            say(varied("hand_generic", [
                "Your hand is touching the \(label).",
                "That's a \(label) right there.",
                "You've found the \(label).",
                "\(label.capitalized) right under your hand."
            ]))
        }
        didSpeak(handKey)
    }

    // MARK: - Narrate Outdoor Hazards (vehicles, curbs, road context)

    private static let vehicleLabels: Set<String> = [
        "car", "sports car", "truck", "bus", "school bus", "taxi",
        "ambulance", "motorcycle", "scooter", "vehicle", "van"
    ]

    private static let bicycleLabels: Set<String> = [
        "bicycle", "bike", "skateboard", "scooter"
    ]

    private static let streetObstacleLabels: Set<String> = [
        "pole", "lamp post", "bollard", "fire hydrant", "traffic cone",
        "barricade", "parking meter", "trash can", "mailbox", "bench"
    ]

    private static let roadContextLabels: Set<String> = [
        "road", "crosswalk", "sidewalk", "traffic light", "stop sign",
        "street sign"
    ]

    private func narrateOutdoorHazards(_ objects: [SceneObject]) {
        // VEHICLES — LIFE THREATENING, ALWAYS INTERRUPT
        let vehicles = objects.filter { obj in
            let label = obj.label.lowercased()
            return Self.vehicleLabels.contains(label) || obj.hazardType == .movingHazard
        }

        for vehicle in vehicles.prefix(2) {
            let label = vehicle.label
            let dist = vehicle.estimatedFeet ?? 30
            let dir = vehicle.region.spokenDirection

            if dist < 15 && canSpeak("vehicle") {
                if dist < 6 {
                    hapticsManager.playHazardPattern(.movingHazard)
                    say("Danger! \(label) \(dir), very close! Stop!", interrupt: true)
                } else if dist < 10 {
                    hapticsManager.playHazardPattern(.movingHazard)
                    say("\(label.capitalized) approaching \(dir), \(Int(dist)) feet. Be careful.", interrupt: true)
                } else {
                    say("\(label.capitalized) \(dir), \(Int(dist)) feet away.")
                }
                didSpeak("vehicle")
            }
        }

        // BICYCLES — Fast-moving, quieter
        let bikes = objects.filter { obj in
            Self.bicycleLabels.contains(obj.label.lowercased())
        }
        for bike in bikes.prefix(1) {
            let dist = bike.estimatedFeet ?? 20
            if dist < 12 && canSpeak("vehicle") {
                say("\(bike.label.capitalized) \(bike.region.spokenDirection), \(Int(dist)) feet. Watch out.", interrupt: dist < 6)
                didSpeak("vehicle")
            }
        }

        // CURBS — Trip/fall hazard
        let curbs = objects.filter { $0.hazardType == .curb }
        for curb in curbs.prefix(1) {
            if canSpeak("curb") {
                let dist = curb.estimatedFeet.map { "\(Int($0)) feet" } ?? "close"
                say("Curb \(curb.region.spokenDirection), \(dist). Step carefully.")
                didSpeak("curb")
            }
        }

        // STREET OBSTACLES — Poles, hydrants, benches
        let streetObs = objects.filter { obj in
            Self.streetObstacleLabels.contains(obj.label.lowercased()) &&
            (obj.estimatedFeet ?? 30) < 10
        }
        for obs in streetObs.prefix(2) {
            let key = "street_\(obs.label.lowercased())"
            if canSpeak(key) {
                let dist = obs.estimatedFeet.map { "\(Int($0)) feet" } ?? "nearby"
                say("\(obs.label.capitalized) \(obs.region.spokenDirection), \(dist).")
                didSpeak(key)
            }
        }

        // ROAD CONTEXT — Crosswalk, sidewalk, traffic lights
        let context = objects.filter { obj in
            Self.roadContextLabels.contains(obj.label.lowercased())
        }
        for ctx in context.prefix(1) {
            let key = "road_\(ctx.label.lowercased())"
            if canSpeak(key) {
                switch ctx.label.lowercased() {
                case "crosswalk":
                    say("Crosswalk \(ctx.region.spokenDirection). Listen for traffic before crossing.")
                case "traffic light":
                    say("Traffic light \(ctx.region.spokenDirection).")
                case "stop sign":
                    say("Stop sign \(ctx.region.spokenDirection). Intersection area.")
                case "road":
                    say("Road surface detected. Stay on the sidewalk if possible.")
                case "sidewalk":
                    say("You're on the sidewalk.")
                default:
                    say("\(ctx.label.capitalized) \(ctx.region.spokenDirection).")
                }
                didSpeak(key)
            }
        }

        // WET SURFACES / PUDDLES
        let wet = objects.filter { obj in
            let l = obj.label.lowercased()
            return l.contains("puddle") || l.contains("wet")
        }
        for w in wet.prefix(1) {
            let key = "wet_\(w.label.lowercased())"
            if canSpeak(key) {
                say("Wet surface \(w.region.spokenDirection). Walk carefully.")
                didSpeak(key)
            }
        }
    }

    // MARK: - Target Tracking

    private func trackTarget(_ target: String, in objects: [SceneObject], hazard: HazardLevel) {
        if let found = objects.first(where: { $0.label.lowercased().contains(target) }) {
            lastTargetSeenTime = Date()
            targetDistance = found.estimatedFeet

            // Steer towards target if safe
            if hazard == .safe {
                self.direction = found.region
            }

            if canSpeak("target") {
                let distDesc = found.estimatedFeet.map { "\(Int($0)) feet" } ?? "ahead"
                say("Your \(target) is \(found.region.spokenDirection), \(distDesc).")
                didSpeak("target")
            }
        } else if Date().timeIntervalSince(lastTargetSeenTime) > 10.0 && canSpeak("target_lost") {
            say("Lost sight of \(target). Keep looking around.")
            didSpeak("target_lost")
            didSpeak("target")
        }

        // Hand touching target
        if let hand = objects.first(where: { $0.label == "hand" }),
           let obj = objects.first(where: { $0.label.lowercased().contains(target) }) {
            if hand.boundingBox.intersects(obj.boundingBox) {
                if canSpeak("hand_touch") {
                    say("Your hand is on the \(target).")
                    didSpeak("hand_touch")
                    clearTarget()
                }
            }
        }
    }

    // MARK: - Multi-Path Detection

    private func findClearDirections(_ features: [SceneMeshAnalyzer.RoomFeature]) -> [Direction] {
        var blocked: Set<Direction> = []
        for f in features {
            if f.classification != .floor && f.classification != .ceiling && f.distance < 2.0 {
                blocked.insert(f.direction)
            }
        }
        return Direction.allCases.filter { !blocked.contains($0) }
    }

    // MARK: - Hold to Scan (360° sweep narration)

    func startScan(worldObjects: [WorldObject]) {
        guard !isScanning else { return }
        isScanning = true

        scanTask = Task { [weak self] in
            guard let self = self else { return }

            let directions: [Direction] = [.farLeft, .left, .center, .right, .farRight]
            let dirLabels = ["On your left", "Slightly left", "Straight ahead", "Slightly right", "On your right"]

            for (i, dir) in directions.enumerated() {
                guard !Task.isCancelled else { break }
                let objectsInDir = worldObjects.filter { $0.direction == dir }

                if objectsInDir.isEmpty {
                    self.say("\(dirLabels[i]): clear.")
                } else {
                    let descs = objectsInDir.prefix(3).map { obj -> String in
                        let d = obj.distanceFeet.map { "\(Int($0)) feet" } ?? ""
                        return "\(obj.label) \(d)".trimmingCharacters(in: .whitespaces)
                    }
                    self.say("\(dirLabels[i]): \(descs.joined(separator: ", ")).")
                }

                try? await Task.sleep(for: .seconds(2.0))
            }

            self.say("Scan complete.")
            self.isScanning = false
        }
    }

    func stopScan() {
        scanTask?.cancel()
        isScanning = false
    }

    // MARK: - Motion & Room Context

    func updateUserMotion(isMoving: Bool) {
        isUserMoving = isMoving
    }

    func updateRoomContext(_ room: SceneContextEngine.RoomType) {
        currentRoom = room
        narrateRoomChange()
    }

    private func narrateRoomChange() {
        guard currentRoom != previousRoom && currentRoom != .unknown else { return }
        guard canSpeak("room_change") else { return }

        let roomName = currentRoom.rawValue
        let roomPhrases = [
            "You're now in the \(roomName).",
            "Looks like the \(roomName).",
            "This is the \(roomName).",
            "You've entered the \(roomName).",
            "I can tell this is the \(roomName)."
        ]
        let idx = (phraseIndex["roomEntry", default: -1] + 1) % roomPhrases.count
        phraseIndex["roomEntry"] = idx
        var phrase = roomPhrases[idx]

        // Add contextual room tips (rotate through them)
        let tips = currentRoom.contextHints
        if !tips.isEmpty {
            let tipIndex = Int(Date().timeIntervalSince1970) % tips.count
            phrase += " \(tips[tipIndex])."
        }

        say(phrase)
        didSpeak("room_change")
        previousRoom = currentRoom

        // Provide room-specific task guidance after a short delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.provideRoomTaskGuidance()
        }
    }

    // MARK: - Room-Task Intelligence

    private func provideRoomTaskGuidance() {
        guard canSpeak("roomTask") else { return }

        let guidance: String? = {
            switch currentRoom {
            case .bedroom:
                let tips = [
                    "If you're in bed, swing your legs to the right side. The floor should be about two feet below you. Slide forward slowly until your feet touch the ground, then stand up carefully.",
                    "The door out of the bedroom is usually ahead or to your left. Walk slowly with your hand out in front of you to find it.",
                    "If you need clothes, the closet is typically along one of the walls. Feel for sliding doors or a handle at chest height.",
                    "Your phone or alarm might be on a nightstand. Reach to your left or right, feeling for a flat surface about elbow height."
                ]
                return tips[Int(Date().timeIntervalSince1970) % tips.count]

            case .bathroom:
                let tips = [
                    "Be careful, the floor could be wet and slippery. Step slowly, feeling with your feet.",
                    "The sink is usually right ahead when you walk in. Feel for a counter at waist height, the faucet handles should be on top.",
                    "The toilet is typically to your left or right. Feel the wall for orientation and reach out to find it.",
                    "For the shower, feel along the wall for a curtain or glass door. The faucet knob should be at chest height inside."
                ]
                return tips[Int(Date().timeIntervalSince1970) % tips.count]

            case .kitchen:
                let tips = [
                    "Kitchen countertops are at waist height. Slide your hand along the edge carefully — there may be sharp objects.",
                    "The fridge is usually the large flat surface. Feel for the handle at about shoulder height and pull.",
                    "The sink is often in front of a window. Follow the counter edge to find it. Faucet lever is on top.",
                    "Be cautious of hot surfaces. If you hear the stove or oven running, keep your hands well away from the back of the counter."
                ]
                return tips[Int(Date().timeIntervalSince1970) % tips.count]

            case .hallway:
                let tips = [
                    "You're in a hallway. The path should be straight ahead. Keep one hand lightly touching the wall on your right for orientation.",
                    "Doorways are along the sides. Feel for door frames as you walk. They'll be indented openings in the wall.",
                    "Walk slowly and listen for echoes — they'll tell you how far away the walls are."
                ]
                return tips[Int(Date().timeIntervalSince1970) % tips.count]

            case .livingRoom:
                let tips = [
                    "Living rooms have obstacles like sofas, coffee tables, and side tables. Walk carefully with your hand out.",
                    "The TV is usually against the far wall. Follow the wall to orient yourself.",
                    "If you need to sit down, feel for the sofa. It's usually the largest piece of furniture, facing the TV."
                ]
                return tips[Int(Date().timeIntervalSince1970) % tips.count]

            case .office:
                let tips = [
                    "Your desk should be the main surface in the room. Walk forward slowly and feel for the edge at waist height.",
                    "The chair is usually in front of or near the desk. Feel for the back of the chair before sitting.",
                    "Cables and wires might be on the floor near the desk. Step carefully."
                ]
                return tips[Int(Date().timeIntervalSince1970) % tips.count]

            case .outdoor:
                let tips = [
                    "You're outside. Listen carefully for traffic before moving. Cars and bikes can approach quickly.",
                    "Feel for the sidewalk edge with your feet. The road is typically lower than the curb by about six inches.",
                    "Use sounds to navigate — traffic noise tells you where the road is. Building echoes tell you where structures are."
                ]
                return tips[Int(Date().timeIntervalSince1970) % tips.count]

            case .store:
                let tips = [
                    "Shelves and displays are on both sides. Walk down the center of the aisle.",
                    "Checkout counters are usually near the entrance. Listen for beeping sounds.",
                    "If you need help, say excuse me — store staff are usually nearby."
                ]
                return tips[Int(Date().timeIntervalSince1970) % tips.count]

            case .restaurant:
                let tips = [
                    "Tables and chairs fill the space. Walk very slowly — chair legs stick out into walkways.",
                    "A host or server should be near the entrance. Speak up and ask for assistance to your table."
                ]
                return tips[Int(Date().timeIntervalSince1970) % tips.count]

            case .stairwell:
                return "You're near stairs. Feel for the handrail — it should be on the wall to your right. Count the steps as you go. Most stairways have 12 to 15 steps per flight."

            case .elevator:
                return "You're at an elevator. The button panel is usually on the right wall at waist height. The bottom button is typically the lobby. Listen for the chime when doors open."

            case .vehicle:
                return "You're near or inside a vehicle. The door handle is at hip height. If getting in, feel for the roof edge first, duck your head, then sit down."

            case .unknown:
                return nil
            }
        }()

        if let guidance = guidance {
            say(guidance)
            didSpeak("roomTask")
        }
    }

    // MARK: - Tracking State

    func updateTrackingState(_ state: TrackingState) {
        currentTrackingState = state
        let now = Date()

        if !state.isReliable && now.timeIntervalSince(lastTrackingWarning) > 20 {
            switch state {
            case .limited(let reason):
                say("My vision is limited. \(reason). Move slowly.")
                lastTrackingWarning = now
            case .notAvailable:
                say("I've lost my vision. Stop and stay still until I recover.")
                lastTrackingWarning = now
                hapticsManager.playHazardPattern(.obstacle)
            case .normal:
                break
            }
        }
    }

    // MARK: - Control

    func announceStart(mode: EngineMode) {
        let modeDesc: String
        switch guidanceMode {
        case .minimal:     modeDesc = "Hazard warnings only."
        case .standard:    modeDesc = "I'll be your eyes."
        case .exploratory: modeDesc = "Full scene description mode."
        }
        let engineDesc = mode == .depth ? "LiDAR depth sensing active." : "Camera vision active."
        say("\(engineDesc) \(modeDesc)", interrupt: true)
    }

    func announceStop() {
        say("Paused.", interrupt: true)
        hapticsManager.stop()
        hazardLevel = .safe
    }

    func announceMode() {
        say("\(guidanceMode.rawValue) mode.", interrupt: true)
    }

    // MARK: - Target Tracking Control

    func setTarget(_ target: String) {
        activeTarget = target.lowercased()
        lastTargetSeenTime = Date()
        say("Looking for \(target). I'll guide you to it.", interrupt: true)

        if guidanceMode != .exploratory {
            guidanceMode = .exploratory
        }
    }

    func clearTarget() {
        if activeTarget != nil {
            say("Target cleared.", interrupt: true)
            activeTarget = nil
            targetDistance = nil
        }
    }

    func reset() {
        currentPhrase = ""; hazardLevel = .safe; direction = .center
        previousHazard = .safe; previousDirection = .center
        previousDropOff = false; previousStairs = false; previousHeadHazard = false
        announcedDanger = false; announcedPersonNearby = false
        stairWarningCount = 0; isIndoors = false
        previousRoomIndoors = nil; previousPersonCount = 0
        announcedObjectLabels.removeAll()
        previousObjectSet.removeAll()
        lastAnnounced.removeAll()
        lastGlobalSpeech = .distantPast
        lastEnvironmentNarration = .distantPast
        currentTrackingState = .normal
        lastTrackingWarning = .distantPast
        hapticsManager.stop()
        stopScan()
    }

    // MARK: - Helpers

    private func identifyObstacle(meshFeatures: [SceneMeshAnalyzer.RoomFeature], vision: [SceneObject]) -> String {
        if vision.contains(where: { $0.category == .person && $0.label != "hand" }) {
            return "Person"
        }
        if let closest = meshFeatures.min(by: { $0.distance < $1.distance }) {
            return meshString(for: closest.classification)
        }
        return "Obstacle"
    }

    private func meshString(for classification: ARMeshClassification) -> String {
        switch classification {
        case .wall: return "Wall"
        case .floor: return "Floor"
        case .ceiling: return "Ceiling"
        case .table: return "Table"
        case .seat: return "Chair"
        case .window: return "Window"
        case .door: return "Door"
        case .none: fallthrough
        @unknown default: return "Obstacle"
        }
    }

    private func say(_ phrase: String, interrupt: Bool = false) {
        currentPhrase = phrase
        speechManager.speak(phrase, interrupt: interrupt)
    }
}
