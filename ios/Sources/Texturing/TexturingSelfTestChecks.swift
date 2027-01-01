import CoreGraphics
import Foundation
import simd

/// More self-test checks: a real choice between two cameras for view selection, and the errors
/// `TextureBaker.bake` throws. Split from TexturingSelfTest.swift to keep each file short.
extension TexturingSelfTest {
    // MARK: - Frontal choice

    /// Two cameras see the cube's +z side: the front scene camera (cosine about 0.9) and an oblique
    /// one (cosine about 0.75). With density saturated and no smoothing, selection must pick the
    /// front camera (index 0) for every +z face that both cameras see.
    static func checkFrontalChoice(_ c: inout TXTestChecks, mesh: TXMesh, geometry: TXFaceGeometry,
                                   adjacency: TXAdjacency) {
        let cameras: [TXCamera] = [TXTestScenes.sceneCameras()[0],
                                   TXTestScenes.camera(eye: SIMD3<Float>(1.2, 0.9, 0.2), target: TXTestScenes.cubeCenter)]
        guard let vis = try? TXVisibilityBuilder.compute(mesh: mesh, geometry: geometry, cameras: cameras,
                                                         options: TXOptions()) else {
            c.expect("frontalChoice.visibility", false, "visibility threw")
            return
        }
        let per: Int = TXTestScenes.trianglesPerSide
        let plusZ: Range<Int> = (4 * per)..<(5 * per)
        let shared: [Int] = plusZ.filter { vis.candidate(forFace: $0, keyframe: 0) != nil && vis.candidate(forFace: $0, keyframe: 1) != nil }
        c.expect("frontalChoice.bothCamerasSeePlusZ", shared.count == per, "\(shared.count) of \(per) faces seen by both")
        let labels: [Int32] = TXViewSelection.select(visibility: vis, adjacency: adjacency, geometry: geometry,
                                                     weights: [1, 1], targetPixelsPerMeter: 1, smoothness: 0, iterations: 0)
        let wrong: Int = shared.filter { $0 >= labels.count || labels[$0] != 0 }.count
        c.expect("frontalChoice.picksFrontCamera", !shared.isEmpty && wrong == 0, "\(wrong) faces on the oblique camera")
    }

    // MARK: - Errors

    /// Invalid meshes, missing keyframes and cancellation make `bake` throw the right error.
    static func checkErrors(_ c: inout TXTestChecks, mesh: TXMesh, keyframes: [TXKeyframe]) {
        let empty: TXError? = bakeError(TextureBaker(), TXMesh(positions: [], indices: []), keyframes)
        c.expect("errors.emptyMesh", isInvalidMesh(empty), "\(String(describing: empty))")
        let triangle: [SIMD3<Float>] = [SIMD3<Float>(0, 0, -1), SIMD3<Float>(1, 0, -1), SIMD3<Float>(0, 1, -1)]
        let outOfRange: TXError? = bakeError(TextureBaker(), TXMesh(positions: triangle, indices: [0, 1, 5]), keyframes)
        c.expect("errors.indexOutOfRange", isInvalidMesh(outOfRange), "\(String(describing: outOfRange))")
        let none: TXError? = bakeError(TextureBaker(), mesh, [])
        c.expect("errors.noKeyframes", none == TXError.noKeyframes, "\(String(describing: none))")
        let baker = TextureBaker()
        baker.cancel()
        let cancelled: TXError? = bakeError(baker, mesh, keyframes)
        c.expect("errors.cancelled", cancelled == TXError.cancelled, "\(String(describing: cancelled))")
    }

    /// The `TXError` thrown by a bake, or nil when it succeeds or throws something else.
    static func bakeError(_ baker: TextureBaker, _ mesh: TXMesh, _ keyframes: [TXKeyframe]) -> TXError? {
        do {
            _ = try baker.bake(mesh: mesh, keyframes: keyframes, progress: nil)
            return nil
        } catch let error as TXError {
            return error
        } catch {
            return nil
        }
    }

    /// True for `TXError.invalidMesh` with any message.
    static func isInvalidMesh(_ error: TXError?) -> Bool {
        guard let error = error else { return false }
        switch error {
        case .invalidMesh(_):
            return true
        default:
            return false
        }
    }
}
