//
//  VoiceAssistant.swift
//  Eyesight
//
//  Ask-and-answer over the live world model. On-device speech
//  recognition, NLEmbedding intent matching with keyword fallback,
//  and terse factual answers in the same clock-face grammar as the
//  guidance callouts. No chit-chat: every word costs listening time.
//

import ARKit
import AVFoundation
import Combine
import Speech
import NaturalLanguage

@MainActor
final class VoiceAssistant: ObservableObject {

    @Published private(set) var isListening: Bool = false
    @Published private(set) var transcript: String = ""
    @Published private(set) var lastResponse: String = ""
    @Published private(set) var isAuthorized: Bool = false

    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()
    private var hasTap = false

    private let sentenceEmbedding = NLEmbedding.sentenceEmbedding(for: .english)

    // Injected by EyesightEngine
    var sceneContext: (() -> SceneSnapshot)?
    var speakResponse: ((String) -> Void)?
    var systemControl: ((SystemCommand) -> Void)?
    var audioSessionRestore: (() -> Void)?

    enum SystemCommand {
        case setTarget(String)
        case clearTarget
        case startScan
    }

    struct SceneSnapshot {
        let objects: [SceneObject]
        let meshFeatures: [SceneMeshAnalyzer.RoomFeature]
        let nearestFeet: Float
        let clearAheadFeet: Float
        let isIndoors: Bool
        let direction: Direction
        let hazard: HazardLevel
        let locationName: String
        let heading: String
        let stepCount: Int
        let roomType: SceneContextEngine.RoomType
        let lightLevel: SceneContextEngine.LightLevel
        let dominantColors: [SceneContextEngine.DetectedColor]
        let breadcrumbCount: Int
        let backtrackDescription: String
        let stairsDetected: Bool
        let dropOffDetected: Bool
        let detectedText: String

        static let empty = SceneSnapshot(
            objects: [], meshFeatures: [], nearestFeet: .infinity,
            clearAheadFeet: .infinity, isIndoors: false, direction: .center,
            hazard: .safe, locationName: "", heading: "—", stepCount: 0,
            roomType: .unknown, lightLevel: .normal, dominantColors: [],
            breadcrumbCount: 0, backtrackDescription: "No path recorded yet.",
            stairsDetected: false, dropOffDetected: false, detectedText: ""
        )
    }

    // MARK: - Init

    init() {
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        recognizer?.supportsOnDeviceRecognition = true
        requestAuthorization()
    }

