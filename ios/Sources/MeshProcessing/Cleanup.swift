import Foundation
import simd

/// Topological cleanup of a triangle mesh: connected components, floater removal,
/// conservative non-manifold edge removal, winding repair and area-weighted normals.
///
/// Every function is pure: inputs are never mutated and a new mesh is returned. Work is
/// done on flat arrays built from `EdgeTable` (sorted edge uses) and `UnionFind`; there are
/// no per-edge objects. Faces with an out-of-range index belong to no component and are
/// dropped by every function that removes faces.
enum MeshCleanup {
    /// Default floater area threshold in square meters: a component whose total area is
    /// below 0.02 m^2 (about a 14 cm by 14 cm square) is treated as noise. A 5 cm cube
    /// (0.015 m^2) is removed; a 1 m cube (6 m^2) is kept.
    static let defaultMinimumArea: Float = 0.02
    /// Default floater triangle threshold: a component with fewer than 20 triangles is
    /// treated as noise whatever its area (stray slivers and fans of a few faces).
    static let defaultMinimumTriangles: Int = 20

    /// Connected components of a mesh by shared edges.
    struct Components: Equatable {
        /// Number of components; ids run over `0 ..< count`.
        let count: Int
        /// Component id per face, or -1 for a face with an out-of-range index.
        let faceComponent: [Int32]
    }

    /// True when all three corner indices of face `t` are in range.
    private static func hasValidCorners(_ mesh: TriangleMesh, _ t: Int) -> Bool {
        let n = mesh.positions.count
        return Int(mesh.indices[3 * t]) < n && Int(mesh.indices[3 * t + 1]) < n && Int(mesh.indices[3 * t + 2]) < n
    }

    /// Area of face `t`, or 0 when it is out of range or not finite.
    private static func safeArea(_ mesh: TriangleMesh, _ t: Int) -> Float {
        let area = MeshTopology.area(mesh, t)
        return area.isFinite ? area : 0
    }

    /// Groups faces into components: two faces are joined when they share an edge (two
    /// common vertex indices). Faces touching only at a vertex stay separate. Component ids
    /// are assigned in order of each component's first face.
    static func connectedComponents(_ mesh: TriangleMesh) -> Components {
        let faces = mesh.triangleCount
        let table = EdgeTable(mesh: mesh)
        var sets = UnionFind(count: faces)
        for e in 0..<table.edgeCount {
            let range = table.run(e)
            let first = Int(table.slots[range.lowerBound]) / 3
            for k in range.dropFirst() {
                sets.union(first, Int(table.slots[k]) / 3)
            }
        }
        var label = [Int32](repeating: -1, count: faces)
        var rootLabel = [Int32](repeating: -1, count: faces)
        var count = 0
        for t in 0..<faces {
            guard hasValidCorners(mesh, t) else { continue }
            let root = sets.find(t)
            if rootLabel[root] < 0 {
                rootLabel[root] = Int32(count)
                count += 1
            }
            label[t] = rootLabel[root]
        }
        return Components(count: count, faceComponent: label)
    }

    /// Total area (in Double) and triangle count of every component.
    private static func componentStats(_ mesh: TriangleMesh, _ components: Components) -> (areas: [Double], triangles: [Int]) {
        var areas = [Double](repeating: 0, count: components.count)
        var triangles = [Int](repeating: 0, count: components.count)
        for t in 0..<mesh.triangleCount {
            let id = Int(components.faceComponent[t])
            guard id >= 0 else { continue }
            areas[id] += Double(safeArea(mesh, t))
            triangles[id] += 1
        }
        return (areas, triangles)
    }

    /// Id of the component with the largest area (the first one on ties), or -1 when there
    /// is none.
    private static func largestId(_ areas: [Double]) -> Int {
        var best = -1
        var bestArea = -Double.infinity
        for (id, area) in areas.enumerated() where area > bestArea {
            best = id
            bestArea = area
        }
        return best
    }

