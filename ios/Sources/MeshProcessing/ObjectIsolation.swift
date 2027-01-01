import Foundation
import simd

/// Isolates a scanned object (OBJECT mode) from its surroundings: keeps the faces inside a
/// user selection, removes the supporting surface (table or floor) found by RANSAC, keeps the
/// largest connected piece and measures it. Pure functions; inputs are never mutated.
enum ObjectIsolation {
    /// Cosine of the largest angle (15 degrees) between a face normal and the support
    /// normal for the face to count as horizontal.
    static let horizontalCosine: Float = 0.9659258
    /// Distance from the support plane (meters) within which a point counts as on it.
    static let inlierDistance: Float = 0.015
    /// Number of RANSAC hypotheses tried per search.
    static let iterations = 256
    /// Hypotheses are scored on at most this many candidate faces (an even stride); the
    /// final inlier set always uses every candidate.
    static let maxScoringFaces = 50_000
    /// Fixed seed of the RANSAC generator, so results never vary between runs.
    static let seed: UInt64 = 0x9E37_79B9_7F4A_7C15
    /// How many planes `isolate` tries before giving up on one that lies below the object.
    static let maxSupportAttempts = 3

    /// Why an isolated object has no volume.
    enum VolumeUnavailableReason: Equatable {
        /// The mesh has open edges (for example the underside was never scanned), so the
        /// enclosed volume is undefined.
        case notWatertight
    }

    /// An isolated object and its measurements (meters, square meters, cubic meters).
    struct Result {
        /// The object's faces with their attributes.
        let mesh: MeshWithAttributes
        /// Gravity-aligned bounding box (axis 1 is world up).
        let box: OrientedBox
        /// Longer horizontal extent of `box`.
        let width: Float
        /// Shorter horizontal extent of `box`.
        let depth: Float
        /// Vertical extent of `box`.
        let height: Float
        /// Total triangle area.
        let surfaceArea: Float
        /// Enclosed volume when the mesh is watertight, else nil.
        let volume: Float?
        /// Why `volume` is nil; nil when the volume is present.
        let volumeUnavailableReason: VolumeUnavailableReason?
        /// The support plane that was removed, normal pointing up; nil when none was found.
        let supportPlane: Plane?
    }

    /// Upward-facing faces that may belong to a support plane, as parallel arrays.
    private struct Candidates {
        /// Face index in the source mesh.
        var faces: [Int] = []
        /// Face centroid.
        var centroids: [SIMD3<Float>] = []
        /// Face area.
        var areas: [Float] = []
    }

    /// A plane found by RANSAC with its inliers.
    private struct PlaneFit {
        /// The refined plane, normal pointing up.
        let plane: Plane
        /// Total area of the inlier candidate faces.
        let area: Float
        /// Source-mesh face indices of the inliers.
        let inlierFaces: [Int]
    }

    // MARK: - Public API

    /// The largest roughly horizontal plane in `mesh` (by area of inlier faces), normal
    /// pointing up (+Y). Deterministic RANSAC over the centroids of faces whose normal is
    /// within 15 degrees of +Y, inlier distance 1.5 cm, refined by `Plane.fit` on the
    /// inliers. Nil when fewer than 3 such faces exist or no horizontal hypothesis is found.
    static func findSupportPlane(_ mesh: TriangleMesh) -> Plane? {
        let excluded = [Bool](repeating: false, count: mesh.triangleCount)
        return bestPlane(mesh, excluded: excluded)?.plane
    }

