//
//  VoiceAssistant.swift
//  Eyesight
//
//  Natural conversation with your eyes. Ask anything:
//  "What color is that?", "Find the door", "Read the sign",
//  "How do I get back?", "What room am I in?", "Is it bright?",
//  "Describe everything", "Who's around me?", "Help me cross"
//  100% offline via SFSpeechRecognizer.
//

import ARKit
import AVFoundation
import Combine
import Combine
import Speech
import NaturalLanguage
@MainActor
final class VoiceAssistant: ObservableObject {

    @Published private(set) var isListening: Bool = false
    @Published private(set) var transcript: String = ""
    @Published private(set) var lastResponse: String = ""
    @Published private(set) var isAuthorized: Bool = false
    @Published var readingMode: Bool = false

    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()
    
    // Natural Language NLP
    private let sentenceEmbedding = NLEmbedding.sentenceEmbedding(for: .english)

    // Context injected by EyesightEngine
    var sceneContext: (() -> SceneSnapshot)?
    var speakResponse: ((String) -> Void)?
    var systemControl: ((SystemCommand) -> Void)?

    enum SystemCommand {
        case setTarget(String)
        case clearTarget
    }

    struct SceneSnapshot {
        let objects: [SceneObject]
        let meshFeatures: [SceneMeshAnalyzer.RoomFeature]
        let nearestFeet: Float
        let isIndoors: Bool
        let narration: String
        let direction: Direction
        let hazard: HazardLevel
        let locationName: String
        let heading: String
        let stepCount: Int
        // New context
        let roomType: SceneContextEngine.RoomType
        let lightLevel: SceneContextEngine.LightLevel
        let dominantColors: [SceneContextEngine.DetectedColor]
        let activity: SceneContextEngine.UserActivity
        let breadcrumbCount: Int
        let backtrackDescription: String
        let stairsDetected: Bool
        let dropOffDetected: Bool
        let detectedText: String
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
        guard let recognizer = recognizer, recognizer.isAvailable else {
            respond("Speech recognition isn't available right now.")
            return
        }

        // Clean up any previous state
        cleanupAudio()

