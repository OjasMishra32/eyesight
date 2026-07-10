//
//  EyesightEngine.swift
//  Eyesight
//
//  Central orchestrator. Manages ARSession, WorldModel fusion,
//  SceneContextEngine (room/light/color/emergency/breadcrumbs),
//  guidance modes, thermal monitoring, tracking state, and
//  all sub-engines. Integrates AccessibilityCoordinator.
//

import ARKit
import Combine

@MainActor
final class EyesightEngine: NSObject, ObservableObject {

    // MARK: - Published State

    @Published var isRunning: Bool = false
    @Published var mode: EngineMode = .depth
    @Published var nearestMeters: Float = .infinity
    @Published var direction: Direction = .center
    @Published var hazardLevel: HazardLevel = .safe
    @Published var statusText: String = "Ready"
    @Published var depthSupported: Bool = true
    @Published var dropOffWarning: Bool = false
    @Published var trackingState: TrackingState = .normal

    // 3D Room State
    @Published var meshFeatures: [SceneMeshAnalyzer.RoomFeature] = []
    @Published var isIndoors: Bool = false
    @Published var walkableWidth: Float = 10.0
    @Published var stairsDetected: Bool = false
    @Published var dropOffDetected: Bool = false

    // Scene
    @Published var sceneObjects: [SceneObject] = []
    @Published var sceneDescription: String = ""
    @Published var detectedText: String = ""
    @Published var personCount: Int = 0
    @Published var activeLens: String = "WIDE"

    // Guidance
    @Published var guidanceMode: GuidanceMode = .standard {
        didSet { guidanceEngine.guidanceMode = guidanceMode }
    }
    @Published var verbosity: Float = 0.5 {
        didSet { guidanceEngine.verbosity = verbosity }
    }
    @Published var arOverlayEnabled: Bool = true

    // Onboarding
    @Published var hasCompletedOnboarding: Bool = false

    // MARK: - Sub-engines

    var speechManager = SpeechManager()
    var hapticsManager = HapticsManager()
    private(set) lazy var guidanceEngine = GuidanceEngine(
        speechManager: speechManager,
        hapticsManager: hapticsManager
    )

    var voiceAssistant = VoiceAssistant()
    let locationManager = LocationManager()
    let worldModel = WorldModel()
    let accessibilityCoordinator = AccessibilityCoordinator()
    let sceneContext = SceneContextEngine()

    // MARK: - Internal

    let arSession = ARSession()
    private let meshAnalyzer = SceneMeshAnalyzer()
    var visionAnalyzer = VisionAnalyzer()
    private var cancellables = Set<AnyCancellable>()

    private var frameCount: Int = 0
    private let depthFrameSkip = 2
    private let visionFrameSkip = 5

    // Thermal monitoring
    private var thermalTimer: Timer?

    // Emergency handling
    private var lastEmergencyTime: Date = .distantPast

    // MARK: - Init

    override init() {
        super.init()
        arSession.delegate = self
        checkCapabilities()
        observeSubEngines()
        setupVoiceAssistant()
        locationManager.requestPermission()
        observeSceneContext()

        // Load saved preferences
        if let savedMode = UserDefaults.standard.string(forKey: "guidanceMode"),
           let mode = GuidanceMode(rawValue: savedMode) {
            guidanceMode = mode
        }
        verbosity = UserDefaults.standard.object(forKey: "verbosity") as? Float ?? 0.5
        arOverlayEnabled = UserDefaults.standard.object(forKey: "arOverlay") as? Bool ?? true
        hapticsManager.intensityMultiplier = UserDefaults.standard.object(forKey: "hapticIntensity") as? Float ?? 1.0
        hasCompletedOnboarding = UserDefaults.standard.bool(forKey: "onboardingComplete")
    }

    private func checkCapabilities() {
        depthSupported = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
        mode = depthSupported ? .depth : .vision
    }

    // MARK: - Voice Assistant Setup

