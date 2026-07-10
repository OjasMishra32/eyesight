//
//  LocationManager.swift
//  Eyesight
//
//  GPS, compass heading, step counting, reverse geocoding.
//

import Combine
import CoreLocation
import CoreMotion

@MainActor
final class LocationManager: NSObject, ObservableObject {

    @Published private(set) var location: CLLocation?
    @Published private(set) var heading: CLHeading?
    @Published private(set) var speed: Double = 0
    @Published private(set) var stepCount: Int = 0
    @Published private(set) var locationName: String = ""

    private let clManager = CLLocationManager()
    private let pedometer = CMPedometer()
    private let geocoder = CLGeocoder()

    private var lastGeocode: Date = .distantPast
    private let geocodeInterval: TimeInterval = 30

    override init() {
        super.init()
        clManager.delegate = self
        clManager.desiredAccuracy = kCLLocationAccuracyBest
        clManager.headingFilter = 5
    }

    var headingString: String {
        guard let h = heading else { return "—" }
        let deg = h.magneticHeading
        if deg >= 337.5 || deg < 22.5  { return "N" }
        if deg < 67.5  { return "NE" }
        if deg < 112.5 { return "E" }
        if deg < 157.5 { return "SE" }
        if deg < 202.5 { return "S" }
        if deg < 247.5 { return "SW" }
        if deg < 292.5 { return "W" }
        return "NW"
    }

    var locationSummary: String {
        var parts: [String] = []
        if !locationName.isEmpty { parts.append("Near \(locationName)") }
        if stepCount > 0 { parts.append("\(stepCount) steps") }
        return parts.isEmpty ? "Location unavailable" : parts.joined(separator: ", ")
    }

    func requestPermission() {
        clManager.requestWhenInUseAuthorization()
    }

    func start() {
        clManager.startUpdatingLocation()
        clManager.startUpdatingHeading()
        startStepCounting()
    }

    func stop() {
        clManager.stopUpdatingLocation()
        clManager.stopUpdatingHeading()
        pedometer.stopUpdates()
    }

    private func startStepCounting() {
        guard CMPedometer.isStepCountingAvailable() else { return }
        pedometer.startUpdates(from: Date()) { [weak self] data, error in
            guard let data = data, error == nil else { return }
            Task { @MainActor [weak self] in
                self?.stepCount = data.numberOfSteps.intValue
            }
        }
    }

    private func reverseGeocode(_ location: CLLocation) {
        let now = Date()
        guard now.timeIntervalSince(lastGeocode) >= geocodeInterval else { return }
        lastGeocode = now

        geocoder.reverseGeocodeLocation(location) { [weak self] placemarks, error in
            guard let pm = placemarks?.first, error == nil else { return }
            let parts = [pm.name, pm.thoroughfare, pm.locality].compactMap { $0 }
            let name = parts.prefix(2).joined(separator: ", ")
            Task { @MainActor [weak self] in
                self?.locationName = name
            }
        }
    }
}

extension LocationManager: @preconcurrency CLLocationManagerDelegate {
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        location = loc
        speed = max(0, loc.speed)
        reverseGeocode(loc)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        heading = newHeading
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        print("[Location] Error: \(error.localizedDescription)")
    }
}
