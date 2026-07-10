//
//  CameraPreview.swift
//  Eyesight
//
//  UIViewRepresentable wrapping ARSCNView. Shows the live camera
//  feed with mesh wireframe overlay and smooth AR ground-plane
//  chevron path using REAL floor height from LiDAR mesh data.
//  Chevrons are created ONCE and repositioned smoothly each frame
//  to avoid jitter.
//

import ARKit
import SceneKit
import SwiftUI

struct CameraPreview: UIViewRepresentable {
    let session: ARSession
    let direction: Direction
    let hazardLevel: HazardLevel
    let distanceMeters: Float

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView()
        view.session = session
        view.delegate = context.coordinator
        view.automaticallyUpdatesLighting = true
        view.rendersCameraGrain = false
        view.antialiasingMode = .multisampling4X
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {
        context.coordinator.updatePath(direction: direction, hazard: hazardLevel, distanceMeters: distanceMeters, in: uiView)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    class Coordinator: NSObject, ARSCNViewDelegate {
        private var pathNode: SCNNode?
        private var chevronNodes: [SCNNode] = []
        private var detectedFloorY: Float? = nil
        private var smoothDirection: Float = 0.0  // Smoothed direction for fluid movement
        private let numChevrons = 5

        func renderer(_ renderer: SCNSceneRenderer, didAdd node: SCNNode, for anchor: ARAnchor) {
            guard let meshAnchor = anchor as? ARMeshAnchor else { return }
            extractFloorHeight(from: meshAnchor)
            if let meshNode = MeshVisualizer.buildGeometry(from: meshAnchor) {
                node.addChildNode(meshNode)
            }
        }

        func renderer(_ renderer: SCNSceneRenderer, didUpdate node: SCNNode, for anchor: ARAnchor) {
            guard let meshAnchor = anchor as? ARMeshAnchor else { return }
            extractFloorHeight(from: meshAnchor)
            node.childNodes.forEach { $0.removeFromParentNode() }
            if let meshNode = MeshVisualizer.buildGeometry(from: meshAnchor) {
                node.addChildNode(meshNode)
            }
        }

        /// Extract actual floor Y coordinate from mesh classification data
        private func extractFloorHeight(from meshAnchor: ARMeshAnchor) {
            let geometry = meshAnchor.geometry
            guard let classificationMap = geometry.classification else { return }
            let transform = meshAnchor.transform

            let faceStride = max(1, geometry.faces.count / 50)
            for i in stride(from: 0, to: geometry.faces.count, by: faceStride) {
                guard i < classificationMap.count else { continue }

                let rawValue = classificationMap.buffer.contents()
                    .advanced(by: i * MemoryLayout<UInt8>.stride)
                    .assumingMemoryBound(to: UInt8.self)
                    .pointee

                guard rawValue == 2 else { continue } // floor

                let vertexIndex = Int(geometry.faces.buffer.contents()
                    .advanced(by: i * geometry.faces.indexCountPerPrimitive * geometry.faces.bytesPerIndex)
                    .assumingMemoryBound(to: UInt32.self)
                    .pointee)

                guard vertexIndex < geometry.vertices.count else { continue }

                let vertexStride = geometry.vertices.stride
                let vertexPointer = geometry.vertices.buffer.contents()
                    .advanced(by: vertexIndex * vertexStride)

                let localX = vertexPointer.assumingMemoryBound(to: Float.self).pointee
                let localY = vertexPointer.advanced(by: 4).assumingMemoryBound(to: Float.self).pointee
                let localZ = vertexPointer.advanced(by: 8).assumingMemoryBound(to: Float.self).pointee

                let localPos = simd_float4(localX, localY, localZ, 1)
                let worldPos = transform * localPos

                if let existing = detectedFloorY {
                    detectedFloorY = existing * 0.9 + worldPos.y * 0.1
                } else {
                    detectedFloorY = worldPos.y
                }
                return
            }
        }

        func updatePath(direction: Direction, hazard: HazardLevel, distanceMeters: Float, in view: ARSCNView) {
            guard let pointOfView = view.pointOfView else { return }

            // Create path node and chevrons ONCE (no jitter from rebuild)
            if pathNode == nil {
                pathNode = SCNNode()
                view.scene.rootNode.addChildNode(pathNode!)

                // Pre-create chevron nodes
                for i in 0..<numChevrons {
                    let fadeOpacity = CGFloat(1.0 - (Float(i) / Float(numChevrons)) * 0.6)
                    let scale = 1.0 - (Float(i) / Float(numChevrons)) * 0.3
                    let chevron = createChevron(
                        color: UIColor(red: 0.2, green: 1.0, blue: 0.4, alpha: 0.8),
                        opacity: fadeOpacity
                    )
                    chevron.scale = SCNVector3(scale, scale, scale)
                    pathNode!.addChildNode(chevron)
                    chevronNodes.append(chevron)
                }
            }

            // Hide all in danger
            if hazard == .danger {
                pathNode?.isHidden = true
                return
            }
            pathNode?.isHidden = false

            // Smoothly interpolate direction
            let targetDirection: Float
            switch direction {
            case .farLeft:  targetDirection = -1.0
            case .left:     targetDirection = -0.45
            case .center:   targetDirection = 0.0
            case .right:    targetDirection = 0.45
            case .farRight: targetDirection = 1.0
            }
            // Lerp toward target (smooth, no snap)
            smoothDirection += (targetDirection - smoothDirection) * 0.15

            // Update chevron color based on hazard
            let pathColor: UIColor
            switch hazard {
            case .safe:   pathColor = UIColor(red: 0.2, green: 1.0, blue: 0.4, alpha: 0.8)
            case .warn:   pathColor = UIColor(red: 1.0, green: 0.8, blue: 0.1, alpha: 0.8)
            case .danger: pathColor = .red
            }

            // Floor Position
            let cameraY = pointOfView.simdWorldPosition.y
            let floorY: Float
            if let realFloor = detectedFloorY {
                floorY = realFloor + 0.02
            } else {
                floorY = cameraY - 1.5
            }

            let spacing: Float = 0.6
            let startOffset: Float = 0.9

            let cameraForward = -pointOfView.simdWorldTransform.columns.2
            let cameraRight = pointOfView.simdWorldTransform.columns.0
            let forwardDir = simd_make_float3(cameraForward)
            let rightDir = simd_make_float3(cameraRight)
            let forwardAngle = atan2(-forwardDir.x, -forwardDir.z)

            for i in 0..<numChevrons {
                guard i < chevronNodes.count else { break }
                let chevron = chevronNodes[i]
                let dist = startOffset + Float(i) * spacing

                // Progressive curve (smooth parabolic)
                let t = Float(i) / Float(numChevrons)
                let lateralOffset = smoothDirection * t * t

                // World position
                let forwardPos = forwardDir * dist
                let rightPos = rightDir * lateralOffset
                let basePos = pointOfView.simdWorldPosition + forwardPos + rightPos
                let targetPos = SIMD3<Float>(basePos.x, floorY, basePos.z)

                // Smooth position (lerp from current to target)
                let currentPos = chevron.simdPosition
                if currentPos == .zero {
                    chevron.simdPosition = targetPos
                } else {
                    chevron.simdPosition = currentPos + (targetPos - currentPos) * 0.3
                }

                // Rotation
                let curveAngle = atan2(lateralOffset, dist)
                chevron.eulerAngles = SCNVector3(x: -.pi / 2, y: forwardAngle + curveAngle, z: 0)

                // Obstacle Occlusion
                // If this chevron is physically further away than the nearest obstacle, HIDE IT
                // This prevents the path from drawing "through" walls (the X-Ray effect).
                // Subtract 0.2m so the path ends slightly *before* the wall
                let isOccluded = dist > (distanceMeters - 0.2)
                chevron.isHidden = isOccluded

                // Update color and opacity for un-occluded chevrons
                if !isOccluded {
                    let fadeOpacity = CGFloat(1.0 - (Float(i) / Float(numChevrons)) * 0.6)
                    chevron.geometry?.firstMaterial?.diffuse.contents = pathColor.withAlphaComponent(fadeOpacity)
                    chevron.geometry?.firstMaterial?.emission.contents = pathColor.withAlphaComponent(fadeOpacity * 0.9)
                }
            }
        }

        private func createChevron(color: UIColor, opacity: CGFloat) -> SCNNode {
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 0, y: 0.12))
            path.addLine(to: CGPoint(x: 0.12, y: -0.12))
            path.addLine(to: CGPoint(x: 0.08, y: -0.15))
            path.addLine(to: CGPoint(x: 0, y: 0.02))
            path.addLine(to: CGPoint(x: -0.08, y: -0.15))
            path.addLine(to: CGPoint(x: -0.12, y: -0.12))
            path.close()

            let shape = SCNShape(path: path, extrusionDepth: 0.005)
            let material = SCNMaterial()
            material.diffuse.contents = color.withAlphaComponent(opacity)
            material.emission.contents = color.withAlphaComponent(opacity * 0.9)
            material.isDoubleSided = true
            material.blendMode = .add
            material.writesToDepthBuffer = false
            material.readsFromDepthBuffer = false

            shape.materials = [material]

            let node = SCNNode(geometry: shape)
            node.opacity = opacity
            return node
        }
    }
}