    /// Keeps the faces of `input` inside `selection` (centroid test), removes the support
    /// plane below the object (faces with all corners within 1.5 cm of it and a normal within
    /// 15 degrees of vertical) and every face whose centroid lies below it, keeps the largest
    /// connected component, and measures the result. The support plane is searched among
    /// the selected faces first (preferring a plane with most of the selection above it),
    /// then in the whole input. Nil when nothing remains.
    static func isolate(_ input: MeshWithAttributes, selection: CropRegion) -> Result? {
        let cropped = MeshCrop.crop(input, region: selection, mode: .keepInside)
        guard cropped.triangleCount > 0 else { return nil }
        let support = supportPlane(below: cropped.mesh) ?? findSupportPlane(input.mesh)

        var remaining = cropped
        if let plane = support {
            let keep = facesOffPlane(cropped.mesh, plane: plane)
            remaining = cropped.keepingFaces(keep)
        }
        guard remaining.triangleCount > 0 else { return nil }
        let object = MeshCleanup.largestComponent(remaining)
        guard object.triangleCount > 0 else { return nil }
        return measure(object, supportPlane: support)
    }

    // MARK: - Measuring

    /// Builds the result for an isolated object: gravity-aligned box, extents, area and
    /// volume (when watertight). Nil when the box cannot be fitted.
    private static func measure(_ object: MeshWithAttributes, supportPlane: Plane?) -> Result? {
        let mesh = object.mesh
        let vertexCount = mesh.positions.count
        var used = [Bool](repeating: false, count: vertexCount)
        var points: [SIMD3<Float>] = []
        points.reserveCapacity(vertexCount)
        for index in mesh.indices {
            let v = Int(index)
            guard v < vertexCount, !used[v] else { continue }
            used[v] = true
            points.append(mesh.positions[v])
        }
        guard let box = OrientedBox.fit(points, gravityAligned: true) else { return nil }
        let first = 2 * box.halfExtents.x
        let third = 2 * box.halfExtents.z
        let watertight = mesh.isWatertight
        let volume: Float? = watertight ? abs(mesh.signedVolume) : nil
        let reason: VolumeUnavailableReason? = watertight ? nil : VolumeUnavailableReason.notWatertight
        return Result(mesh: object,
                      box: box,
                      width: max(first, third),
                      depth: min(first, third),
                      height: 2 * box.halfExtents.y,
                      surfaceArea: mesh.surfaceArea,
                      volume: volume,
                      volumeUnavailableReason: reason,
                      supportPlane: supportPlane)
    }

    /// Per face of `mesh`: false for faces on `plane` (all corners within `inlierDistance`
    /// and normal within 15 degrees of the plane normal, either direction), for faces whose
    /// centroid is more than `inlierDistance` below it, and for faces with an out-of-range
    /// index; true otherwise.
    private static func facesOffPlane(_ mesh: TriangleMesh, plane: Plane) -> [Bool] {
        var keep = [Bool](repeating: true, count: mesh.triangleCount)
        for t in 0..<mesh.triangleCount {
            guard let corners = mesh.triangle(t) else {
                keep[t] = false
                continue
            }
            let d0 = plane.signedDistance(to: corners.0)
            let d1 = plane.signedDistance(to: corners.1)
            let d2 = plane.signedDistance(to: corners.2)
            if (d0 + d1 + d2) / 3 < -inlierDistance {
                keep[t] = false
                continue
            }
            let onPlane = abs(d0) <= inlierDistance && abs(d1) <= inlierDistance && abs(d2) <= inlierDistance
            guard onPlane else { continue }
            let normal = simd_cross(corners.1 - corners.0, corners.2 - corners.0)
            let length = simd_length(normal)
            // A degenerate face lying on the plane goes with it.
            if !(length > 0) || abs(simd_dot(normal, plane.normal)) >= horizontalCosine * length {
                keep[t] = false
            }
        }
        return keep
    }

    // MARK: - Support plane search

    /// The largest horizontal plane of `mesh` that has at least as much face area above it
    /// as below it. A plane that fails (for example the flat top of the object) has its
    /// inliers excluded and the search repeats, up to `maxSupportAttempts` times.
    private static func supportPlane(below mesh: TriangleMesh) -> Plane? {
        var excluded = [Bool](repeating: false, count: mesh.triangleCount)
        for _ in 0..<maxSupportAttempts {
            guard let fit = bestPlane(mesh, excluded: excluded) else { return nil }
            if isBelowMost(mesh, plane: fit.plane) { return fit.plane }
            for face in fit.inlierFaces where face < excluded.count {
                excluded[face] = true
            }
        }
        return nil
    }