    private func requestAuthorization() {
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor in
                self?.isAuthorized = (status == .authorized)
            }
        }
    }

    // MARK: - Listening

    func startListening() {
        guard isAuthorized, !isListening else { return }
        guard let recognizer, recognizer.isAvailable else {
            respond("Speech recognition unavailable.")
            return
        }

        cleanupAudio()

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP]
            )
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            respond("Microphone unavailable.")
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        recognitionRequest = request

        let inputNode = audioEngine.inputNode
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in
            request.append(buffer)
        }
        hasTap = true

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString
                Task { @MainActor in self.transcript = text }
                if result.isFinal {
                    Task { @MainActor in
                        self.stopListening()
                        self.processCommand(text)
                    }
                }
            }
            if error != nil {
                Task { @MainActor in self.stopListening() }
            }
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
            isListening = true
            transcript = ""

            // Auto-timeout: process whatever was heard after 8 s.
            Task {
                try? await Task.sleep(for: .seconds(8))
                await MainActor.run {
                    if self.isListening {
                        let heard = self.transcript
                        self.stopListening()
                        if !heard.isEmpty { self.processCommand(heard) }
                    }
                }
            }
        } catch {
            respond("Audio error. Try again.")
            cleanupAudio()
        }
    }

    func stopListening() {
        cleanupAudio()
        isListening = false
        audioSessionRestore?()
    }

    private func cleanupAudio() {
        if audioEngine.isRunning { audioEngine.stop() }
        if hasTap {
            audioEngine.inputNode.removeTap(onBus: 0)
            hasTap = false
        }
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
    }

    // MARK: - Intents

    private enum Intent: String, CaseIterable {
        case search = "Find an object, locate something, where is the door, look for my phone"
        case describe = "Describe everything around me, what do you see, what is in front of me, look around"
        case safety = "Is it safe to walk, can I go forward, is the path clear, any hazards ahead"
        case scan = "Scan my surroundings, sweep the area, check every direction"
        case read = "Read the text, what does the sign say, read this label"
        case people = "Are there people here, who is around me, anyone nearby"
        case stairs = "Are there stairs nearby, steps up or down, elevation change"
        case distance = "How far is the nearest thing, distance to the closest object, how close am I"
        case backtrack = "How do I get back, retrace my steps, take me back the way I came"
        case location = "Where am I, what street is this, my current address"
        case heading = "Which way am I facing, what direction am I heading, compass"
        case room = "What room am I in, what kind of place is this"
        case light = "Is it dark, how bright is it, lighting conditions"
        case color = "What color is this, describe the colors"
        case steps = "How many steps have I taken, how far have I walked today"
        case time = "What time is it, current time"
        case emergency = "Help me, emergency, I am in danger, SOS"
        case help = "What can you do, what can I ask, instructions, help"
    }

    private func processCommand(_ text: String) {
        guard let snap = sceneContext?() else {
            respond("Still starting up.")
            return
        }

        let lower = text.lowercased()
        var intent: Intent = bestEmbeddingIntent(for: text) ?? .help

        // Keyword fallback guarantees the critical commands even when
        // the embedding match is weak.
        if bestEmbeddingScore < 0.62 {
            intent = keywordIntent(for: lower) ?? intent

            if keywordIntent(for: lower) == nil && bestEmbeddingScore < 0.5 {
                respond("Didn't catch that. Say: what's around, is it clear, find something, or read this.")
                return
            }
        }

        switch intent {
        case .search:    respond(searchForObject(text, snap: snap))
        case .describe:  respond(describeScene(snap))
        case .safety:    respond(safetyCheck(snap))
        case .scan:
            systemControl?(.startScan)
            respond("Scanning.")
        case .read:      respond(readText(snap))
        case .people:    respond(peopleInfo(snap))
        case .stairs:    respond(stairsInfo(snap))
        case .distance:  respond(distanceInfo(snap))
        case .backtrack: respond(snap.backtrackDescription)
        case .location:  respond(locationInfo(snap))
        case .heading:   respond("Heading \(snap.heading).")
        case .room:      respond(roomInfo(snap))
        case .light:     respond(lightInfo(snap))
        case .color:     respond(colorInfo(snap))
        case .steps:     respond(stepsInfo(snap))
        case .time:
            let f = DateFormatter()
            f.dateFormat = "h:mm a"
            respond(f.string(from: Date()) + ".")
        case .emergency: respond(emergencyInfo(snap))
        case .help:
            respond("Say: what's around. Is it clear. Find the door. Read this. Scan. Where am I. Take me back.")
        }
    }

    private var bestEmbeddingScore: Double = 0

    private func bestEmbeddingIntent(for text: String) -> Intent? {
        bestEmbeddingScore = 0
        guard let embedding = sentenceEmbedding else { return nil }
        var best: Intent?
        for intent in Intent.allCases {
            let distance = embedding.distance(between: text, and: intent.rawValue)
            let similarity = 1.0 - (distance / 2.0)
            if similarity > bestEmbeddingScore {
                bestEmbeddingScore = similarity
                best = intent
            }
        }
        return best
    }

    private func keywordIntent(for lower: String) -> Intent? {
        // Order matters: specific phrases before generic substrings.
        if lower.contains("step count") || lower.contains("steps have i")
            || lower.contains("how far have i walked") { return .steps }
        if lower.contains("find") || lower.contains("where is") || lower.contains("where's")
            || lower.contains("locate") || lower.contains("look for") { return .search }
        if lower.contains("scan") || lower.contains("sweep") { return .scan }
        if lower.contains("read") || lower.contains("sign") || lower.contains("label")
            || lower.contains("text") { return .read }
        if lower.contains("describe") || lower.contains("what do you see")
            || lower.contains("what's around") || lower.contains("whats around")
            || lower.contains("around me") || lower.contains("in front of me") { return .describe }
        if lower.contains("safe") || lower.contains("clear") || lower.contains("hazard")
            || lower.contains("can i walk") || lower.contains("can i go") { return .safety }
        if lower.contains("people") || lower.contains("person") || lower.contains("anyone")
            || lower.contains("who is") || lower.contains("who's") { return .people }
        if lower.contains("stair") || (lower.contains("step") && !lower.contains("steps have")) { return .stairs }
        if lower.contains("how far") || lower.contains("distance") || lower.contains("how close") { return .distance }
        if lower.contains("back") || lower.contains("retrace") || lower.contains("return") { return .backtrack }
        if lower.contains("where am i") || lower.contains("address") || lower.contains("street")
            || lower.contains("location") { return .location }
        if lower.contains("facing") || lower.contains("heading") || lower.contains("compass")
            || lower.contains("direction") { return .heading }
        if lower.contains("room") || lower.contains("place is this") { return .room }
        if lower.contains("dark") || lower.contains("bright") || lower.contains("light") { return .light }
        if lower.contains("color") || lower.contains("colour") { return .color }
        if lower.contains("time") || lower.contains("clock") { return .time }
        if lower.contains("emergency") || lower.contains("911") || lower.contains("sos")
            || lower.contains("help me") { return .emergency }
        if lower.contains("help") || lower.contains("what can you") { return .help }
        return nil
    }

    // MARK: - Answers

    private func describeScene(_ snap: SceneSnapshot) -> String {
        var parts: [String] = []

        if snap.roomType != .unknown {
            parts.append("\(snap.roomType.rawValue).")
        } else {
            parts.append(snap.isIndoors ? "Indoors." : "Outdoors.")
        }

        if snap.dropOffDetected { parts.append("Drop-off ahead — careful.") }
        else if snap.stairsDetected { parts.append("Stairs nearby.") }

        // Nearest few identified things, clock + distance.
        let items = snap.objects
            .filter { $0.category != .text && $0.label != "hand" }
            .sorted { ($0.distanceMeters ?? 99) < ($1.distanceMeters ?? 99) }
            .prefix(5)

        for obj in items {
            var line = "\(obj.label.prefix(1).uppercased() + obj.label.dropFirst()), \(obj.clock == .twelve ? "ahead" : obj.clock.spoken)"
            if let ft = obj.estimatedFeet { line += ", \(Phrase.feet(ft))" }
            parts.append(line + ".")
        }

        // Structure worth knowing about.
        if let door = snap.meshFeatures.first(where: { $0.classification == .door && $0.distance < 8 }) {
            parts.append("Door, \(ClockDirection(direction: door.direction).spoken), \(Phrase.feet(meters: door.distance)).")
        }

        if !snap.detectedText.isEmpty {
            parts.append("Sign: \(snap.detectedText).")
        }

        if parts.count <= 1 {
            parts.append(snap.clearAheadFeet > 30
                         ? "Open space, nothing close."
                         : "Nothing identified yet. Pan the phone slowly.")
        }

        return parts.joined(separator: " ")
    }

    private func searchForObject(_ query: String, snap: SceneSnapshot) -> String {
        // Pull the noun phrase out of the request.
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = query
        var nouns: [String] = []
        tagger.enumerateTags(in: query.startIndex..<query.endIndex,
                             unit: .word, scheme: .lexicalClass,
                             options: [.omitWhitespace, .omitPunctuation]) { tag, range in
            if tag == .noun { nouns.append(String(query[range]).lowercased()) }
            return true
        }

        var target = nouns.joined(separator: " ")
        if target.isEmpty {
            target = query.lowercased()
            for filler in ["find", "where's", "where is", "locate", "look for",
                           "the", "a", "an", "my", "me", "please", "can", "you"] {
                target = target.replacingOccurrences(
                    of: "\\b\(filler)\\b", with: "", options: .regularExpression)
            }
            target = target.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard !target.isEmpty else { return "Find what? Say: find, then the object." }

        if ["nothing", "stop", "cancel", "clear"].contains(target) {
            systemControl?(.clearTarget)
            return "Search off."
        }

        systemControl?(.setTarget(target))

        // Instant answer if it's already in view.
        if let hit = snap.objects.first(where: {
            $0.label.lowercased().contains(target) && $0.category != .text
        }) {
            var answer = "\(hit.label.prefix(1).uppercased() + hit.label.dropFirst()), \(hit.clock == .twelve ? "ahead" : hit.clock.spoken)"
            if let ft = hit.estimatedFeet { answer += ", \(Phrase.feet(ft))" }
            return answer + ". Tracking it."
        }

        // Doors and structure come from the mesh.
        let meshMap: [String: ARMeshClassification] = [
            "door": .door, "exit": .door, "wall": .wall, "table": .table,
            "chair": .seat, "seat": .seat, "window": .window
        ]
        if let cls = meshMap.first(where: { target.contains($0.key) })?.value,
           let hit = snap.meshFeatures
               .filter({ $0.classification == cls })
               .min(by: { $0.distance < $1.distance }) {
            return "\(target.prefix(1).uppercased() + target.dropFirst()), \(ClockDirection(direction: hit.direction).spoken), \(Phrase.feet(meters: hit.distance)). Tracking it."
        }

        return "Don't see a \(target) yet. Pan the phone slowly — I'll call it out."
    }

    private func safetyCheck(_ snap: SceneSnapshot) -> String {
        if snap.dropOffDetected { return "Stop. Drop-off ahead." }
        if snap.stairsDetected { return "Stairs ahead. Careful." }

        switch snap.hazard {
        case .danger:
            return "Stop. Obstacle \(Phrase.feet(snap.nearestFeet)), \(ClockDirection(direction: snap.direction.opposite).spoken). Go \(snap.direction.spokenDirection)."
        case .warn:
            return "Caution. Something \(Phrase.feet(snap.nearestFeet)) ahead. Favor \(snap.direction.spokenDirection)."
        case .safe:
            if snap.clearAheadFeet < 60 && snap.clearAheadFeet > 0 {
                return "Clear, \(Phrase.feet(min(snap.clearAheadFeet, 40)))."
            }
            return "Clear."
        }
    }

    private func readText(_ snap: SceneSnapshot) -> String {
        let texts = snap.objects.filter { $0.category == .text }.prefix(3).map(\.label)
        if !texts.isEmpty {
            return texts.map { "\"\($0)\"" }.joined(separator: ". ")
        }
        if !snap.detectedText.isEmpty { return "\"\(snap.detectedText)\"" }
        return "No text in view. Point at the sign and hold still."
    }

    private func peopleInfo(_ snap: SceneSnapshot) -> String {
        let people = snap.objects.filter { $0.category == .person && $0.label != "hand" }
        if people.isEmpty { return "No one in view." }

        if people.count == 1, let p = people.first {
            var answer = "One person, \(p.clock == .twelve ? "ahead" : p.clock.spoken)"
            if let ft = p.estimatedFeet { answer += ", \(Phrase.feet(ft))" }
            return answer + "."
        }

        let nearest = people.compactMap(\.estimatedFeet).min()
        var answer = "\(people.count) people"
        if let nearest { answer += ", nearest \(Phrase.feet(nearest))" }
        return answer + "."
    }

    private func stairsInfo(_ snap: SceneSnapshot) -> String {
        if snap.stairsDetected {
            return "Stairs detected ahead. Find the handrail."
        }
        if let s = snap.objects.first(where: { $0.label.lowercased().contains("stair") }) {
            return "Possible stairs, \(s.clock.spoken). Approach slowly."
        }
        return "No stairs detected."
    }

    private func distanceInfo(_ snap: SceneSnapshot) -> String {
        let candidates = snap.objects
            .filter { $0.category != .text && $0.label != "hand" }
            .compactMap { obj in obj.estimatedFeet.map { (obj, $0) } }
            .sorted { $0.1 < $1.1 }

        if let (obj, ft) = candidates.first {
            return "\(obj.label.prefix(1).uppercased() + obj.label.dropFirst()), \(Phrase.feet(ft)), \(obj.clock == .twelve ? "ahead" : obj.clock.spoken)."
        }
        if snap.nearestFeet < 60 {
            return "Nearest obstacle \(Phrase.feet(snap.nearestFeet))."
        }
        return "Nothing close."
    }

    private func locationInfo(_ snap: SceneSnapshot) -> String {
        var parts: [String] = []
        parts.append(snap.locationName.isEmpty ? "Location unavailable." : "Near \(snap.locationName).")
        parts.append("Heading \(snap.heading).")
        if snap.roomType != .unknown { parts.append("\(snap.roomType.rawValue).") }
        return parts.joined(separator: " ")
    }

    private func roomInfo(_ snap: SceneSnapshot) -> String {
        if snap.roomType != .unknown { return "\(snap.roomType.rawValue)." }
        return snap.isIndoors ? "Indoors. Room unclear." : "Outdoors."
    }

    private func lightInfo(_ snap: SceneSnapshot) -> String {
        switch snap.lightLevel {
        case .dark:   return "Very dark. My sensing is degraded — move slowly."
        case .dim:    return "Dim."
        case .normal: return "Good light."
        case .bright: return "Bright."
        }
    }

    private func colorInfo(_ snap: SceneSnapshot) -> String {
        guard !snap.dominantColors.isEmpty else { return "Still reading colors." }
        let names = snap.dominantColors.prefix(2).map(\.name)
        return "Mostly \(names.joined(separator: " and "))."
    }

    private func stepsInfo(_ snap: SceneSnapshot) -> String {
        guard snap.stepCount > 0 else { return "No steps counted yet." }
        let ft = Int(Double(snap.stepCount) * 2.5)
        if ft > 1000 {
            let miles = Double(ft) / 5280
            return "\(snap.stepCount) steps, about \(String(format: "%.1f", miles)) miles."
        }
        return "\(snap.stepCount) steps, about \(ft) feet."
    }

    private func emergencyInfo(_ snap: SceneSnapshot) -> String {
        var parts = ["Emergency info."]
        if !snap.locationName.isEmpty { parts.append("Near \(snap.locationName).") }
        parts.append("Heading \(snap.heading).")
        parts.append(snap.hazard == .danger ? "Obstacle close." : "Immediate area clear.")
        parts.append("Shake the phone to repeat.")
        return parts.joined(separator: " ")
    }

    // MARK: - Respond

    private func respond(_ text: String) {
        lastResponse = text
        speakResponse?(text)
    }
}
