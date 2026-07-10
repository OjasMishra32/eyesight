//
//  SonarRadarView.swift
//  Eyesight
//
//  Animated sonar radar mini-map showing detected objects as
//  colored dots around the user's position. Sweep line rotates
//  continuously. Objects pulse when first detected.
//  Premium glassmorphism card with concentric range rings.
//

import SwiftUI

struct SonarRadarView: View {
    let objects: [SceneObject]
    let direction: Direction
    let hazardLevel: HazardLevel
    let nearestFeet: Float

    @State private var sweepAngle: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let radarSize: CGFloat = 130
    private let accentCyan = Color(red: 0.2, green: 0.85, blue: 1.0)

    var body: some View {
        ZStack {
            // Background
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(
                    Circle().stroke(Color.white.opacity(0.1), lineWidth: 0.5)
                )

            // Concentric range rings
            ForEach([0.25, 0.5, 0.75, 1.0], id: \.self) { ratio in
                Circle()
                    .stroke(Color.white.opacity(0.06), lineWidth: 0.5)
                    .frame(width: radarSize * CGFloat(ratio), height: radarSize * CGFloat(ratio))
            }

            // Distance labels
            VStack {
                Spacer()
                Text("5ft")
                    .font(.system(size: 6, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.15))
                    .offset(y: -radarSize * 0.12)
            }
            .frame(height: radarSize * 0.5)

            // Cross-hairs
            Path { path in
                path.move(to: CGPoint(x: radarSize / 2, y: radarSize * 0.15))
                path.addLine(to: CGPoint(x: radarSize / 2, y: radarSize * 0.85))
            }
            .stroke(Color.white.opacity(0.05), lineWidth: 0.5)

            Path { path in
                path.move(to: CGPoint(x: radarSize * 0.15, y: radarSize / 2))
                path.addLine(to: CGPoint(x: radarSize * 0.85, y: radarSize / 2))
            }
            .stroke(Color.white.opacity(0.05), lineWidth: 0.5)

            // Sweep line (rotating)
            if !reduceMotion {
                SweepLine(angle: sweepAngle, color: accentCyan)
                    .frame(width: radarSize, height: radarSize)
            }

            // Direction indicator (where user is looking)
            directionIndicator
                .frame(width: radarSize, height: radarSize)

            // Object dots
            ForEach(objects.filter { $0.boundingBox != .zero || $0.estimatedFeet != nil }.prefix(8)) { obj in
                objectDot(obj)
            }

            // Center dot (user position)
            Circle()
                .fill(accentCyan)
                .frame(width: 6, height: 6)
                .shadow(color: accentCyan.opacity(0.6), radius: 4)

            // Hazard level ring
            if hazardLevel != .safe {
                Circle()
                    .stroke(hazardLevel.color.opacity(0.3), lineWidth: 2)
                    .frame(width: radarSize - 4, height: radarSize - 4)
                    .scaleEffect(hazardLevel == .danger ? 1.02 : 1.0)
            }
        }
        .frame(width: radarSize, height: radarSize)
        .onAppear {
            if !reduceMotion {
                withAnimation(.linear(duration: 3.0).repeatForever(autoreverses: false)) {
                    sweepAngle = 360
                }
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: - Direction Indicator

    private var directionIndicator: some View {
        GeometryReader { geo in
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let radius = geo.size.width * 0.35

            // Field of view cone (where camera is pointing)
            Path { path in
                path.move(to: center)
                path.addLine(to: CGPoint(
                    x: center.x - radius * 0.3,
                    y: center.y - radius
                ))
                path.addLine(to: CGPoint(
                    x: center.x + radius * 0.3,
                    y: center.y - radius
                ))
                path.closeSubpath()
            }
            .fill(accentCyan.opacity(0.08))
        }
    }

    // MARK: - Object Dot

    private func objectDot(_ obj: SceneObject) -> some View {
        let color: Color = {
            if obj.hazardType != nil { return .red }
            switch obj.category {
            case .person: return .orange
            case .hazard: return .red
            case .text:   return .purple
            case .scene:  return accentCyan
            case .generic: return .gray
            }
        }()

        // Map object position to radar coordinates
        let distance = min(obj.estimatedFeet ?? 10, 20)
        let normalizedDist = CGFloat(distance / 20.0) // 0-1 range
        let radarRadius = radarSize * 0.4 * normalizedDist

        // Direction to angle
        let angle: CGFloat = {
            switch obj.region {
            case .farLeft:  return -60
            case .left:     return -30
            case .center:   return 0
            case .right:    return 30
            case .farRight: return 60
            }
        }()

        let radians = (angle - 90) * .pi / 180
        let x = cos(radians) * radarRadius
        let y = sin(radians) * radarRadius

        return Circle()
            .fill(color)
            .frame(width: obj.category == .person ? 6 : 4, height: obj.category == .person ? 6 : 4)
            .shadow(color: color.opacity(0.5), radius: 3)
            .offset(x: x, y: y)
    }
}

// MARK: - Sweep Line

struct SweepLine: View {
    let angle: Double
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let radius = geo.size.width * 0.45

            // Sweep gradient
            Path { path in
                path.move(to: center)
                path.addLine(to: CGPoint(
                    x: center.x + radius * CGFloat(cos((angle - 90) * .pi / 180)),
                    y: center.y + radius * CGFloat(sin((angle - 90) * .pi / 180))
                ))
            }
            .stroke(
                color.opacity(0.4),
                lineWidth: 1.5
            )

            // Trailing glow
            Path { path in
                path.move(to: center)
                let startAngle = Angle(degrees: angle - 90 - 30)
                let endAngle = Angle(degrees: angle - 90)
                path.addArc(center: center, radius: radius,
                           startAngle: startAngle, endAngle: endAngle, clockwise: false)
                path.closeSubpath()
            }
            .fill(
                AngularGradient(
                    colors: [.clear, color.opacity(0.1)],
                    center: UnitPoint(x: 0.5, y: 0.5),
                    startAngle: Angle(degrees: angle - 30),
                    endAngle: Angle(degrees: angle)
                )
            )
        }
    }
}

// MARK: - Session Stats Bar

struct SessionStatsBar: View {
    let objectCount: Int
    let personCount: Int
    let roomType: String
    let isRunning: Bool
    @State private var sessionStart: Date = Date()
    @State private var elapsedTime: String = "0:00"
    @State private var timer: Timer?