    /// True when the area of faces with centroid above `plane` (beyond `inlierDistance`) is
    /// at least the area of faces below it.
    private static func isBelowMost(_ mesh: TriangleMesh, plane: Plane) -> Bool {
        var above: Float = 0
        var below: Float = 0
        for t in 0..<mesh.triangleCount {
            guard let c = MeshTopology.centroid(mesh, t) else { continue }
            let distance = plane.signedDistance(to: c)
            if distance > inlierDistance {
                above += MeshTopology.area(mesh, t)
            } else if distance < -inlierDistance {
                below += MeshTopology.area(mesh, t)
            }
        }
        return above >= below
    }

    /// Faces of `mesh` not `excluded` whose normal is within 15 degrees of +Y.
    private static func upwardCandidates(_ mesh: TriangleMesh, excluded: [Bool]) -> Candidates {
        var result = Candidates()
        for t in 0..<mesh.triangleCount {
            if t < excluded.count && excluded[t] { continue }
            guard let corners = mesh.triangle(t) else { continue }
            let normal = simd_cross(corners.1 - corners.0, corners.2 - corners.0)
            let length = simd_length(normal)
            guard length > 0, length.isFinite, normal.y >= horizontalCosine * length else { continue }
            result.faces.append(t)
            result.centroids.append((corners.0 + corners.1 + corners.2) / 3)
            result.areas.append(length * 0.5)
        }
        return result
    }

    /// Deterministic RANSAC: planes through 3 candidate centroids, kept only when within
    /// 15 degrees of horizontal, scored by inlier area; the best is refined with `Plane.fit`
    /// on its inliers. Nil when no horizontal hypothesis exists.
    private static func bestPlane(_ mesh: TriangleMesh, excluded: [Bool]) -> PlaneFit? {
        let candidates = upwardCandidates(mesh, excluded: excluded)
        let n = candidates.centroids.count
        guard n >= 3 else { return nil }
        let step = max(1, (n + maxScoringFaces - 1) / maxScoringFaces)
        let scoring = Array(Swift.stride(from: 0, to: n, by: step))

        var state = seed
        /// Next pseudo-random index in 0 ..< n (64-bit LCG, high bits).
        func nextIndex() -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(n))
        }

        var best: Plane?
        var bestScore: Float = 0
        for _ in 0..<iterations {
            let i = nextIndex(), j = nextIndex(), k = nextIndex()
            guard i != j, j != k, i != k else { continue }
            let a = candidates.centroids[i]
            guard let sample = Plane(a, candidates.centroids[j], candidates.centroids[k]),
                  abs(sample.normal.y) >= horizontalCosine else { continue }
            let plane = sample.normal.y >= 0 ? sample : Plane(point: a, normal: -sample.normal)
            var score: Float = 0
            for s in scoring where abs(plane.signedDistance(to: candidates.centroids[s])) <= inlierDistance {
                score += candidates.areas[s]
            }
            if score > bestScore {
                bestScore = score
                best = plane
            }
        }
        guard let hypothesis = best else { return nil }

        let points = inliers(of: hypothesis, in: candidates).map { candidates.centroids[$0] }
        var refined = hypothesis
        if let fit = Plane.fit(points), fit.plane.normal.y >= horizontalCosine {
            refined = fit.plane
        }
        let members = inliers(of: refined, in: candidates)
        guard !members.isEmpty else { return nil }
        var area: Float = 0
        for m in members {
            area += candidates.areas[m]
        }
        return PlaneFit(plane: refined, area: area, inlierFaces: members.map { candidates.faces[$0] })
    }

    /// Candidate positions (indices into `candidates`) whose centroid is within
    /// `inlierDistance` of `plane`.
    private static func inliers(of plane: Plane, in candidates: Candidates) -> [Int] {
        var result: [Int] = []
        for (index, c) in candidates.centroids.enumerated() where abs(plane.signedDistance(to: c)) <= inlierDistance {
            result.append(index)
        }
        return result
    }
}