        // Reconfigure audio session for recording
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP]
            )
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            respond("Couldn't access the microphone.")
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        self.recognitionRequest = request

        // Use nil format — lets the system pick the hardware's native format
        // This avoids format mismatch crashes when ARKit has configured audio
        let inputNode = audioEngine.inputNode
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in
            request.append(buffer)
        }
        hasTap = true

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self = self else { return }

            if let result = result {
                let text = result.bestTranscription.formattedString
                Task { @MainActor in
                    self.transcript = text
                }

                if result.isFinal {
                    Task { @MainActor in
                        self.processCommand(text)
                        self.stopListening()
                    }
                }
            }

            if error != nil {
                Task { @MainActor in
                    self.stopListening()
                }
            }
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
            isListening = true

            // Auto-timeout after 8 seconds
            Task {
                try? await Task.sleep(for: .seconds(8))
                await MainActor.run {
                    if self.isListening {
                        self.stopListening()
                        if !self.transcript.isEmpty {
                            self.processCommand(self.transcript)
                        }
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

        // Restore audio session for speech output
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
            try session.setActive(true)
        } catch { /* non-fatal */ }
    }

    private var hasTap: Bool = false

    private func cleanupAudio() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        if hasTap {
            audioEngine.inputNode.removeTap(onBus: 0)
            hasTap = false
        }
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
    }

    // MARK: - Smart Command Processing (NaturalLanguage NLP)

    private enum Intent: String, CaseIterable {
        case search = "Find an object, locate something, search, where is, look for"
        case color = "What color is this, describe the shades, what colors do you see"
        case environment = "What room am I in, what place is this, describe my environment"
        case read = "Read the text, what does this sign say, read the words"
        case light = "Is it dark in here, how bright is it, describe the lighting"
        case backtrack = "How do I get back, retrace my steps, way out, return"
        case stairs = "Are there any stairs, steps, elevation change, going up or down"
        case safety = "Is it safe to walk, can I cross, is the path clear, hazards ahead"
        case describe = "Describe everything around me, what do you see, look around, tell me what is in front of me"
        case people = "Are there any people here, who is around me, crowd, person"
        case location = "Where am I, what is my address, what street am I on"
        case distance = "How far away is that, distance to nearest object, how close"
        case exercise = "How many steps have I taken, how far have I walked, step count"
        case heading = "Which way am I facing, what direction am I walking, compass heading"
        case emergency = "Help me, I am in danger, sos, 911, emergency location tracker"
        case time = "What time is it, current time, clock"
        case summary = "Summarize my journey, trip recap, what have I done so far"
        case greeting = "Hello, hi, thank you, thanks, how are you"
        case help = "What can you do, how do I use this, instructions, help menu"
    }

    private func processCommand(_ text: String) {
        guard let snap = sceneContext?() else {
            respond("Give me a second, I'm still getting set up.")
            return
        }
        
        // 1. Semantic Embedding Matching
        // Calculate the vector distance between the user's spoken phrase and our known intents
        var bestIntent: Intent = .help
        var highestScore: Double = -1.0
        
        if let userVector = sentenceEmbedding {
            for intent in Intent.allCases {
                let score = userVector.distance(between: text, and: intent.rawValue)
                // NLEmbedding distance is normally 0 to 2 (0 is identical).
                // We convert it to a similarity score where 1.0 is identical.
                let similarity = 1.0 - (score / 2.0)
                if similarity > highestScore {
                    highestScore = similarity
                    bestIntent = intent
                }
            }
        }
        
        // Lowercase query for fallback parsing
        let lower = text.lowercased()
        
        // Confidence threshold: if the math isn't confident, fallback to manual keyword checks
        // just to guarantee reliability for critical accessibility commands.
        let isConfident = highestScore > 0.65
        
        if !isConfident {
            // Comprehensive fallbacks for all commands if NLP embedding misses
            if lower.contains("find") || lower.contains("where is") || lower.contains("search") || lower.contains("locate") || lower.contains("look for") { bestIntent = .search }
            else if lower.contains("color") { bestIntent = .color }
            else if lower.contains("room") || lower.contains("environment") || lower.contains("place is this") { bestIntent = .environment }
            else if lower.contains("read") || lower.contains("sign") || lower.contains("text") || lower.contains("words") { bestIntent = .read }
            else if lower.contains("dark") || lower.contains("bright") || lower.contains("light") { bestIntent = .light }
            else if lower.contains("back") || lower.contains("retrace") || lower.contains("return") || lower.contains("way out") { bestIntent = .backtrack }
            else if lower.contains("stair") || lower.contains("step") && !lower.contains("taken") || lower.contains("up") || lower.contains("down") { bestIntent = .stairs }
            else if lower.contains("safe") || lower.contains("cross") || lower.contains("clear") || lower.contains("hazard") { bestIntent = .safety }
            else if lower.contains("describe") || lower.contains("everything") || lower.contains("look around") || lower.contains("what is in front") || lower.contains("what do you see") { bestIntent = .describe }
            else if lower.contains("people") || lower.contains("person") || lower.contains("crowd") || lower.contains("who is") { bestIntent = .people }
            else if lower.contains("where am i") || lower.contains("address") || lower.contains("street") || lower.contains("location") { bestIntent = .location }
            else if lower.contains("far") || lower.contains("distance") || lower.contains("close") { bestIntent = .distance }
            else if lower.contains("step count") || lower.contains("steps have i taken") || lower.contains("how far have i walked") { bestIntent = .exercise }
            else if lower.contains("facing") || lower.contains("direction") || lower.contains("heading") || lower.contains("compass") { bestIntent = .heading }
            else if lower.contains("emergency") || lower.contains("911") || lower.contains("sos") || lower.contains("danger") || lower.contains("help me") { bestIntent = .emergency }
            else if lower.contains("time") || lower.contains("clock") { bestIntent = .time }
            else if lower.contains("summary") || lower.contains("recap") { bestIntent = .summary }
            else if lower.contains("hello") || lower.contains("hi") || lower.contains("how are you") || lower.contains("thanks") || lower.contains("thank you") { bestIntent = .greeting }
            else if lower.contains("help") || lower.contains("what can you do") || lower.contains("instructions") { bestIntent = .help }
            else {
                respond("I didn't quite catch that. Try asking what I see, if it's safe to walk, or to find something.")
                return
            }
        }

        switch bestIntent {
        case .search:
            respond(searchForObject(text, snap: snap))
        case .color:
            respond(colorDescription(snap))
        case .environment:
            respond(roomDescription(snap))
        case .read:
            respond(readingResponse(snap))
        case .light:
            respond(lightDescription(snap))
        case .backtrack:
            respond(snap.backtrackDescription)
        case .stairs:
            respond(stairsInfo(snap))
        case .safety:
            respond(safetyCheck(snap))
        case .describe:
            respond(fullDescription(snap))
        case .people:
            respond(peopleInfo(snap))
        case .location:
            respond(locationInfo(snap))
        case .distance:
            respond(distanceInfo(snap))
        case .exercise:
            respond(stepsInfo(snap))
        case .heading:
            respond("You're heading \(snap.heading). The clearest path is \(snap.direction.spokenDirection).")
        case .emergency:
            respond(emergencyResponse(snap))
        case .time:
            let f = DateFormatter()
            f.dateFormat = "h:mm a"
            respond("It is \(f.string(from: Date())).")
        case .summary:
            respond(journeySummary(snap))
        case .greeting:
            respond("Hello! I'm here. Ask me what I see, or to find something for you.")
        case .help:
            respond(helpMessage())
        }
    }

    // MARK: - Response Builders

    private func fullDescription(_ snap: SceneSnapshot) -> String {
        var parts: [String] = []

        // Room context
        if snap.roomType != .unknown {
            parts.append("You're in what looks like a \(snap.roomType.rawValue.lowercased()).")
        } else if snap.isIndoors {
            parts.append("You're indoors right now.")
        } else {
            parts.append("Looks like you're outdoors.")
        }

        // Light
        if let lightNote = snap.lightLevel.guidance {
            parts.append(lightNote)
        }

        // Hazards first (safety critical)
        if snap.dropOffDetected {
            parts.append("Warning: there's a drop-off ahead. Do not move forward.")
        }
        if snap.stairsDetected {
            parts.append("I detect stairs nearby. Proceed carefully.")
        }

        let hazardObjects = snap.objects.filter { $0.hazardType != nil }
        for h in hazardObjects.prefix(2) {
            let dist = h.estimatedFeet.map { "about \(Int($0)) feet away" } ?? ""
            parts.append("\(h.hazardType?.spokenWarning ?? h.label) \(dist)".trimmingCharacters(in: .whitespaces))
        }

        // Room features
        let nearest = snap.meshFeatures.filter { $0.distance < 15.0 }.sorted { $0.distance < $1.distance }

        if let door = nearest.first(where: { $0.classification == .door }) {
            parts.append("There's a door \(door.direction.spokenDirection), about \(Int(door.distance * 3.28)) feet away.")
        }

        if let seat = nearest.first(where: { $0.classification == .seat }) {
            parts.append("There's a seat \(seat.direction.spokenDirection).")
        }

        if let table = nearest.first(where: { $0.classification == .table }) {
            parts.append("There's a table \(table.direction.spokenDirection).")
        }

        if let window = nearest.first(where: { $0.classification == .window }) {
            parts.append("Window \(window.direction.spokenDirection).")
        }

        // People
        let people = snap.objects.filter { $0.category == .person }
        if people.count == 1, let p = people.first {
            let d = p.estimatedFeet.map { "about \(Int($0)) feet away" } ?? "nearby"
            parts.append("One person \(p.region.spokenDirection), \(d).")
        } else if people.count > 1 {
            parts.append("\(people.count) people around you.")
        }

        // Scene objects
        let scenes = snap.objects.filter { $0.category == .scene && $0.confidence > 0.4 }
        for s in scenes.prefix(3) {
            parts.append("I see \(withArticle(s.label)).")
        }

        // Text  
        if !snap.detectedText.isEmpty {
            parts.append("I can read: \"\(snap.detectedText)\".")
        }

        // Colors
        if !snap.dominantColors.isEmpty {
            let colorStr = snap.dominantColors.prefix(2).map { $0.name }.joined(separator: " and ")
            parts.append("The area looks mostly \(colorStr).")
        }

        if parts.isEmpty { return "It's pretty open and clear from what I can tell." }
        return parts.joined(separator: " ")
    }

    private func searchForObject(_ query: String, snap: SceneSnapshot) -> String {
        // 1. NLP Named Entity Extraction
        // Instead of blind string replacement, use NLTagger to identify exact nouns the user wants.
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = query
        
        var nounPhrases: [String] = []
        tagger.enumerateTags(in: query.startIndex..<query.endIndex, unit: .word, scheme: .lexicalClass, options: [.omitWhitespace, .omitPunctuation]) { tag, tokenRange in
            if tag == .noun {
                nounPhrases.append(String(query[tokenRange]).lowercased())
            }
            return true
        }
        
        var target = nounPhrases.joined(separator: " ")
        
        // Fallback to manual slice if the NLP tagger fails on a weird colloquial query
        if target.isEmpty {
            let lower = query.lowercased()
            let searchTerms = ["find", "where's", "where is", "locate", "the", "a", "an", "my"]
            target = lower
            for term in searchTerms {
                target = target.replacingOccurrences(of: "\\b\(term)\\b", with: "", options: .regularExpression)
            }
            target = target.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if target.isEmpty {
            return "What would you like me to find? Just say 'find' followed by the object."
        }
        
        if target == "clear" || target == "nothing" || target == "stop" {
            systemControl?(.clearTarget)
            return "Cleared tracking target."
        }

        // Set the active target in GuidanceEngine
        systemControl?(.setTarget(target))

        // Search in mesh features immediately for a quick first response
        let meshMap: [String: ARMeshClassification] = [
            "door": .door, "wall": .wall, "table": .table, "chair": .seat,
            "seat": .seat, "window": .window, "floor": .floor
        ]

        if let cls = meshMap.first(where: { target.contains($0.key) })?.value {
            let matches = snap.meshFeatures.filter { $0.classification == cls }
                .sorted { $0.distance < $1.distance }
            if let closest = matches.first {
                let ft = Int(closest.distance * 3.28)
                return "Setting target to \(target). Found one \(closest.direction.spokenDirection), about \(ft) feet away. \(closest.direction == .center ? "Straight ahead." : "Turn toward \(closest.direction.label.lowercased()).")"
            }
        }

        // Search in vision objects
        let visionMatches = snap.objects.filter { $0.label.lowercased().contains(target) }
            .sorted { ($0.estimatedFeet ?? 100) < ($1.estimatedFeet ?? 100) }

        if let closest = visionMatches.first {
            let dist = closest.estimatedFeet.map { "about \(Int($0)) feet away" } ?? "nearby"
            return "Setting target to \(target). Found \(closest.label) \(closest.region.spokenDirection), \(dist). \(closest.region == .center ? "Straight ahead." : "Turn toward \(closest.region.label.lowercased()).")"
        }

        // Room context hints
        if target.contains("exit") || target.contains("way out") {
            if let door = snap.meshFeatures.first(where: { $0.classification == .door }) {
                let ft = Int(door.distance * 3.28)
                return "Setting target to door. Nearest door is \(door.direction.spokenDirection), about \(ft) feet. That could be your way out."
            }
            return "I don't see a door nearby. Try walking along the wall to your right until you find one."
        }

        return "Searching for \(target). I'll let you know when I see it."
    }

    private func colorDescription(_ snap: SceneSnapshot) -> String {
        if snap.dominantColors.isEmpty {
            return "I'm still analyzing colors. Give me a moment."
        }

        let colors = snap.dominantColors.prefix(3)
        let descriptions = colors.map { "\($0.name) (\(Int($0.percentage))%)" }

        if colors.count == 1 {
            return "The area in front of you is mostly \(colors[0].name)."
        }

        return "Colors I see: \(descriptions.joined(separator: ", ")). The main color is \(colors[0].name)."
    }

    private func roomDescription(_ snap: SceneSnapshot) -> String {
        var parts: [String] = []

        if snap.roomType != .unknown {
            parts.append("This looks like a \(snap.roomType.rawValue.lowercased()).")
            let hints = snap.roomType.contextHints
            if let hint = hints.first {
                parts.append(hint)
            }
        } else if snap.isIndoors {
            parts.append("You're indoors, but I can't tell exactly what kind of room.")
        } else {
            parts.append("You seem to be outdoors.")
        }

        parts.append("Lighting is \(snap.lightLevel.rawValue.lowercased()).")

        // Room dimensions from walls
        let walls = snap.meshFeatures.filter { $0.classification == .wall }
        if walls.count > 3 {
            let nearestWall = walls.min(by: { $0.distance < $1.distance })
            if let w = nearestWall {
                parts.append("Nearest wall is about \(Int(w.distance * 3.28)) feet \(w.direction.spokenDirection).")
            }
        }

        return parts.joined(separator: " ")
    }

    private func readingResponse(_ snap: SceneSnapshot) -> String {
        if !snap.detectedText.isEmpty {
            return "I can read: \"\(snap.detectedText)\". Hold steady for me to catch more."
        }

        let textObjects = snap.objects.filter { $0.category == .text }
        if textObjects.isEmpty {
            return "I don't see any text right now. Point your phone at a sign, label, or page and hold still."
        }

        let allText = textObjects.prefix(3).map { "\"\($0.label)\"" }.joined(separator: " and ")
        return "I can read: \(allText). Hold the phone steady for clearer reading."
    }

    private func lightDescription(_ snap: SceneSnapshot) -> String {
        let base = "The lighting is \(snap.lightLevel.rawValue.lowercased()) right now."
        switch snap.lightLevel {
        case .dark:
            return "\(base) It's very dark. My detection accuracy is reduced. Move slowly and stay close to walls."
        case .dim:
            return "\(base) Things might be harder for me to detect. I'll do my best."
        case .normal:
            return "\(base) Good conditions for me to see clearly."
        case .bright:
            return "\(base) There's a lot of glare which can affect my detection."
        }
    }

    private func safetyCheck(_ snap: SceneSnapshot) -> String {
        if snap.dropOffDetected {
            return "Stop! There's a drop-off detected ahead. Do not move forward."
        }
        if snap.stairsDetected {
            return "Careful. Stairs detected ahead. Proceed slowly with one hand on the railing."
        }

        let hazards = snap.objects.filter { $0.hazardType != nil }
        if let worst = hazards.first {
            let dist = worst.estimatedFeet.map { "\(Int($0)) feet" } ?? "nearby"
            return "I see \(worst.hazardType?.spokenWarning ?? "an obstacle") \(dist) ahead. Move \(snap.direction.spokenDirection) to avoid it."
        }

        switch snap.hazard {
        case .safe:
            if snap.nearestFeet < 50 {
                return "Clear for about \(Int(snap.nearestFeet)) feet \(snap.direction.spokenDirection). You're good to go."
            }
            return "Looks wide open and clear. Safe to walk."
        case .warn:
            return "Proceed with caution. Something about \(Int(snap.nearestFeet)) feet ahead. Favor \(snap.direction.spokenDirection)."
        case .danger:
            return "Stop. Obstacle very close. Step \(snap.direction.spokenDirection) to get around it."
        }
    }

    private func stairsInfo(_ snap: SceneSnapshot) -> String {
        if snap.stairsDetected {
            let meshStairs = snap.objects.filter { $0.hazardType == .stairs || $0.hazardType == .stairsDown }
            let goingDown = meshStairs.first?.hazardType == .stairsDown
            let dist = meshStairs.first?.estimatedFeet.map { "about \(Int($0)) feet ahead" } ?? "nearby"

            return "I detect stairs \(goingDown ? "going down" : "going up"), \(dist). " +
                   (goingDown ? "Approach the edge carefully and find the handrail." : "Use the handrail and take one step at a time.")
        }

        let stairObjects = snap.objects.filter { $0.label.lowercased().contains("stair") }
        if let s = stairObjects.first {
            return "I see something that looks like stairs \(s.region.spokenDirection). Approach carefully."
        }

        return "I don't detect any stairs nearby right now."
    }

    private func peopleInfo(_ snap: SceneSnapshot) -> String {
        let people = snap.objects.filter { $0.category == .person }
        if people.isEmpty { return "I don't see anyone around you right now." }

        if people.count == 1 {
            let p = people[0]
            let d = p.estimatedFeet.map { "about \(Int($0)) feet away" } ?? "nearby"
            let personNote = (p.estimatedFeet ?? 30) < 5
                ? "They're pretty close, be aware."
                : "They're at a comfortable distance."
            return "One person \(p.region.spokenDirection), \(d). \(personNote)"
        }

        let closest = people.min(by: { ($0.estimatedFeet ?? 100) < ($1.estimatedFeet ?? 100) })
        let closestStr = closest?.estimatedFeet.map { "closest is about \(Int($0)) feet \(closest?.region.spokenDirection ?? "")" } ?? ""

        return "I see \(people.count) people around you. \(closestStr). " +
               (people.count > 3 ? "It's a bit crowded, move carefully." : "Moderate traffic.")
    }

    private func locationInfo(_ snap: SceneSnapshot) -> String {
        var parts: [String] = []

        if !snap.locationName.isEmpty {
            parts.append("You're near \(snap.locationName).")
        } else {
            parts.append("I can't get your exact location right now.")
        }

        parts.append("Heading \(snap.heading).")

        if snap.roomType != .unknown {
            parts.append("Inside what looks like a \(snap.roomType.rawValue.lowercased()).")
        }

        if snap.stepCount > 0 {
            let ft = Int(Double(snap.stepCount) * 2.5)
            parts.append("You've walked about \(ft) feet total, \(snap.stepCount) steps.")
        }

        return parts.joined(separator: " ")
    }

    private func distanceInfo(_ snap: SceneSnapshot) -> String {
        if snap.nearestFeet >= 50 || snap.nearestFeet <= 0 {
            return "Nothing close that I can detect. You have plenty of open space."
        }

        let ft = Int(snap.nearestFeet)

        // Check for specific nearby objects
        if let person = snap.objects.first(where: { $0.category == .person }) {
            return "Nearest person is about \(person.estimatedFeet.map { "\(Int($0))" } ?? "\(ft)") feet \(person.region.spokenDirection)."
        }

        if let mesh = snap.meshFeatures.min(by: { $0.distance < $1.distance }) {
            return "Nearest \(meshString(for: mesh.classification)) is about \(Int(mesh.distance * 3.28)) feet \(mesh.direction.spokenDirection)."
        }

        return "Nearest obstacle is about \(ft) feet \(snap.direction.spokenDirection)."
    }

    private func stepsInfo(_ snap: SceneSnapshot) -> String {
        if snap.stepCount == 0 { return "Haven't counted any steps yet. Start walking and I'll keep track." }
        let ft = Int(Double(snap.stepCount) * 2.5)
        let time = snap.breadcrumbCount > 0 ? " over about \(snap.breadcrumbCount / 12) minutes" : ""
        return "You've taken \(snap.stepCount) steps, roughly \(ft) feet\(time)."
    }

    private func emergencyResponse(_ snap: SceneSnapshot) -> String {
        var parts: [String] = ["I'm here to help."]

        if !snap.locationName.isEmpty {
            parts.append("Your location is near \(snap.locationName).")
        }
        parts.append("Heading \(snap.heading).")

        if snap.hazard == .danger {
            parts.append("There is an immediate obstacle very close. Step \(snap.direction.spokenDirection).")
        } else {
            parts.append("Your immediate area seems clear.")
        }

        if snap.roomType != .unknown {
            parts.append("You appear to be in a \(snap.roomType.rawValue.lowercased()).")
        }

        parts.append("Shake your phone firmly to repeat this information.")
        return parts.joined(separator: " ")
    }

    private func journeySummary(_ snap: SceneSnapshot) -> String {
        var parts: [String] = ["Here's your journey so far."]

        if snap.stepCount > 0 {
            let ft = Int(Double(snap.stepCount) * 2.5)
            parts.append("You've walked \(snap.stepCount) steps, about \(ft) feet.")
        }

        if !snap.locationName.isEmpty {
            parts.append("You're near \(snap.locationName), heading \(snap.heading).")
        }

        if snap.roomType != .unknown {
            parts.append("Currently in a \(snap.roomType.rawValue.lowercased()).")
        }

        parts.append("Lighting is \(snap.lightLevel.rawValue.lowercased()).")

        if snap.breadcrumbCount > 5 {
            parts.append("I've been tracking your path. Ask me 'how do I get back' for return directions.")
        }

        return parts.joined(separator: " ")
    }

    private func helpMessage() -> String {
        return "Here's what you can ask me: " +
               "What do you see? Is it safe to walk? " +
               "Find the door. Where's the chair? " +
               "What color is that? Read the sign. " +
               "What room am I in? Is it dark? " +
               "How do I get back? How far is it? " +
               "Anyone nearby? How many steps? " +
               "What time is it? Where am I? " +
               "Which direction am I heading? " +
               "Describe everything around me. " +
               "Say 'emergency' for your location info."
    }

    // MARK: - Helpers

    private func meshString(for classification: ARMeshClassification) -> String {
        switch classification {
        case .wall: return "wall"
        case .floor: return "floor"
        case .ceiling: return "ceiling"
        case .table: return "table"
        case .seat: return "seat"
        case .window: return "window"
        case .door: return "door"
        case .none: fallthrough
        @unknown default: return "object"
        }
    }

    private func withArticle(_ noun: String) -> String {
        let vowels: Set<Character> = ["a", "e", "i", "o", "u"]
        if let f = noun.lowercased().first, vowels.contains(f) { return "an \(noun)" }
        return "a \(noun)"
    }

    private func respond(_ text: String) {
        lastResponse = text
        speakResponse?(text)
    }
}