    private func setupVoiceAssistant() {
        voiceAssistant.sceneContext = { [weak self] in
            guard let self = self else {
                return VoiceAssistant.SceneSnapshot(
                    objects: [], meshFeatures: [], nearestFeet: .infinity,
                    isIndoors: false, narration: "", direction: .center,
                    hazard: .safe, locationName: "", heading: "—", stepCount: 0,
                    roomType: .unknown, lightLevel: .normal, dominantColors: [],
                    activity: .standing, breadcrumbCount: 0,
                    backtrackDescription: "No path recorded.", stairsDetected: false,
                    dropOffDetected: false, detectedText: ""
                )
            }
            let feet = DistanceThreshold.feet(from: self.nearestMeters)
            return VoiceAssistant.SceneSnapshot(
                objects: self.visionAnalyzer.sceneObjects,
                meshFeatures: self.meshFeatures,
                nearestFeet: feet,
                isIndoors: self.isIndoors,
                narration: self.visionAnalyzer.liveNarration,
                direction: self.direction,
                hazard: self.hazardLevel,
                locationName: self.locationManager.locationName,
                heading: self.locationManager.headingString,
                stepCount: self.locationManager.stepCount,
                roomType: self.sceneContext.roomType,
                lightLevel: self.sceneContext.lightLevel,
                dominantColors: self.sceneContext.dominantColors,
                activity: self.sceneContext.activity,
                breadcrumbCount: self.sceneContext.breadcrumbs.count,
                backtrackDescription: self.sceneContext.backtrackDescription(),
                stairsDetected: self.stairsDetected,
                dropOffDetected: self.dropOffDetected,
                detectedText: self.detectedText
            )
        }

        voiceAssistant.systemControl = { [weak self] command in
            guard let self = self else { return }
            switch command {
            case .setTarget(let target):
                self.guidanceEngine.setTarget(target)
            case .clearTarget:
                self.guidanceEngine.clearTarget()
            }
        }

        voiceAssistant.speakResponse = { [weak self] text in
            self?.speechManager.speak(text, interrupt: true)
        }
    }

    // MARK: - Scene Context Observation

    private func observeSceneContext() {
        sceneContext.$emergencyTriggered
            .receive(on: RunLoop.main)
            .sink { [weak self] triggered in
                guard let self = self, triggered else { return }
                let now = Date()
                guard now.timeIntervalSince(self.lastEmergencyTime) > 10 else { return }
                self.lastEmergencyTime = now

                // Emergency shake detected
                self.hapticsManager.playHazardPattern(.dropOff)
                var msg = "Emergency mode activated. "
                if !self.locationManager.locationName.isEmpty {
                    msg += "You are near \(self.locationManager.locationName). "
                }
                msg += "Heading \(self.locationManager.headingString). "
                if self.hazardLevel == .danger {
                    msg += "Warning: immediate obstacle nearby. "
                } else {
                    msg += "Area appears clear. "
                }
                self.speechManager.speak(msg, interrupt: true)
                self.accessibilityCoordinator.announce(msg, priority: .danger)
            }
            .store(in: &cancellables)

        sceneContext.$lightLevel
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] level in
                guard let self = self, self.isRunning else { return }
                if let guidance = level.guidance {
                    self.speechManager.speak(guidance, interrupt: false)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Session Control

    func start() {
        guard !isRunning else { return }

        let config = ARWorldTrackingConfiguration()

        if depthSupported && ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.frameSemantics.insert(.sceneDepth)
            config.sceneReconstruction = .meshWithClassification
            config.environmentTexturing = .automatic
            mode = .depth
            statusText = "LiDAR Room Mapping active"
        } else {
            mode = .vision
            statusText = "Camera active"
        }

        // Enable light estimation for scene context
        config.isLightEstimationEnabled = true

        // Select Ultra-Wide camera if available for maximum field of view (ideal for hallways/close objects)
        if #available(iOS 14.5, *), let ultraWideFormat = ARWorldTrackingConfiguration.supportedVideoFormats.first(where: { $0.captureDeviceType == .builtInUltraWideCamera }) {
            config.videoFormat = ultraWideFormat
            activeLens = "ULTRA-WIDE"
        } else if let bestFormat = ARWorldTrackingConfiguration.supportedVideoFormats.first {
            config.videoFormat = bestFormat // Fallback: First = highest resolution wide
            activeLens = "WIDE"
        }

