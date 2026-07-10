//
//  EyesightTests.swift
//  EyesightTests
//
//  Tests for the navigation-critical pure logic: clock-face bearing
//  mapping, spoken distance rounding, and object-tracker confirmation
//  gating. A wrong answer in any of these walks someone into a wall.
//

import Testing
import Foundation
import CoreGraphics
@testable import Eyesight

struct ClockDirectionTests {

    @Test func deadAheadIsTwelve() {
        #expect(ClockDirection(bearingDegrees: 0) == .twelve)
        #expect(ClockDirection(bearingDegrees: 8) == .twelve)
        #expect(ClockDirection(bearingDegrees: -8) == .twelve)
    }

    @Test func leftIsCounterClockwise() {
        #expect(ClockDirection(bearingDegrees: -15) == .eleven)
        #expect(ClockDirection(bearingDegrees: -40) == .ten)
        #expect(ClockDirection(bearingDegrees: -70) == .nine)
    }

    @Test func rightIsClockwise() {
        #expect(ClockDirection(bearingDegrees: 15) == .one)
        #expect(ClockDirection(bearingDegrees: 40) == .two)
        #expect(ClockDirection(bearingDegrees: 70) == .three)
    }

    @Test func spokenFormsReadAsClockHours() {
        #expect(ClockDirection.twelve.spoken == "12 o'clock")
        #expect(ClockDirection.nine.spoken == "9 o'clock")
    }

    @Test func mapsBackToUIDirections() {
        #expect(ClockDirection.nine.direction == .farLeft)
        #expect(ClockDirection.twelve.direction == .center)
        #expect(ClockDirection.two.direction == .right)
    }
}

struct DirectionBearingTests {

    @Test func bearingSignConvention() {
        // Negative bearing = left, positive = right. Getting this
        // backwards steers users INTO obstacles.
        #expect(Direction.from(bearingDegrees: -45) == .farLeft)
        #expect(Direction.from(bearingDegrees: -20) == .left)
        #expect(Direction.from(bearingDegrees: 0) == .center)
        #expect(Direction.from(bearingDegrees: 20) == .right)
        #expect(Direction.from(bearingDegrees: 45) == .farRight)
    }
}

struct PhraseTests {

    @Test func armReachUnderTwoFeet() {
        #expect(Phrase.feet(1.0) == "arm's reach")
        #expect(Phrase.feet(1.7) == "arm's reach")
    }

    @Test func exactUnderTen() {
        #expect(Phrase.feet(3.2) == "3 feet")
        #expect(Phrase.feet(8.6) == "9 feet")
    }

    @Test func nearestFiveToThirty() {
        #expect(Phrase.feet(12.0) == "10 feet")
        #expect(Phrase.feet(13.0) == "15 feet")
        #expect(Phrase.feet(24.0) == "25 feet")
    }

    @Test func nearestTenBeyondThirty() {
        #expect(Phrase.feet(34.0) == "30 feet")
        #expect(Phrase.feet(47.0) == "50 feet")
    }

    @Test func metersConversion() {
        #expect(Phrase.feet(meters: 3.048) == "10 feet")
    }
}

@MainActor
struct ObjectTrackerTests {

    private func measurement(
        label: String = "chair",
        box: CGRect = CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2),
        distance: Float? = 2.0,
        category: SceneObject.ObjectCategory = .scene
    ) -> ObjectTracker.Measurement {
        ObjectTracker.Measurement(
            label: label, confidence: 0.8, boundingBox: box,
            category: category, hazardType: nil,
            distanceMeters: distance, distanceIsMeasured: true,
            bearingDegrees: 0
        )
    }

    @Test func singleFrameIsNotConfirmed() {
        let tracker = ObjectTracker()
        let confirmed = tracker.update(with: [measurement()])
        // One flickery frame must never reach the user's ears.
        #expect(confirmed.isEmpty)
    }

    @Test func secondFrameConfirms() {
        let tracker = ObjectTracker()
        _ = tracker.update(with: [measurement()])
        let confirmed = tracker.update(with: [measurement()])
        #expect(confirmed.count == 1)
        #expect(confirmed.first?.label == "chair")
    }

    @Test func trackIDStaysStableAcrossFrames() {
        let tracker = ObjectTracker()
        _ = tracker.update(with: [measurement()])
        let first = tracker.update(with: [measurement()])
        let second = tracker.update(with: [measurement()])
        #expect(first.first?.id == second.first?.id)
    }

    @Test func labelFlickerResolvesByMajorityVote() {
        let tracker = ObjectTracker()
        _ = tracker.update(with: [measurement(label: "cup")])
        _ = tracker.update(with: [measurement(label: "cup")])
        // Classifier wobbles once; the track keeps the majority label.
        let confirmed = tracker.update(with: [measurement(label: "mug")])
        #expect(confirmed.first?.label == "cup")
    }

    @Test func missingObjectAgesOut() {
        let tracker = ObjectTracker()
        _ = tracker.update(with: [measurement()])
        _ = tracker.update(with: [measurement()])
        for _ in 0..<6 { _ = tracker.update(with: []) }
        let confirmed = tracker.update(with: [])
        #expect(confirmed.isEmpty)
    }

    @Test func approachComputesPositiveClosingSpeed() async throws {
        let tracker = ObjectTracker()
        _ = tracker.update(with: [measurement(distance: 4.0)])
        // Same object re-measured closer — closing speed must be positive.
        var lastSpeed: Float = 0
        for d in [3.6, 3.2, 2.8] {
            try await Task.sleep(for: .milliseconds(150))
            let tracks = tracker.update(with: [measurement(distance: Float(d))])
            lastSpeed = tracks.first?.closingSpeed ?? 0
        }
        #expect(lastSpeed > 0)
    }

    @Test func distantBoxesAreSeparateTracks() {
        let tracker = ObjectTracker()
        let left = measurement(box: CGRect(x: 0.05, y: 0.4, width: 0.15, height: 0.2))
        let right = measurement(box: CGRect(x: 0.8, y: 0.4, width: 0.15, height: 0.2))
        _ = tracker.update(with: [left, right])
        let confirmed = tracker.update(with: [left, right])
        #expect(confirmed.count == 2)
        #expect(Set(confirmed.map(\.id)).count == 2)
    }
}
