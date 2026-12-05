import Foundation
#if canImport(simd)
import simd
#endif
import Dispatch

/// One traced path through the flow.
public struct Streamline: Sendable {
    public var points: [SIMD3<Float>] = []
    public var speeds: [Float] = []
}

public struct SeedRake: Sendable {
    /// Plane centre the seeds are spread over.
    public var centre: SIMD3<Float>
    /// Half-extents of the seed plane, along two axes perpendicular to `axis`.
    public var halfSize: SIMD2<Float>
    /// Flow-aligned axis; seeds are placed on the plane normal to this.
    public var axis: SIMD3<Float>
    public var countU: Int
    public var countV: Int
    /// Clip the seed grid to an ellipse, so lines form a tube around the body
    /// instead of a box with empty corners.
    public var disc: Bool = false

    public init(centre: SIMD3<Float>, halfSize: SIMD2<Float>, axis: SIMD3<Float>,
                countU: Int, countV: Int) {
        self.centre = centre; self.halfSize = halfSize; self.axis = axis
        self.countU = countU; self.countV = countV
    }
}

public enum Streamlines {

    /// Integrate seeds through `field` with RK4.
    ///
    /// - Parameters:
    ///   - stepScale: step length as a fraction of the grid spacing.
    ///   - maxSteps: hard cap on integration steps per line.
    ///   - minSpeedFrac: stop when speed drops below this fraction of the
    ///     field maximum — this is what makes lines die at the wall and in
    ///     stagnant pockets instead of dribbling through solid geometry.
    public static func trace(field: VelocityField,
                             rake: SeedRake,
                             stepScale: Float = 0.5,
                             maxSteps: Int = 4000,
                             minSpeedFrac: Float = 0.02,
                             bothWays: Bool = false) -> [Streamline] {

        // build an orthonormal basis on the seed plane
        let a = simd_normalize(rake.axis)
        var t = SIMD3<Float>(0, 0, 1)
        if abs(simd_dot(t, a)) > 0.9 { t = SIMD3<Float>(1, 0, 0) }
        let e1 = simd_normalize(simd_cross(a, t))
        let e2 = simd_normalize(simd_cross(a, e1))

        var seeds: [SIMD3<Float>] = []
        seeds.reserveCapacity(rake.countU * rake.countV)
        for iv in 0..<max(rake.countV, 1) {
            let fv = rake.countV > 1 ? Float(iv) / Float(rake.countV - 1) * 2 - 1 : 0
            for iu in 0..<max(rake.countU, 1) {
                let fu = rake.countU > 1 ? Float(iu) / Float(rake.countU - 1) * 2 - 1 : 0
                if rake.disc && (fu * fu + fv * fv) > 1 { continue }
                seeds.append(rake.centre + e1 * (fu * rake.halfSize.x) + e2 * (fv * rake.halfSize.y))
            }
        }

        let h = field.spacing * stepScale
        let vMin = field.maxSpeed * minSpeedFrac
        var out = [Streamline](repeating: Streamline(), count: seeds.count)

        out.withUnsafeMutableBufferPointer { ob in
            let oo = ob
            DispatchQueue.concurrentPerform(iterations: seeds.count) { s in
                var line = Streamline()
                line.points.reserveCapacity(256)
                line.speeds.reserveCapacity(256)

                if bothWays {
                    var back = integrate(field, from: seeds[s], h: -h, maxSteps: maxSteps / 2, vMin: vMin)
                    back.points.reverse(); back.speeds.reverse()
                    line = back
                }
                let fwd = integrate(field, from: seeds[s], h: h, maxSteps: maxSteps, vMin: vMin)
                line.points.append(contentsOf: fwd.points)
                line.speeds.append(contentsOf: fwd.speeds)

                if line.points.count >= 4 { oo[s] = line }
            }
        }
        return out.filter { $0.points.count >= 4 }
    }

    /// Classic RK4 with a fixed arc-length step (velocity normalised per stage),
    /// which keeps point spacing even regardless of how fast the flow is.
    private static func integrate(_ f: VelocityField, from p0: SIMD3<Float>,
                                  h: Float, maxSteps: Int, vMin: Float) -> Streamline {
        var line = Streamline()
        var p = p0
        for _ in 0..<maxSteps {
            guard let v = f.sample(p) else { break }
            let speed = simd_length(v)
            if speed < vMin { break }

            line.points.append(p)
            line.speeds.append(speed)

            guard let k1 = f.sample(p).map({ norm($0) }) else { break }
            guard let k2 = f.sample(p + k1 * (h * 0.5)).map({ norm($0) }) else { break }
            guard let k3 = f.sample(p + k2 * (h * 0.5)).map({ norm($0) }) else { break }
            guard let k4 = f.sample(p + k3 * h).map({ norm($0) }) else { break }
            p += (k1 + 2 * k2 + 2 * k3 + k4) * (h / 6)
        }
        return line
    }

    @inline(__always)
    private static func norm(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let m = simd_length(v)
        return m > 1e-9 ? v / m : .zero
    }
}
