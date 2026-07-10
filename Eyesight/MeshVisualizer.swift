//
//  MeshVisualizer.swift
//  Eyesight
//
//  Meta Quest-style room mapping visualization.
//  Renders the ARMeshAnchor triangulated wireframe directly in
//  the 3D scene: floors get cyan grid lines with faint fill,
//  walls get white wireframe, obstacles get colored outlines.
//

import ARKit
import SceneKit

enum MeshVisualizer {

    /// Build per-face classified mesh. Each face gets its own material
    /// based on ARMeshClassification, producing the Meta Quest look.
    static func buildGeometry(from meshAnchor: ARMeshAnchor) -> SCNNode? {
        let meshGeometry = meshAnchor.geometry

        // Vertices
        let vertexCount = meshGeometry.vertices.count
        let vertexSource = SCNGeometrySource(
            buffer: meshGeometry.vertices.buffer,
            vertexFormat: meshGeometry.vertices.format,
            semantic: .vertex,
            vertexCount: vertexCount,
            dataOffset: meshGeometry.vertices.offset,
            dataStride: meshGeometry.vertices.stride
        )

        // Normals
        let normalSource = SCNGeometrySource(
            buffer: meshGeometry.normals.buffer,
            vertexFormat: meshGeometry.normals.format,
            semantic: .normal,
            vertexCount: meshGeometry.normals.count,
            dataOffset: meshGeometry.normals.offset,
            dataStride: meshGeometry.normals.stride
        )

        let faceCount = meshGeometry.faces.count
        guard faceCount > 0 else { return nil }

        // === Classify faces into groups ===
        var floorFaces: [UInt32] = []
        var wallFaces: [UInt32] = []
        var doorFaces: [UInt32] = []
        var furnitureFaces: [UInt32] = []
        var otherFaces: [UInt32] = []

        let classPtr: UnsafeMutablePointer<UInt8>?
        if let classBuffer = meshGeometry.classification {
            classPtr = classBuffer.buffer.contents()
                .advanced(by: classBuffer.offset)
                .assumingMemoryBound(to: UInt8.self)
        } else {
            classPtr = nil
        }

        let indexBuffer = meshGeometry.faces.buffer.contents()
            .advanced(by: meshGeometry.faces.indexCountPerPrimitive == 3 ? 0 : 0)
        let bytesPerIndex = meshGeometry.faces.bytesPerIndex

        for faceIdx in 0..<faceCount {
            let classification: ARMeshClassification
            if let ptr = classPtr {
                classification = ARMeshClassification(rawValue: Int(ptr[faceIdx])) ?? .none
            } else {
                classification = .none
            }

            // Read the 3 indices for this triangle
            let faceOffset = faceIdx * 3
            var i0: UInt32 = 0, i1: UInt32 = 0, i2: UInt32 = 0

            if bytesPerIndex == 4 {
                let ptr = indexBuffer.assumingMemoryBound(to: UInt32.self)
                i0 = ptr[faceOffset]; i1 = ptr[faceOffset + 1]; i2 = ptr[faceOffset + 2]
            } else {
                let ptr = indexBuffer.assumingMemoryBound(to: UInt16.self)
                i0 = UInt32(ptr[faceOffset]); i1 = UInt32(ptr[faceOffset + 1]); i2 = UInt32(ptr[faceOffset + 2])
            }

            switch classification {
            case .floor:
                floorFaces.append(contentsOf: [i0, i1, i2])
            case .wall:
                wallFaces.append(contentsOf: [i0, i1, i2])
            case .door:
                doorFaces.append(contentsOf: [i0, i1, i2])
            case .table, .seat:
                furnitureFaces.append(contentsOf: [i0, i1, i2])
            case .ceiling:
                // Skip ceiling — visual noise
                break
            case .window:
                wallFaces.append(contentsOf: [i0, i1, i2])
            case .none:
                otherFaces.append(contentsOf: [i0, i1, i2])
            @unknown default:
                otherFaces.append(contentsOf: [i0, i1, i2])
            }
        }

        // === Build parent node with child for each classification ===
        let parentNode = SCNNode()

        // Floor: cyan wireframe + faint fill (the Meta Quest look)
        if !floorFaces.isEmpty {
            // Wireframe layer (prominent)
            let wireNode = makeNode(
                sources: [vertexSource, normalSource],
                indices: floorFaces,
                color: UIColor(red: 0.0, green: 0.85, blue: 1.0, alpha: 0.35),
                fillMode: .lines,
                lineWidth: 1.5
            )
            parentNode.addChildNode(wireNode)

            // Faint solid fill underneath
            let fillNode = makeNode(
                sources: [vertexSource, normalSource],
                indices: floorFaces,
                color: UIColor(red: 0.0, green: 0.7, blue: 0.9, alpha: 0.06),
                fillMode: .fill,
                lineWidth: 0
            )
            parentNode.addChildNode(fillNode)
        }

        // Walls: white/blue wireframe (characteristic room scan look)
        if !wallFaces.isEmpty {
            let node = makeNode(
                sources: [vertexSource, normalSource],
                indices: wallFaces,
                color: UIColor(red: 0.7, green: 0.8, blue: 1.0, alpha: 0.18),
                fillMode: .lines,
                lineWidth: 1.0
            )
            parentNode.addChildNode(node)
        }

        // Doors: green wireframe + glow
        if !doorFaces.isEmpty {
            let wireNode = makeNode(
                sources: [vertexSource, normalSource],
                indices: doorFaces,
                color: UIColor(red: 0.2, green: 1.0, blue: 0.4, alpha: 0.4),
                fillMode: .lines,
                lineWidth: 2.0
            )
            parentNode.addChildNode(wireNode)

            let fillNode = makeNode(
                sources: [vertexSource, normalSource],
                indices: doorFaces,
                color: UIColor(red: 0.1, green: 0.9, blue: 0.3, alpha: 0.08),
                fillMode: .fill,
                lineWidth: 0
            )
            parentNode.addChildNode(fillNode)
        }

        // Furniture: orange wireframe
        if !furnitureFaces.isEmpty {
            let node = makeNode(
                sources: [vertexSource, normalSource],
                indices: furnitureFaces,
                color: UIColor(red: 1.0, green: 0.6, blue: 0.1, alpha: 0.25),
                fillMode: .lines,
                lineWidth: 1.0
            )
            parentNode.addChildNode(node)
        }

        // Other: very faint wireframe
        if !otherFaces.isEmpty {
            let node = makeNode(
                sources: [vertexSource, normalSource],
                indices: otherFaces,
                color: UIColor(white: 0.6, alpha: 0.06),
                fillMode: .lines,
                lineWidth: 0.5
            )
            parentNode.addChildNode(node)
        }

        return parentNode.childNodes.isEmpty ? nil : parentNode
    }

    // MARK: - Helpers

    private static func makeNode(
        sources: [SCNGeometrySource],
        indices: [UInt32],
        color: UIColor,
        fillMode: SCNFillMode,
        lineWidth: CGFloat
    ) -> SCNNode {
        let indexData = Data(bytes: indices, count: indices.count * MemoryLayout<UInt32>.size)
        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .triangles,
            primitiveCount: indices.count / 3,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(sources: sources, elements: [element])

        let material = SCNMaterial()
        material.diffuse.contents = color
        material.emission.contents = color.withAlphaComponent(color.cgColor.alpha * 0.5)
        material.fillMode = fillMode
        material.lightingModel = .constant
        material.isDoubleSided = true
        material.writesToDepthBuffer = false
        material.readsFromDepthBuffer = true

        if fillMode == .fill {
            material.blendMode = .add
            material.transparencyMode = .aOne
        }

        geometry.materials = [material]

        let node = SCNNode(geometry: geometry)
        return node
    }
}
