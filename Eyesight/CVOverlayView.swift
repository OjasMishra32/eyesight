//
//  CVOverlayView.swift
//  Eyesight
//
//  Real-time computer vision overlay with bounding boxes, corner ticks,
//  category-colored labels, distance readouts, edge danger glow,
//  and hazard warning strips. Shows every detected object like
//  a professional CV system.
//

import SwiftUI

// MARK: - CV Overlay

struct CVOverlayView: View {
    let objects: [SceneObject]
    let direction: Direction
    let hazardLevel: HazardLevel
    let nearestFeet: Float
    let isActive: Bool
    let walkableWidth: Float
    let stairsDetected: Bool
    let dropOffDetected: Bool
    let trackingState: TrackingState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            if isActive {
                ZStack {

                    // Edge danger glow
                    if hazardLevel != .safe {
                        dangerGlow(size: geo.size)
                    }

                    // BOUNDING BOXES — show every detected object
                    ForEach(objects.filter { $0.boundingBox != .zero }.prefix(25)) { obj in
                        BoundingBoxView(obj: obj, size: geo.size)
                    }

                    // Drop-off / stairs warning strip
                    if dropOffDetected || stairsDetected {
                        warningStrip(
                            text: dropOffDetected ? "⚠ DROP-OFF AHEAD" : "⚠ STAIRS DETECTED",
                            color: dropOffDetected ? .red : .yellow,
                            size: geo.size
                        )
                    }

                    // Tracking degradation warning
                    if !trackingState.isReliable {
                        trackingWarning(size: geo.size)
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - Danger Edge Glow

    private func dangerGlow(size: CGSize) -> some View {
        let color = hazardLevel.color
        let opacity = hazardLevel == .danger ? 0.4 : 0.15

        return ZStack {
            // Top edge
            LinearGradient(
                colors: [color.opacity(opacity), .clear],
                startPoint: .top, endPoint: .center
            )
            .frame(height: size.height * 0.15)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            // Bottom edge
            LinearGradient(
                colors: [color.opacity(opacity * 0.8), .clear],
                startPoint: .bottom, endPoint: .center
            )
            .frame(height: size.height * 0.15)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)

            // Direction-specific glow
            switch direction {
            case .left, .farLeft:
                LinearGradient(
                    colors: [color.opacity(opacity * 0.8), .clear],
                    startPoint: .leading, endPoint: .center
                )
                .frame(width: size.width * 0.15)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            case .right, .farRight:
                LinearGradient(
                    colors: [color.opacity(opacity * 0.8), .clear],
                    startPoint: .trailing, endPoint: .center
                )
                .frame(width: size.width * 0.15)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            case .center:
                EmptyView()
            }
        }
    }

    // MARK: - Warning Strip

    private func warningStrip(text: String, color: Color, size: CGSize) -> some View {
        VStack {
            Text(text)
                .font(.system(size: 13, weight: .heavy, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(color.opacity(0.85))
                )
            Spacer()
        }
        .padding(.top, size.height * 0.08)
    }

    // MARK: - Tracking Warning

    private func trackingWarning(size: CGSize) -> some View {
        VStack {
            Spacer()
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.yellow)
                Text(trackingState.statusMessage)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.5)))
            .padding(.bottom, size.height * 0.05)
        }
    }
}

// MARK: - Bounding Box View (like the reference CV image)

struct BoundingBoxView: View {
    let obj: SceneObject
    let size: CGSize

    private var boxColor: Color {
        if let h = obj.hazardType { return h.color }
        switch obj.category {
        case .person: return .orange
        case .hazard: return .red
        case .text:   return .purple
        case .scene:  return .cyan
        case .generic: return .gray
        }
    }

    // Convert Vision bounding box (normalized, origin bottom-left)
    // to screen coordinates (origin top-left)
    private var screenRect: CGRect {
        let bb = obj.boundingBox
        let x = bb.minX * size.width
        let y = (1.0 - bb.maxY) * size.height
        let w = bb.width * size.width
        let h = bb.height * size.height
        return CGRect(x: x, y: y, width: max(w, 30), height: max(h, 20))
    }

    var body: some View {
        let rect = screenRect
        let color = boxColor

        ZStack(alignment: .topLeading) {
            // Bounding box rectangle
            RoundedRectangle(cornerRadius: 2)
                .stroke(color, lineWidth: 2)
                .frame(width: rect.width, height: rect.height)
                .background(color.opacity(0.06))

            // Corner ticks (like real CV output)
            Canvas { context, canvasSize in
                let w = canvasSize.width
                let h = canvasSize.height
                let tickLen: CGFloat = min(12, min(w, h) * 0.3)
                let strokeWidth: CGFloat = 3

                var path = Path()

                // Top-left corner
                path.move(to: CGPoint(x: 0, y: tickLen))
                path.addLine(to: CGPoint(x: 0, y: 0))
                path.addLine(to: CGPoint(x: tickLen, y: 0))

                // Top-right corner
                path.move(to: CGPoint(x: w - tickLen, y: 0))
                path.addLine(to: CGPoint(x: w, y: 0))
                path.addLine(to: CGPoint(x: w, y: tickLen))

                // Bottom-left corner
                path.move(to: CGPoint(x: 0, y: h - tickLen))
                path.addLine(to: CGPoint(x: 0, y: h))
                path.addLine(to: CGPoint(x: tickLen, y: h))

                // Bottom-right corner
                path.move(to: CGPoint(x: w - tickLen, y: h))
                path.addLine(to: CGPoint(x: w, y: h))
                path.addLine(to: CGPoint(x: w, y: h - tickLen))

                context.stroke(path, with: .color(color), lineWidth: strokeWidth)
            }
            .frame(width: rect.width, height: rect.height)

            // Label tag (top-left, outside box)
            HStack(spacing: 3) {
                Text(obj.label.uppercased())
                    .font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundStyle(.white)

                if let ft = obj.estimatedFeet {
                    Text("\(Int(ft))ft")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.7))
                }

                // Confidence indicator
                Text("\(Int(obj.confidence * 100))%")
                    .font(.system(size: 7, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.5))
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(color.opacity(0.8))
            .clipShape(RoundedRectangle(cornerRadius: 2))
            .offset(y: -16)
        }
        .position(x: rect.midX, y: rect.midY)
    }
}