    private let accentCyan = Color(red: 0.2, green: 0.85, blue: 1.0)

    var body: some View {
        HStack(spacing: 0) {
            statItem(icon: "clock", value: elapsedTime, label: "TIME")
            divider
            statItem(icon: "cube.transparent", value: "\(objectCount)", label: "OBJECTS")
            divider
            statItem(icon: "person.fill", value: "\(personCount)", label: "PEOPLE")
            divider
            statItem(icon: "location.fill", value: roomType, label: "ROOM")
        }
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
        )
        .onAppear {
            sessionStart = Date()
            timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
                let elapsed = Int(Date().timeIntervalSince(sessionStart))
                let minutes = elapsed / 60
                let seconds = elapsed % 60
                elapsedTime = "\(minutes):\(String(format: "%02d", seconds))"
            }
        }
        .onDisappear {
            timer?.invalidate()
        }
        .accessibilityHidden(true)
    }

    private func statItem(icon: String, value: String, label: String) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 8))
                    .foregroundStyle(accentCyan.opacity(0.5))
                Text(value)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            Text(label)
                .font(.system(size: 6, weight: .heavy, design: .monospaced))
                .foregroundStyle(.white.opacity(0.2))
                .tracking(0.8)
        }
        .frame(maxWidth: .infinity)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.06))
            .frame(width: 0.5, height: 24)
    }
}

// MARK: - Compass Heading

struct CompassHeadingView: View {
    let heading: Double  // 0-360 degrees
    let direction: Direction

    private let accentCyan = Color(red: 0.2, green: 0.85, blue: 1.0)

    var body: some View {
        HStack(spacing: 6) {
            // Compass ring
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.1), lineWidth: 1)
                    .frame(width: 22, height: 22)

                // North indicator
                Image(systemName: "location.north.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(accentCyan)
                    .rotationEffect(.degrees(-heading))
            }

            // Cardinal direction
            Text(cardinalDirection)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.5))

            Text("·")
                .foregroundStyle(.white.opacity(0.15))

            Text("\(Int(heading))°")
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.3))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 0.5))
        )
    }

    private var cardinalDirection: String {
        let h = heading
        if h >= 337.5 || h < 22.5 { return "N" }
        if h < 67.5  { return "NE" }
        if h < 112.5 { return "E" }
        if h < 157.5 { return "SE" }
        if h < 202.5 { return "S" }
        if h < 247.5 { return "SW" }
        if h < 292.5 { return "W" }
        return "NW"
    }
}

// MARK: - Depth Gradient Bar

struct DepthGradientBar: View {
    let nearestFeet: Float
    let maxFeet: Float = 30

    private let accentCyan = Color(red: 0.2, green: 0.85, blue: 1.0)

    var body: some View {
        VStack(spacing: 2) {
            // Labels
            HStack {
                Text("0")
                    .font(.system(size: 6, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.15))
                Spacer()
                Text("DEPTH")
                    .font(.system(size: 6, weight: .heavy, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.2))
                    .tracking(1)
                Spacer()
                Text("\(Int(maxFeet))ft")
                    .font(.system(size: 6, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.15))
            }

            // Gradient bar
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    // Background
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.white.opacity(0.04))

                    // Filled portion
                    let ratio = min(CGFloat(nearestFeet / maxFeet), 1.0)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(
                            LinearGradient(
                                colors: [.red, .orange, .yellow, .green, accentCyan],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: geo.size.width * ratio)
                        .animation(.easeOut(duration: 0.3), value: nearestFeet)

                    // Indicator tick
                    RoundedRectangle(cornerRadius: 1)
                        .fill(.white)
                        .frame(width: 2, height: 10)
                        .shadow(color: .white.opacity(0.4), radius: 3)
                        .offset(x: geo.size.width * ratio - 1)
                        .animation(.easeOut(duration: 0.3), value: nearestFeet)
                }
            }
            .frame(height: 6)
        }
    }
}

// MARK: - Safety Score Ring

struct SafetyScoreView: View {
    let hazardLevel: HazardLevel
    let nearestFeet: Float

    private var score: Int {
        if hazardLevel == .danger { return Int(min(30, nearestFeet * 3)) }
        if hazardLevel == .warn { return Int(min(70, 40 + nearestFeet * 3)) }
        return Int(min(100, 60 + nearestFeet * 4))
    }

    private var scoreColor: Color {
        if score < 30 { return .red }
        if score < 60 { return .orange }
        if score < 80 { return .yellow }
        return .green
    }

    var body: some View {
        ZStack {
            // Background ring
            Circle()
                .stroke(Color.white.opacity(0.06), lineWidth: 3)

            // Score ring
            Circle()
                .trim(from: 0, to: CGFloat(score) / 100.0)
                .stroke(scoreColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.5), value: score)

            // Score text
            VStack(spacing: 0) {
                Text("\(score)")
                    .font(.system(size: 14, weight: .black, design: .rounded))
                    .foregroundStyle(scoreColor)
                Text("SAFE")
                    .font(.system(size: 5, weight: .heavy, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.25))
                    .tracking(1)
            }
        }
        .frame(width: 42, height: 42)
    }
}