        arSession.run(config, options: [.resetTracking, .removeExistingAnchors])
        isRunning = true
        frameCount = 0
        locationManager.start()
        startThermalMonitoring()

        guidanceEngine.announceStart(mode: mode)
        accessibilityCoordinator.announceScreenChange("Eyesight is now active. \(mode.label) mode.")
    }

    func stop() {
        guard isRunning else { return }

        arSession.pause()
        isRunning = false
        statusText = "Paused"

        guidanceEngine.announceStop()
        meshAnalyzer.reset()
        visionAnalyzer.reset()
        worldModel.reset()
        sceneContext.reset()
        hapticsManager.stop()
        locationManager.stop()
        voiceAssistant.stopListening()
        stopThermalMonitoring()

        nearestMeters = .infinity
        direction = .center
        hazardLevel = .safe
        dropOffWarning = false
        trackingState = .normal
        meshFeatures = []
        isIndoors = false
        walkableWidth = 10.0
        stairsDetected = false
        dropOffDetected = false
        sceneObjects = []
        sceneDescription = ""
        detectedText = ""
        personCount = 0
    }

    func recenter() {
        guard isRunning else { return }
        let config = ARWorldTrackingConfiguration()
        if depthSupported && ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.frameSemantics.insert(.sceneDepth)
            config.sceneReconstruction = .meshWithClassification
        }
        config.isLightEstimationEnabled = true
        arSession.run(config, options: [.resetTracking, .removeExistingAnchors])
        meshAnalyzer.reset()
        visionAnalyzer.reset()
        worldModel.reset()
        statusText = "Recentered"
        speechManager.speak("Recentered.", interrupt: true)
    }

    // MARK: - Hold-to-Scan

    func startHoldToScan() {
        guidanceEngine.startScan(worldObjects: worldModel.trackedObjects)
    }

    func stopHoldToScan() {
        guidanceEngine.stopScan()
    }

    // MARK: - Thermal Monitoring

    private func startThermalMonitoring() {
        thermalTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.worldModel.updateThermalState()
                self?.visionAnalyzer.thermalThrottle = self?.worldModel.thermalLevel.frameSkipMultiplier ?? 1
            }
        }
    }

    private func stopThermalMonitoring() {
        thermalTimer?.invalidate()
        thermalTimer = nil
    }

    // MARK: - Save Preferences

    func savePreferences() {
        UserDefaults.standard.set(guidanceMode.rawValue, forKey: "guidanceMode")
        UserDefaults.standard.set(verbosity, forKey: "verbosity")
        UserDefaults.standard.set(arOverlayEnabled, forKey: "arOverlay")
        UserDefaults.standard.set(hapticsManager.intensityMultiplier, forKey: "hapticIntensity")
    }

    func completeOnboarding() {
        hasCompletedOnboarding = true
        UserDefaults.standard.set(true, forKey: "onboardingComplete")
    }

    // MARK: - Sub-engine Observation

    private func observeSubEngines() {
        guidanceEngine.$hazardLevel
            .receive(on: RunLoop.main)
            .sink { [weak self] level in self?.hazardLevel = level }
            .store(in: &cancellables)

        guidanceEngine.$direction
            .receive(on: RunLoop.main)
            .sink { [weak self] dir in self?.direction = dir }
            .store(in: &cancellables)

        visionAnalyzer.$sceneObjects
            .receive(on: RunLoop.main)
            .sink { [weak self] objects in self?.sceneObjects = objects }
            .store(in: &cancellables)

        visionAnalyzer.$sceneDescription
            .receive(on: RunLoop.main)
            .sink { [weak self] desc in self?.sceneDescription = desc }
            .store(in: &cancellables)

        visionAnalyzer.$detectedText
            .receive(on: RunLoop.main)
            .sink { [weak self] text in self?.detectedText = text }
            .store(in: &cancellables)

        visionAnalyzer.$personCount
            .receive(on: RunLoop.main)
            .sink { [weak self] count in self?.personCount = count }
            .store(in: &cancellables)

        // Wire user motion state to haptics — suppress pulsing when standing still
        sceneContext.$activity
            .receive(on: RunLoop.main)
            .sink { [weak self] (activity: SceneContextEngine.UserActivity) in
                self?.hapticsManager.isUserMoving = (activity == .walking)
                self?.guidanceEngine.updateUserMotion(isMoving: activity == .walking)
            }
            .store(in: &cancellables)

        // Wire room context to guidance engine for room-change narration
        sceneContext.$roomType
            .receive(on: RunLoop.main)
            .sink { [weak self] room in
                self?.guidanceEngine.updateRoomContext(room)
            }
            .store(in: &cancellables)
    }
}

