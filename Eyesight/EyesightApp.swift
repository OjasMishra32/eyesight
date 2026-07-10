//
//  EyesightApp.swift
//  Eyesight
//
//  App entry point. Shows onboarding on first launch,
//  then the main ContentView.
//

import SwiftUI

@main
struct EyesightApp: App {
    @StateObject private var engine = EyesightEngine()

    var body: some Scene {
        WindowGroup {
            Group {
                if engine.hasCompletedOnboarding {
                    ContentView()
                } else {
                    OnboardingView()
                }
            }
            .environmentObject(engine)
        }
    }
}