    /// Removes floaters: every component whose total area is below `minimumArea` (square
    /// meters) OR whose triangle count is below `minimumTriangles` is dropped. The largest
    /// component by area is always kept, so a mesh is never emptied. Defaults are
    /// `defaultMinimumArea` (0.02 m^2) and `defaultMinimumTriangles` (20). Unused vertices
    /// are dropped and attributes are compacted to match.
    static func removingFloaters(_ input: MeshWithAttributes,
                                 minimumArea: Float = MeshCleanup.defaultMinimumArea,
                                 minimumTriangles: Int = MeshCleanup.defaultMinimumTriangles) -> MeshWithAttributes {
        let components = connectedComponents(input.mesh)
        let stats = componentStats(input.mesh, components)
        let largest = largestId(stats.areas)
        var keepComponent = [Bool](repeating: false, count: components.count)
        for id in 0..<components.count {
            let bigEnough = stats.areas[id] >= Double(minimumArea) && stats.triangles[id] >= minimumTriangles
            keepComponent[id] = id == largest || bigEnough
        }
        let keep = components.faceComponent.map { $0 >= 0 && keepComponent[Int($0)] }
        return input.keepingFaces(keep)
    }

    /// Only the component with the largest total area (empty when the mesh has no valid
    /// face). Unused vertices are dropped and attributes are compacted to match.
    static func largestComponent(_ input: MeshWithAttributes) -> MeshWithAttributes {
        let components = connectedComponents(input.mesh)
        let largest = Int32(largestId(componentStats(input.mesh, components).areas))
        let keep = components.faceComponent.map { $0 >= 0 && $0 == largest }
        return input.keepingFaces(keep)
    }

    /// Conservative non-manifold repair: for every edge used by more than two faces, the two
    /// faces with the largest area stay (lower face index first on ties) and the others are
    /// dropped. Faces already dropped at an earlier edge no longer count. Edges used by one
    /// or two faces are untouched, so a manifold mesh keeps all its valid faces. Unused
    /// vertices are dropped and attributes are compacted to match.
    static func removingNonManifoldEdges(_ input: MeshWithAttributes) -> MeshWithAttributes {
        let mesh = input.mesh
        let faces = mesh.triangleCount
        let table = EdgeTable(mesh: mesh)
        var areas = [Float](repeating: 0, count: faces)
        var areasKnown = false
        var dropped = [Bool](repeating: false, count: faces)
        var users: [Int] = []
        for e in 0..<table.edgeCount {
            let range = table.run(e)
            guard range.count > 2 else { continue }
            if !areasKnown {
                for t in 0..<faces {
                    areas[t] = safeArea(mesh, t)
                }
                areasKnown = true
            }
            users.removeAll(keepingCapacity: true)
            for k in range {
                let face = Int(table.slots[k]) / 3
                if !dropped[face] && !users.contains(face) {
                    users.append(face)
                }
            }
            guard users.count > 2 else { continue }
            users.sort { areas[$0] > areas[$1] || (areas[$0] == areas[$1] && $0 < $1) }
            for face in users.dropFirst(2) {
                dropped[face] = true
            }
        }
        return input.keepingFaces(dropped.map { !$0 })
    }

    /// For every face corner edge: the face across a manifold edge (used by exactly two
    /// distinct faces), or -1, and whether both faces traverse that edge in the same
    /// direction (which means their windings disagree).
    private static func manifoldNeighbors(_ mesh: TriangleMesh, _ table: EdgeTable) -> (neighbor: [Int32], sameDirection: [Bool]) {
        let faces = mesh.triangleCount
        var neighbor = [Int32](repeating: -1, count: 3 * faces)
        var sameDirection = [Bool](repeating: false, count: 3 * faces)
        for e in 0..<table.edgeCount {
            let range = table.run(e)
            guard range.count == 2 else { continue }
            let k0 = range.lowerBound, k1 = range.lowerBound + 1
            let s0 = Int(table.slots[k0]), s1 = Int(table.slots[k1])
            let f0 = s0 / 3, f1 = s1 / 3
            guard f0 != f1 else { continue }
            let d0 = table.directed(k0, in: mesh), d1 = table.directed(k1, in: mesh)
            let same = d0.0 == d1.0 && d0.1 == d1.1
            neighbor[s0] = Int32(f1)
            neighbor[s1] = Int32(f0)
            sameDirection[s0] = same
            sameDirection[s1] = same
        }
        return (neighbor, sameDirection)
    }