// MARK: - ARSessionDelegate

extension EyesightEngine: @preconcurrency ARSessionDelegate {

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        frameCount += 1

        // Update tracking state
        updateTrackingState(frame.camera.trackingState)

        let thermalSkip = worldModel.thermalLevel.frameSkipMultiplier

        // Update scene context periodically (light, colors)
        if frameCount % 15 == 0 {
            sceneContext.updateLightLevel(from: frame)
        }
        if frameCount % 30 == 0 {
            sceneContext.detectColors(from: frame.capturedImage)
        }

        // Drop breadcrumbs while walking
        if frameCount % 60 == 0 {
            let pos = frame.camera.transform.columns.3
            sceneContext.dropBreadcrumb(at: SIMD3(pos.x, pos.y, pos.z))
        }

        switch mode {
        case .depth:
            if frameCount % (depthFrameSkip * thermalSkip) == 0 { processDepthFrame(frame) }
            if frameCount % (visionFrameSkip * thermalSkip) == 0 { processVisionFrame(frame) }
        case .vision:
            if frameCount % (3 * thermalSkip) == 0 { processVisionFrame(frame) }
        }

        // Update room type with scene objects + mesh features
        if frameCount % 60 == 0 {
            sceneContext.updateFromSceneObjects(sceneObjects, meshFeatures: meshFeatures)
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        statusText = "AR Error"
        trackingState = .notAvailable
        guidanceEngine.updateTrackingState(.notAvailable)

        if isRunning {
            let config = ARWorldTrackingConfiguration()
            if depthSupported && ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
                config.frameSemantics.insert(.sceneDepth)
                config.sceneReconstruction = .meshWithClassification
            }
            config.isLightEstimationEnabled = true
            session.run(config, options: [.resetTracking, .removeExistingAnchors])
        }
    }

    func sessionWasInterrupted(_ session: ARSession) {
        statusText = "Interrupted"
        trackingState = .limited(reason: "App interrupted")
        guidanceEngine.updateTrackingState(.limited(reason: "App interrupted"))
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        statusText = mode == .depth ? "LiDAR active" : "Camera active"
        trackingState = .normal
        guidanceEngine.updateTrackingState(.normal)
    }

    // MARK: - Tracking State

    private func updateTrackingState(_ arState: ARCamera.TrackingState) {
        switch arState {
        case .normal:
            trackingState = .normal
        case .notAvailable:
            trackingState = .notAvailable
        case .limited(let reason):
            let reasonStr: String
            switch reason {
            case .initializing: reasonStr = "Starting up"
            case .relocalizing: reasonStr = "Relocalizing"
            case .excessiveMotion: reasonStr = "Moving too fast"
            case .insufficientFeatures: reasonStr = "Not enough visual features"
            @unknown default: reasonStr = "Unknown"
            }
            trackingState = .limited(reason: reasonStr)
        }
        guidanceEngine.updateTrackingState(trackingState)
    }

    // MARK: - Frame Processing

    private func processDepthFrame(_ frame: ARFrame) {
        guard let anchors = arSession.currentFrame?.anchors.compactMap({ $0 as? ARMeshAnchor }), !anchors.isEmpty else {
            if mode == .depth { statusText = "Scanning Room..." }
            return
        }

        let result = meshAnalyzer.analyze(anchors: anchors, cameraTransform: frame.camera.transform)
        nearestMeters = result.nearestObstacleDistance
        direction = result.safestDirection
        dropOffWarning = result.dropOffDetected
        meshFeatures = result.features
        isIndoors = result.isIndoors
        walkableWidth = result.walkablePathWidth
        stairsDetected = result.stairsDetected
        dropOffDetected = result.dropOffDetected

        // Use FORWARD clear distance for display — this is what matters to the user
        // "How far ahead can I walk?" not "how close is the side wall?"
        let displayDist = result.forwardClearDistance < Float.infinity
            ? result.forwardClearDistance : nearestMeters
        let roomStr = sceneContext.roomType != .unknown ? " · \(sceneContext.roomType.rawValue)" : ""

        if displayDist < Float.infinity {
            let ftStr = DistanceThreshold.feetString(from: displayDist)
            let desc = string(for: result.features.first?.classification)
            statusText = "\(ftStr) ahead · \(desc)\(roomStr)"
        } else {
            statusText = "Clear ahead\(roomStr)"
        }

        // Fuse into WorldModel
        worldModel.fuse(
            meshResult: result,
            visionObjects: visionAnalyzer.sceneObjects,
            nearestMeters: nearestMeters,
            currentDirection: direction
        )

        guidanceEngine.processMeshResult(result, visionContext: visionAnalyzer.sceneObjects)

        // Accessibility announcements for critical hazards
        if result.dropOffDetected {
            accessibilityCoordinator.announce("Drop-off detected ahead", priority: .danger)
        }
        if result.stairsDetected {
            accessibilityCoordinator.announce("Stairs detected", priority: .hazard)
        }
    }

    private func processVisionFrame(_ frame: ARFrame) {
        visionAnalyzer.processFrame(frame.capturedImage)

        // Always update CV data for the overlay, regardless of mode
        if mode == .vision {
            direction = visionAnalyzer.estimatedDirection
            hazardLevel = visionAnalyzer.estimatedHazard
            let estFeet = visionAnalyzer.estimatedNearestFeet
            if estFeet < Float.infinity {
                nearestMeters = estFeet / 3.28084
                let ftStr = String(format: "%.0f ft", estFeet)
                statusText = visionAnalyzer.objectSummary.isEmpty
                    ? "\(ftStr) · Scanning" : "\(ftStr) · \(visionAnalyzer.objectSummary)"
            } else {
                nearestMeters = .infinity
                statusText = visionAnalyzer.objectSummary.isEmpty ? "Scanning" : visionAnalyzer.objectSummary
            }
        }

        // Fuse into WorldModel continuously for AR overlay stability
        worldModel.fuse(
            meshResult: nil,
            visionObjects: visionAnalyzer.sceneObjects,
            nearestMeters: nearestMeters,
            currentDirection: direction
        )

        // Pass vision to guidance engine. Guidance engine decides what to announce based on its own internal mode logic.
        guidanceEngine.processVisionResult(
            objects: visionAnalyzer.sceneObjects,
            hazard: visionAnalyzer.estimatedHazard,
            direction: visionAnalyzer.estimatedDirection,
            isVisionMode: mode == .vision
        )
    }
}

extension EyesightEngine {
    private func string(for classification: ARMeshClassification?) -> String {
        guard let c = classification else { return "Clear" }
        switch c {
        case .wall: return "Wall"
        case .floor: return "Floor"
        case .ceiling: return "Ceiling"
        case .table: return "Table"
        case .seat: return "Seat"
        case .window: return "Window"
        case .door: return "Door"
        case .none: fallthrough
        @unknown default: return "Object"
        }
    }
}
