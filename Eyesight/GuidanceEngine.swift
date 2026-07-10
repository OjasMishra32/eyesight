//
//  GuidanceEngine.swift
//  Eyesight
//
//  The arbitration brain. Every perception source submits candidate
//  callouts; one gate decides what is worth the user's ears right now.
//
//  Grammar is fixed and terse — "<what>, <clock>, <distance>[, motion]" —
//  because a blind user parses a learned pattern at 3× speech rate,
//  and randomized "natural" phrasing is noise. "Stop." prefixes only
//  genuine can't-proceed events. No chatter, no lectures, no filler.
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

    // Target find mode
    @Published private(set) var activeTarget: String? = nil
    private var targetLastSeen: Date = .distantPast
    private var targetLostAnnounced = false

    // Sweep scan
    @Published private(set) var isScanning: Bool = false
    private var scanTask: Task<Void, Never>?

    private let speechManager: SpeechManager
    private let hapticsManager: HapticsManager

    // MARK: - State

    private var isUserMoving = false
    private var lastDepthField: DepthField = .empty
    private var meshNearest: Float = .infinity

    private var lastAnnounced: [String: Date] = [:]
    private var lastGlobalSpeech: Date = .distantPast
    private var lastHighSpeech: Date = .distantPast

    private var announcedTracks: [UUID: Date] = [:]
    private var approachAnnounced: Set<UUID> = []
    private var announcedTexts: [String: Date] = [:]
    private var previousPersonCount = 0
    private var wasBlocked = false
    private var lastClearReassurance: Date = .distantPast

    private var currentRoom: SceneContextEngine.RoomType = .unknown
    private var previousRoom: SceneContextEngine.RoomType = .unknown
    private var previousIndoors: Bool? = nil

    private var lastTrackingWarning: Date = .distantPast
    private var trackingWasLost = false

    init(speechManager: SpeechManager, hapticsManager: HapticsManager) {
        self.speechManager = speechManager
        self.hapticsManager = hapticsManager
    }

    // MARK: - Callout gate

    private struct Callout {
        let key: String
        let text: String
        let priority: SpeechPriority
        let score: Float
        var cooldown: TimeInterval = 6
    }

    /// One gate for everything: mode floor, per-key cooldown, global pacing.
    @discardableResult
    private func submit(_ c: Callout) -> Bool {
        let now = Date()

        if let last = lastAnnounced[c.key], now.timeIntervalSince(last) < c.cooldown {
            return false
        }

        if c.priority != .critical {
            guard c.score >= guidanceMode.scoreFloor else { return false }
            let gap: TimeInterval
            switch c.priority {
            case .high:   gap = 1.2
            case .normal: gap = isUserMoving ? 2.0 : 5.0
            case .low:    gap = isUserMoving ? 4.0 : 8.0
            default:      gap = 2.0
            }
            let sinceLast = c.priority == .high
                ? now.timeIntervalSince(lastHighSpeech)
                : now.timeIntervalSince(lastGlobalSpeech)
            guard sinceLast >= gap else { return false }
        }

        speechManager.speak(c.text, priority: c.priority, key: c.key)
        currentPhrase = c.text
        lastAnnounced[c.key] = now
        lastGlobalSpeech = now
        if c.priority >= .high { lastHighSpeech = now }
        return true
    }

    // MARK: - Grammar

    private func phrase(_ label: String,
                        clock: ClockDirection? = nil,
                        feet: Float? = nil,
                        suffix: String? = nil) -> String {
        var parts = [label.prefix(1).uppercased() + label.dropFirst()]
        if let clock, clock != .twelve { parts.append(clock.spoken) }
        else if clock == .twelve { parts.append("ahead") }
        if let feet { parts.append(Phrase.feet(feet)) }
        if let suffix { parts.append(suffix) }
        return parts.joined(separator: ", ") + "."
    }

    // MARK: - Depth field (fast loop — collision authority)

    func processDepthField(_ field: DepthField, visionContext: [SceneObject]) {
        lastDepthField = field

        // Hazard level: nearest of depth corridor and mesh.
        let nearest = min(field.nearestDistance, meshNearest)
        let newHazard = DistanceThreshold.hazardLevel(for: nearest)
        hazardLevel = newHazard
        hapticsManager.updateHazard(newHazard)
        hapticsManager.updateDistance(nearest)

        // Steering for the UI arrow: toward the gap when blocked.
        if newHazard != .safe, let gap = field.bestGapBearing {
            direction = Direction.from(bearingDegrees: gap)
        } else if activeTarget == nil {
            direction = .center
        }

        // CONFIRMED GROUND DROP — the one thing that must never be missed.
        if field.groundDropConfirmed, let dist = field.groundDropDistance {
            hapticsManager.playHazardPattern(.dropOff)
            submit(Callout(
                key: "dropoff",
                text: "Stop. Drop-off, \(Phrase.feet(meters: dist)).",
                priority: .critical, score: 1, cooldown: 3
            ))
        }

        // IMMINENT COLLISION — identify it if vision knows what it is.
        if field.imminentCollision {
            let who = identifyObstacle(atBearing: field.nearestBearing,
                                       distance: field.nearestDistance,
                                       in: visionContext) ?? "obstacle"
            let clock = ClockDirection(bearingDegrees: field.nearestBearing)
            var text = "Stop. \(who.prefix(1).uppercased() + who.dropFirst()), \(clock == .twelve ? "ahead" : clock.spoken)."
            if let gap = field.bestGapBearing, abs(gap - field.nearestBearing) > 20 {
                text += gap < 0 ? " Go left." : " Go right."
            }
            hapticsManager.playHazardPattern(.obstacle)
            submit(Callout(key: "collision", text: text,
                           priority: .critical, score: 1, cooldown: 2.5))
        }

        // HEAD-HEIGHT OBSTACLE — the cane can't feel these.
        if let headDist = field.headHeightDistance, headDist < 1.4 {
            hapticsManager.playHazardPattern(.headLevel)
            submit(Callout(
                key: "head",
                text: "Head height, \(Phrase.feet(meters: headDist)). Duck.",
                priority: .high, score: 0.9, cooldown: 4
            ))
        }

        // STEERING — blocked corridor with a clear gap to one side.
        if isUserMoving, newHazard == .warn,
           field.nearestDistance < 1.7, let gap = field.bestGapBearing, abs(gap) > 15 {
            let cmd = Direction.from(bearingDegrees: gap).walkCommand
            submit(Callout(key: "steer", text: "\(cmd).",
                           priority: .high, score: 0.8, cooldown: 3.5))
        }

        // CLEAR TRANSITIONS + walking reassurance. Silence is scary;
        // one word buys calm.
        let blocked = newHazard != .safe
        if wasBlocked && !blocked {
            submit(Callout(key: "clear", text: "Clear.",
                           priority: .normal, score: 0.6, cooldown: 6))
        } else if !blocked && isUserMoving,
                  Date().timeIntervalSince(lastClearReassurance) > 14 {
            let ahead = field.sectorDistances.count == 7
                ? min(field.sectorDistances[2], field.sectorDistances[3], field.sectorDistances[4])
                : field.nearestDistance
            if ahead > 3 {
                let text = ahead == .infinity ? "Clear." : "Clear, \(Phrase.feet(meters: min(ahead, 12)))."
                if submit(Callout(key: "clear", text: text,
                                  priority: .low, score: 0.5, cooldown: 12)) {
                    lastClearReassurance = Date()
                }
            }
        }
        wasBlocked = blocked
    }

    private func identifyObstacle(atBearing bearing: Float,
                                  distance: Float,
                                  in objects: [SceneObject]) -> String? {
        objects.first { obj in
            guard obj.label != "hand", obj.category != .text else { return false }
            guard abs(obj.bearingDegrees - bearing) < 18 else { return false }
            guard let d = obj.distanceMeters else { return false }
            return abs(d - distance) < 0.8
        }?.label
    }

    // MARK: - Mesh (structure: stairs, doors, walls, furniture)

    func processMeshResult(_ mesh: SceneMeshAnalyzer.MeshResult, visionContext: [SceneObject]) {
        meshNearest = mesh.nearestObstacleDistance

        // STAIRS — down is a stop; up is a heads-up.
        if mesh.stairsDetected && mesh.stairConfidence > 0.5 {
            let railSide = handrailSide(mesh.features)
            if mesh.stairsGoingDown {
                hapticsManager.playHazardPattern(.stairsDown)
                var text = "Stop. Stairs down"
                if let d = mesh.stairDistance { text += ", \(Phrase.feet(meters: d))" }
                text += "."
                if let railSide { text += " Handrail \(railSide)." }
                submit(Callout(key: "stairs", text: text,
                               priority: .critical, score: 1, cooldown: 5))
            } else {
                hapticsManager.playHazardPattern(.stairs)
                var text = "Stairs up"
                if let d = mesh.stairDistance { text += ", \(Phrase.feet(meters: d))" }
                text += "."
                if let railSide { text += " Handrail \(railSide)." }
                submit(Callout(key: "stairs", text: text,
                               priority: .high, score: 0.95, cooldown: 6))
            }
        }

        // MESH DROP-OFF — backs up the depth-field detector.
        if mesh.dropOffDetected && mesh.dropOffConfidence > 0.6 {
            hapticsManager.playHazardPattern(.dropOff)
            var text = "Stop. Drop-off"
            if let d = mesh.dropOffDistance { text += ", \(Phrase.feet(meters: d))" }
            submit(Callout(key: "dropoff", text: text + ".",
                           priority: .critical, score: 1, cooldown: 3))
        }

        let near = mesh.features.filter { $0.distance < 4.5 }.sorted { $0.distance < $1.distance }

        // DOORS — landmarks blind users actually navigate by.
        if let door = near.first(where: { $0.classification == .door }) {
            submit(Callout(
                key: "door:\(door.direction.rawValue)",
                text: phrase("door", clock: ClockDirection(direction: door.direction),
                             feet: door.distance * 3.28084),
                priority: .normal, score: 0.55, cooldown: 10
            ))
        }

        // WALL dead ahead while moving.
        if isUserMoving,
           let wall = near.first(where: { $0.classification == .wall && $0.direction == .center && $0.distance < 1.6 }) {
            submit(Callout(
                key: "wall",
                text: phrase("wall", clock: .twelve, feet: wall.distance * 3.28084),
                priority: .high, score: 0.7, cooldown: 6
            ))
        }

        // Furniture at shin/knee height inside two steps.
        if let hit = near.first(where: {
            ($0.classification == .table || $0.classification == .seat) && $0.distance < 1.5
        }) {
            let label = hit.classification == .table ? "table" : "chair"
            submit(Callout(
                key: "furn:\(label):\(hit.direction.rawValue)",
                text: phrase(label, clock: ClockDirection(direction: hit.direction),
                             feet: hit.distance * 3.28084),
                priority: .normal, score: 0.6, cooldown: 9
            ))
        }

        // Indoors/outdoors transition.
        if previousIndoors != mesh.isIndoors {
            if previousIndoors != nil {
                submit(Callout(key: "inout",
                               text: mesh.isIndoors ? "Indoors." : "Outside.",
                               priority: .normal, score: 0.5, cooldown: 15))
            }
            previousIndoors = mesh.isIndoors
        }
    }

    private func handrailSide(_ features: [SceneMeshAnalyzer.RoomFeature]) -> String? {
        let walls = features.filter { $0.classification == .wall && $0.distance < 2.5 }
        let leftCount = walls.filter { $0.direction == .left || $0.direction == .farLeft }.count
        let rightCount = walls.filter { $0.direction == .right || $0.direction == .farRight }.count
        if leftCount == 0 && rightCount == 0 { return nil }
        return rightCount >= leftCount ? "right" : "left"
    }

    // MARK: - Vision objects (identity: people, vehicles, things, signs)

    func processVisionObjects(_ objects: [SceneObject], isVisionMode: Bool) {
        let now = Date()

        if isVisionMode {
            // No LiDAR: vision distances drive hazard + haptics.
            let nearest = objects
                .filter { $0.category != .text && $0.label != "hand" }
                .compactMap(\.distanceMeters).min() ?? .infinity
            hazardLevel = DistanceThreshold.hazardLevel(for: nearest)
            hapticsManager.updateHazard(hazardLevel)
            hapticsManager.updateDistance(nearest)
        }

        // Target find mode gets first claim on the airtime.
        if let target = activeTarget {
            updateTarget(target, in: objects)
        }

        let people = objects.filter { $0.category == .person && $0.label != "hand" }

        // VEHICLES — anything wheeled inside 6 m.
        for vehicle in objects.filter({ $0.hazardType == .movingHazard && $0.category != .person }) {
            guard let d = vehicle.distanceMeters, d < 6 else { continue }
            let closing = vehicle.isApproaching
            if closing || d < 3 { hapticsManager.playHazardPattern(.movingHazard) }
            submit(Callout(
                key: "vehicle:\(vehicle.id)",
                text: phrase(vehicle.label, clock: vehicle.clock,
                             feet: d * 3.28084,
                             suffix: closing ? "closing" : nil),
                priority: closing || d < 3 ? .critical : .high,
                score: 0.95, cooldown: 4
            ))
        }

        // PEOPLE — new, close, or on a closing course.
        for person in people {
            let feet = person.estimatedFeet

            if person.isApproaching, let d = person.distanceMeters, d < 5,
               !approachAnnounced.contains(person.id) {
                approachAnnounced.insert(person.id)
                submit(Callout(
                    key: "approach:\(person.id)",
                    text: phrase("person", clock: person.clock, feet: feet, suffix: "closing"),
                    priority: .high, score: 0.85, cooldown: 4
                ))
                continue
            }

            if announcedTracks[person.id] == nil {
                announcedTracks[person.id] = now
                let close = (person.distanceMeters ?? 99) < 2.5
                submit(Callout(
                    key: "person:\(person.id)",
                    text: phrase("person", clock: person.clock, feet: feet),
                    priority: close ? .high : .normal,
                    score: close ? 0.8 : 0.6, cooldown: 5
                ))
            }
        }

        // Crowd summary when individuals would be spam.
        if people.count >= 3 && people.count != previousPersonCount {
            let nearestFt = people.compactMap(\.estimatedFeet).min()
            var text = "\(people.count) people ahead"
            if let nearestFt { text += ", nearest \(Phrase.feet(nearestFt))" }
            submit(Callout(key: "crowd", text: text + ".",
                           priority: .normal, score: 0.65, cooldown: 8))
        }
        previousPersonCount = people.count

        // OBJECTS — once per track. Close things in standard, everything in explore.
        for obj in objects where obj.category == .scene && obj.hazardType == nil {
            guard announcedTracks[obj.id] == nil else { continue }
            let meters = obj.distanceMeters
            let close = (meters ?? 99) < 2.5
            announcedTracks[obj.id] = now
            submit(Callout(
                key: "obj:\(obj.id)",
                text: phrase(obj.label, clock: obj.clock, feet: obj.estimatedFeet),
                priority: .normal,
                score: close ? 0.5 : 0.35, cooldown: 5
            ))
        }

        // SIGNS — read once per content.
        if let text = objects.first(where: { $0.category == .text })?.label {
            let key = text.lowercased()
            if announcedTexts[key] == nil || now.timeIntervalSince(announcedTexts[key]!) > 60 {
                if submit(Callout(key: "text:\(key.prefix(16))",
                                  text: "Sign: \(text).",
                                  priority: .normal, score: 0.5, cooldown: 20)) {
                    announcedTexts[key] = now
                }
            }
        }

        // Bounded memory.
        if announcedTracks.count > 60 {
            let cutoff = now.addingTimeInterval(-120)
            announcedTracks = announcedTracks.filter { $0.value > cutoff }
        }
        if announcedTexts.count > 30 {
            let cutoff = now.addingTimeInterval(-300)
            announcedTexts = announcedTexts.filter { $0.value > cutoff }
        }
    }

    // MARK: - Target find mode

    func setTarget(_ target: String) {
        activeTarget = target.lowercased()
        targetLastSeen = Date()
        targetLostAnnounced = false
        speechManager.speak("Finding \(target).", priority: .high, key: "target")
    }

    func clearTarget() {
        guard activeTarget != nil else { return }
        activeTarget = nil
        speechManager.speak("Search off.", priority: .high, key: "target")
        direction = .center
    }

    private func updateTarget(_ target: String, in objects: [SceneObject]) {
        guard let found = objects.first(where: {
            $0.label.lowercased().contains(target) && $0.category != .text
        }) else {
            if Date().timeIntervalSince(targetLastSeen) > 12, !targetLostAnnounced {
                targetLostAnnounced = true
                submit(Callout(key: "target-lost",
                               text: "Lost the \(target). Pan the phone slowly.",
                               priority: .high, score: 0.9, cooldown: 10))
            }
            return
        }

        targetLastSeen = Date()
        targetLostAnnounced = false

        // Steer the arrow at it whenever the path allows.
        if hazardLevel == .safe { direction = found.region }

        // Hand contact = success.
        if let hand = objects.first(where: { $0.label == "hand" }),
           hand.boundingBox.intersects(found.boundingBox.insetBy(dx: -0.04, dy: -0.04)) {
            speechManager.speak("Hand's on it.", priority: .high, key: "target")
            clearTarget()
            return
        }

        if let ft = found.estimatedFeet, ft < 2.5 {
            submit(Callout(key: "target-close",
                           text: "Within reach, \(found.clock.spoken).",
                           priority: .high, score: 0.9, cooldown: 3))
        } else {
            submit(Callout(
                key: "target-update",
                text: phrase(target, clock: found.clock, feet: found.estimatedFeet),
                priority: .high, score: 0.9, cooldown: 3.5
            ))
        }
    }

    // MARK: - Sweep scan

    func startScan(worldObjects: [WorldObject]) {
        guard !isScanning else { return }
        isScanning = true

        scanTask = Task { [weak self] in
            guard let self else { return }

            let sectors: [(Direction, String)] = [
                (.farLeft, "9 o'clock"), (.left, "10 o'clock"),
                (.center, "12 o'clock"),
                (.right, "2 o'clock"), (.farRight, "3 o'clock")
            ]

            for (dir, name) in sectors {
                guard !Task.isCancelled else { break }
                let inSector = worldObjects
                    .filter { $0.direction == dir }
                    .sorted { ($0.distanceMeters ?? 99) < ($1.distanceMeters ?? 99) }

                let text: String
                if inSector.isEmpty {
                    text = "\(name): clear."
                } else {
                    let items = inSector.prefix(3).map { obj -> String in
                        if let ft = obj.distanceFeet {
                            return "\(obj.label.lowercased()) \(Phrase.feet(ft))"
                        }
                        return obj.label.lowercased()
                    }
                    text = "\(name): \(items.joined(separator: ", "))."
                }
                self.speechManager.speak(text, priority: .high, key: "scan")
                self.currentPhrase = text
                try? await Task.sleep(for: .seconds(2.0))
            }

            if !Task.isCancelled {
                self.speechManager.speak("Done.", priority: .high, key: "scan")
            }
            self.isScanning = false
        }
    }

    func stopScan() {
        scanTask?.cancel()
        isScanning = false
    }

    // MARK: - Context

    func updateUserMotion(isMoving: Bool) {
        isUserMoving = isMoving
    }

    func updateRoomContext(_ room: SceneContextEngine.RoomType) {
        currentRoom = room
        guard room != previousRoom, room != .unknown else { return }
        previousRoom = room
        // One word. No survival tips, no lectures.
        submit(Callout(key: "room", text: "\(room.rawValue).",
                       priority: .normal, score: 0.4, cooldown: 20))
    }

    func updateTrackingState(_ state: TrackingState) {
        let now = Date()
        switch state {
        case .notAvailable:
            if now.timeIntervalSince(lastTrackingWarning) > 10 {
                lastTrackingWarning = now
                trackingWasLost = true
                hapticsManager.playHazardPattern(.obstacle)
                speechManager.speak("Camera lost. Hold still.", priority: .high, key: "tracking")
            }
        case .limited(let reason):
            if now.timeIntervalSince(lastTrackingWarning) > 20 {
                lastTrackingWarning = now
                let text = reason.lowercased().contains("fast")
                    ? "Slow down." : "Vision limited."
                speechManager.speak(text, priority: .low, key: "tracking")
            }
        case .normal:
            if trackingWasLost {
                trackingWasLost = false
                speechManager.speak("Tracking back.", priority: .normal, key: "tracking")
            }
        }
    }

    // MARK: - Session control

    func announceStart(mode: EngineMode) {
        let sensor = mode == .depth ? "LiDAR on." : "Camera on."
        speechManager.speak("Ready. \(sensor) \(guidanceMode.rawValue) mode.",
                            priority: .high, interruptCurrent: true)
    }

    func announceStop() {
        speechManager.speak("Paused.", priority: .high, interruptCurrent: true)
        hapticsManager.stop()
        hazardLevel = .safe
    }

    func announceMode() {
        speechManager.speak("\(guidanceMode.rawValue).", priority: .high, interruptCurrent: true)
    }

    func reset() {
        currentPhrase = ""
        hazardLevel = .safe
        direction = .center
        lastDepthField = .empty
        meshNearest = .infinity
        lastAnnounced.removeAll()
        announcedTracks.removeAll()
        approachAnnounced.removeAll()
        announcedTexts.removeAll()
        previousPersonCount = 0
        wasBlocked = false
        previousIndoors = nil
        previousRoom = .unknown
        lastGlobalSpeech = .distantPast
        lastHighSpeech = .distantPast
        lastClearReassurance = .distantPast
        trackingWasLost = false
        hapticsManager.stop()
        stopScan()
    }
}