    /// Makes the winding consistent. Within each component (faces linked by manifold edges)
    /// a breadth-first walk from the first face flips neighbors so that two adjacent faces
    /// traverse their shared edge in opposite directions. Then every closed component
    /// (all its edges manifold) whose signed volume is negative, and whose orientation had
    /// no conflict (a non-orientable surface), is flipped as a whole so it faces outward.
    /// Only the corner order inside faces changes: positions, face order, faces with an
    /// out-of-range index and all attributes are kept as they are.
    static func fixingWinding(_ input: MeshWithAttributes) -> MeshWithAttributes {
        let mesh = input.mesh
        let faces = mesh.triangleCount
        guard faces > 0 else { return input }
        let links = manifoldNeighbors(mesh, EdgeTable(mesh: mesh))

        var flip = [Bool](repeating: false, count: faces)
        var visited = [Bool](repeating: false, count: faces)
        var component = [Int32](repeating: -1, count: faces)
        var closed: [Bool] = []
        var conflict: [Bool] = []
        var queue: [Int] = []
        queue.reserveCapacity(faces)
        for seed in 0..<faces where !visited[seed] {
            visited[seed] = true
            guard hasValidCorners(mesh, seed) else { continue }
            let id = Int32(closed.count)
            var isClosed = true
            var hasConflict = false
            queue.removeAll(keepingCapacity: true)
            queue.append(seed)
            component[seed] = id
            var head = 0
            while head < queue.count {
                let face = queue[head]
                head += 1
                for corner in 0..<3 {
                    let slot = 3 * face + corner
                    let other = Int(links.neighbor[slot])
                    guard other >= 0 else {
                        isClosed = false
                        continue
                    }
                    let wanted = links.sameDirection[slot] ? !flip[face] : flip[face]
                    if visited[other] {
                        if flip[other] != wanted { hasConflict = true }
                    } else {
                        visited[other] = true
                        flip[other] = wanted
                        component[other] = id
                        queue.append(other)
                    }
                }
            }
            closed.append(isClosed)
            conflict.append(hasConflict)
        }

        // Signed volume of each closed, conflict-free component after the local flips.
        var volume = [Double](repeating: 0, count: closed.count)
        var reference = [SIMD3<Double>?](repeating: nil, count: closed.count)
        for t in 0..<faces {
            let id = Int(component[t])
            guard id >= 0, closed[id], !conflict[id], let corners = mesh.triangle(t) else { continue }
            let a = SIMD3<Double>(corners.0)
            var b = SIMD3<Double>(corners.1)
            var c = SIMD3<Double>(corners.2)
            if flip[t] { swap(&b, &c) }
            let origin: SIMD3<Double>
            if let known = reference[id] {
                origin = known
            } else {
                origin = a
                reference[id] = a
            }
            volume[id] += simd_dot(a - origin, simd_cross(b - origin, c - origin))
        }

        var indices = mesh.indices
        for t in 0..<faces {
            let id = Int(component[t])
            guard id >= 0 else { continue }
            var reverse = flip[t]
            if closed[id] && !conflict[id] && volume[id] < 0 { reverse.toggle() }
            if reverse { indices.swapAt(3 * t + 1, 3 * t + 2) }
        }
        var result = input
        result.mesh = TriangleMesh(positions: mesh.positions, indices: indices)
        return result
    }

    /// Area-weighted unit vertex normals (see `TriangleMesh.vertexNormals`); vertices with no
    /// non-degenerate face get `TriangleMesh.fallbackNormal`.
    static func normals(_ mesh: TriangleMesh) -> [SIMD3<Float>] {
        mesh.vertexNormals
    }

    /// The full cleanup pipeline: non-manifold edge removal, then floater removal with the
    /// given thresholds, then winding repair.
    static func cleaned(_ input: MeshWithAttributes,
                        minimumArea: Float = MeshCleanup.defaultMinimumArea,
                        minimumTriangles: Int = MeshCleanup.defaultMinimumTriangles) -> MeshWithAttributes {
        let manifold = removingNonManifoldEdges(input)
        let solid = removingFloaters(manifold, minimumArea: minimumArea, minimumTriangles: minimumTriangles)
        return fixingWinding(solid)
    }
}
