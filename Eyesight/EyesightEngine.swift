//
//  EyesightEngine.swift
//  Eyesight
//
//  Central orchestrator. Three perception loops at different rates,
//  one guidance brain:
//
//    depth field  ~20 Hz  — collision authority (direct LiDAR samples)
//    mesh         ~10 Hz  — structure (stairs, doors, walls, drop-offs)
//    vision       ~3 Hz   — identity (people, vehicles, objects, signs)
//
//  Vision boxes are fused with LiDAR distances via the injected depth
//  sampler. On non-LiDAR devices the engine falls back to vision-only
//  mode with the ultra-wide lens (the ultra-wide format cannot be
//  combined with sceneDepth — doing so kills the AR session, which is
//  exactly what the old code did on every LiDAR phone).
//

import ARKit
import Combine
import UIKit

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

    // Structure
    @Published var meshFeatures: [SceneMeshAnalyzer.RoomFeature] = []
    @Published var isIndoors: Bool = false
    @Published var walkableWidth: Float = 10.0
    @Published var stairsDetected: Bool = false
    @Published var dropOffDetected: Bool = false
    @Published var depthCoverage: Float = 1.0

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

    let arSession = ARSession()
    let depthField = DepthFieldAnalyzer()
    private let meshAnalyzer = SceneMeshAnalyzer()
    var visionAnalyzer = VisionAnalyzer()
    private var cancellables = Set<AnyCancellable>()

    private var frameCount: Int = 0
    private var thermalTimer: Timer?
    private var lastEmergencyTime: Date = .distantPast
    private var meshNearestCache: Float = .infinity

    // MARK: - Init

    override init() {
        super.init()
        arSession.delegate = self
        checkCapabilities()
        observeSubEngines()
        setupVoiceAssistant()
        locationManager.requestPermission()
        observeSceneContext()

        // Vision gets metric distances straight from the LiDAR depth map.
        visionAnalyzer.depthSampler = { [weak self] rect in
            self?.depthField.sampleDistanceMeters(visionRect: rect)
        }

        if let savedMode = UserDefaults.standard.string(forKey: "guidanceMode"),
           let mode = GuidanceMode(rawValue: savedMode) {
            guidanceMode = mode
        }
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
            guard let self else {
                return VoiceAssistant.SceneSnapshot.empty
            }
            return VoiceAssistant.SceneSnapshot(
                objects: self.visionAnalyzer.sceneObjects,
                meshFeatures: self.meshFeatures,
                nearestFeet: DistanceThreshold.feet(from: self.nearestMeters),
                clearAheadFeet: self.clearAheadFeet(),
                isIndoors: self.isIndoors,
                direction: self.direction,
                hazard: self.hazardLevel,
                locationName: self.locationManager.locationName,
                heading: self.locationManager.headingString,
                stepCount: self.locationManager.stepCount,
                roomType: self.sceneContext.roomType,
                lightLevel: self.sceneContext.lightLevel,
                dominantColors: self.sceneContext.dominantColors,
                breadcrumbCount: self.sceneContext.breadcrumbs.count,
                backtrackDescription: self.sceneContext.backtrackDescription(),
                stairsDetected: self.stairsDetected,
                dropOffDetected: self.dropOffDetected,
                detectedText: self.detectedText
            )
        }

        voiceAssistant.systemControl = { [weak self] command in
            guard let self else { return }
            switch command {
            case .setTarget(let target):
                self.guidanceEngine.setTarget(target)
            case .clearTarget:
                self.guidanceEngine.clearTarget()
            case .startScan:
                self.startHoldToScan()
            }
        }

        voiceAssistant.speakResponse = { [weak self] text in
            self?.speechManager.speak(text, priority: .high, interruptCurrent: true)
        }

        voiceAssistant.audioSessionRestore = { [weak self] in
            self?.speechManager.reassertPlaybackSession()
        }
    }

    private func clearAheadFeet() -> Float {
        let field = depthField.latest
        guard field.sectorDistances.count == 7 else {
            return DistanceThreshold.feet(from: nearestMeters)
        }
        let corridor = min(field.sectorDistances[2], field.sectorDistances[3], field.sectorDistances[4])
        return DistanceThreshold.feet(from: min(corridor, nearestMeters))
    }

    // MARK: - Scene Context Observation

    private func observeSceneContext() {
        sceneContext.$emergencyTriggered
            .receive(on: RunLoop.main)
            .sink { [weak self] triggered in
                guard let self, triggered else { return }
                let now = Date()
                guard now.timeIntervalSince(self.lastEmergencyTime) > 10 else { return }
                self.lastEmergencyTime = now

                self.hapticsManager.playHazardPattern(.dropOff)
                var msg = "Emergency."
                if !self.locationManager.locationName.isEmpty {
                    msg += " Near \(self.locationManager.locationName)."
                }
                msg += " Heading \(self.locationManager.headingString)."
                msg += self.hazardLevel == .danger ? " Obstacle close." : " Area clear."
                self.speechManager.speak(msg, priority: .critical)
                self.accessibilityCoordinator.announce(msg, priority: .danger)
            }
            .store(in: &cancellables)

        sceneContext.$lightLevel
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] level in
                guard let self, self.isRunning else { return }
                if let guidance = level.guidance {
                    self.speechManager.speak(guidance, priority: .low, key: "light")
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Session Control

    func start() {
        guard !isRunning else { return }

        arSession.run(makeConfiguration(), options: [.resetTracking, .removeExistingAnchors])
        isRunning = true
        frameCount = 0
        statusText = mode == .depth ? "LiDAR mapping" : "Camera active"
        locationManager.start()
        startThermalMonitoring()

        guidanceEngine.announceStart(mode: mode)
        accessibilityCoordinator.announceScreenChange("Eyesight active. \(mode.label).")
    }

    private func makeConfiguration() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()

        if depthSupported {
            config.frameSemantics.insert(.sceneDepth)
            if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
                config.frameSemantics.insert(.smoothedSceneDepth)
            }
            if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
                config.sceneReconstruction = .meshWithClassification
            }
            mode = .depth
            activeLens = "WIDE"
            // sceneDepth is registered to the wide camera — never combine
            // it with the ultra-wide video format.
        } else {
            mode = .vision
            if let ultraWide = ARWorldTrackingConfiguration.supportedVideoFormats
                .first(where: { $0.captureDeviceType == .builtInUltraWideCamera }) {
                config.videoFormat = ultraWide
                activeLens = "ULTRA-WIDE"
            } else {
                activeLens = "WIDE"
            }
        }

        config.isLightEstimationEnabled = true
        return config
    }

    func stop() {
        guard isRunning else { return }

        arSession.pause()
        isRunning = false
        statusText = "Paused"

        guidanceEngine.announceStop()
        guidanceEngine.reset()
        meshAnalyzer.reset()
        visionAnalyzer.reset()
        depthField.reset()
        worldModel.reset()
        sceneContext.reset()
        hapticsManager.stop()
        locationManager.stop()
        voiceAssistant.stopListening()
        stopThermalMonitoring()

        nearestMeters = .infinity
        meshNearestCache = .infinity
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
        depthCoverage = 1.0
    }

    func recenter() {
        guard isRunning else { return }
        arSession.run(makeConfiguration(), options: [.resetTracking, .removeExistingAnchors])
        meshAnalyzer.reset()
        visionAnalyzer.reset()
        depthField.reset()
        worldModel.reset()
        guidanceEngine.reset()
        statusText = "Recentered"
        speechManager.speak("Recentered.", priority: .high)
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

    // MARK: - Preferences

    func savePreferences() {
        UserDefaults.standard.set(guidanceMode.rawValue, forKey: "guidanceMode")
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

        visionAnalyzer.$objectSummary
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

        sceneContext.$activity
            .receive(on: RunLoop.main)
            .sink { [weak self] (activity: SceneContextEngine.UserActivity) in
                self?.hapticsManager.isUserMoving = (activity == .walking)
                self?.guidanceEngine.updateUserMotion(isMoving: activity == .walking)
            }
            .store(in: &cancellables)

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
        updateTrackingState(frame.camera.trackingState)

        let thermalSkip = worldModel.thermalLevel.frameSkipMultiplier

        // Ambient context on a slow cadence.
        if frameCount % 15 == 0 { sceneContext.updateLightLevel(from: frame) }
        if frameCount % 30 == 0 { sceneContext.detectColors(from: frame.capturedImage) }
        if frameCount % 60 == 0 {
            let pos = frame.camera.transform.columns.3
            sceneContext.dropBreadcrumb(at: SIMD3(pos.x, pos.y, pos.z))
            sceneContext.updateFromSceneObjects(
                sceneObjects,
                meshFeatures: meshFeatures,
                contextLabels: visionAnalyzer.sceneContextLabels
            )
        }

        switch mode {
        case .depth:
            if frameCount % (3 * thermalSkip) == 0 { processDepthFieldFrame(frame) }
            if frameCount % (6 * thermalSkip) == 0 { processMeshFrame(frame) }
            if frameCount % (3 * thermalSkip) == 1 { processVisionFrame(frame) }
        case .vision:
            if frameCount % (3 * thermalSkip) == 0 { processVisionFrame(frame) }
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        statusText = "AR error — restarting"
        trackingState = .notAvailable
        guidanceEngine.updateTrackingState(.notAvailable)
        if isRunning {
            session.run(makeConfiguration(), options: [.resetTracking, .removeExistingAnchors])
        }
    }

    func sessionWasInterrupted(_ session: ARSession) {
        statusText = "Interrupted"
        trackingState = .limited(reason: "App interrupted")
        guidanceEngine.updateTrackingState(trackingState)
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
            case .insufficientFeatures: reasonStr = "Low visual detail"
            @unknown default: reasonStr = "Unknown"
            }
            trackingState = .limited(reason: reasonStr)
        }
        guidanceEngine.updateTrackingState(trackingState)
    }

    // MARK: - Frame Processing

    private func processDepthFieldFrame(_ frame: ARFrame) {
        let field = depthField.analyze(frame: frame)
        depthCoverage = field.coverage

        nearestMeters = min(field.nearestDistance, meshNearestCache)
        dropOffWarning = field.groundDropConfirmed || dropOffDetected

        guidanceEngine.processDepthField(field, visionContext: visionAnalyzer.sceneObjects)

        let roomStr = sceneContext.roomType != .unknown ? " · \(sceneContext.roomType.rawValue)" : ""
        if nearestMeters < .infinity {
            statusText = "\(DistanceThreshold.feetString(from: nearestMeters)) ahead\(roomStr)"
        } else {
            statusText = "Clear\(roomStr)"
        }
    }

    private func processMeshFrame(_ frame: ARFrame) {
        let anchors = frame.anchors.compactMap { $0 as? ARMeshAnchor }
        guard !anchors.isEmpty else {
            if mode == .depth && meshFeatures.isEmpty { statusText = "Scanning room…" }
            return
        }

        let result = meshAnalyzer.analyze(anchors: anchors, cameraTransform: frame.camera.transform)
        meshNearestCache = result.nearestObstacleDistance
        meshFeatures = result.features
        isIndoors = result.isIndoors
        walkableWidth = result.walkablePathWidth
        stairsDetected = result.stairsDetected
        dropOffDetected = result.dropOffDetected

        worldModel.fuse(
            meshResult: result,
            visionObjects: visionAnalyzer.sceneObjects,
            nearestMeters: nearestMeters,
            currentDirection: direction
        )

        guidanceEngine.processMeshResult(result, visionContext: visionAnalyzer.sceneObjects)

        if result.dropOffDetected {
            accessibilityCoordinator.announce("Drop-off ahead", priority: .danger)
        }
        if result.stairsDetected {
            accessibilityCoordinator.announce("Stairs detected", priority: .hazard)
        }
    }

    private func processVisionFrame(_ frame: ARFrame) {
        // Horizontal FOV of the portrait view = FOV along the buffer's
        // vertical axis (the frame is landscape; portrait swaps axes).
        let fy = frame.camera.intrinsics[1][1]
        let imageH = Float(frame.camera.imageResolution.height)
        if fy > 0 {
            visionAnalyzer.horizontalFOVDegrees = 2 * atan(imageH / (2 * fy)) * 180 / .pi
        }

        visionAnalyzer.processFrame(frame.capturedImage, orientation: .right)

        if mode == .vision {
            direction = visionAnalyzer.estimatedDirection
            hazardLevel = visionAnalyzer.estimatedHazard
            let estFeet = visionAnalyzer.estimatedNearestFeet
            nearestMeters = estFeet < .infinity ? estFeet / 3.28084 : .infinity
            statusText = visionAnalyzer.objectSummary.isEmpty
                ? "Scanning" : visionAnalyzer.objectSummary

            worldModel.fuse(
                meshResult: nil,
                visionObjects: visionAnalyzer.sceneObjects,
                nearestMeters: nearestMeters,
                currentDirection: direction
            )
        }

        guidanceEngine.processVisionObjects(
            visionAnalyzer.sceneObjects,
            isVisionMode: mode == .vision
        )
    }
}
