import Foundation
#if canImport(simd)
import simd
#endif
import Dispatch

/// A uniform velocity grid resampled from the unstructured mesh.
///
/// Streamline integration needs cheap, smooth lookups at arbitrary points.
/// Walking an unstructured polyhedral mesh per step is slow, so we sample the
/// cell-centre velocities onto a regular grid once and trilinearly interpolate.
public final class VelocityField: @unchecked Sendable {
    public let origin: SIMD3<Float>
    public let spacing: Float
    public let dim: SIMD3<Int32>
    public private(set) var u: [SIMD3<Float>]
    public private(set) var hasData: [Bool]
    public private(set) var maxSpeed: Float = 0

    public var count: Int { Int(dim.x) * Int(dim.y) * Int(dim.z) }

    @inline(__always) private func idx(_ i: Int, _ j: Int, _ k: Int) -> Int {
        (k * Int(dim.y) + j) * Int(dim.x) + i
    }

    /// Resample `values` (defined at `centres`) into a regular grid covering `box`.
    public init(centres: [SIMD3<Float>],
                values: [SIMD3<Float>],
                box: Bounds,
                targetVoxels: Int = 384,
                progress: ((String, Double) -> Void)? = nil) {

        let size = box.hi - box.lo
        let longest = max(size.x, max(size.y, size.z))
        let h = longest / Float(targetVoxels)
        self.spacing = h
        self.origin = box.lo
        self.dim = SIMD3<Int32>(
            Int32(max(2, Int((size.x / h).rounded(.up)) + 1)),
            Int32(max(2, Int((size.y / h).rounded(.up)) + 1)),
            Int32(max(2, Int((size.z / h).rounded(.up)) + 1)))

        let n = Int(dim.x) * Int(dim.y) * Int(dim.z)
        u = [SIMD3<Float>](repeating: .zero, count: n)
        hasData = [Bool](repeating: false, count: n)

        progress?("Indexing cells", 0.75)

        // --- coarse bucket grid over cell centres, for nearest lookups ---
        let bucketH = h * 4
        let bdim = SIMD3<Int32>(
            Int32(max(1, Int((size.x / bucketH).rounded(.up)) + 1)),
            Int32(max(1, Int((size.y / bucketH).rounded(.up)) + 1)),
            Int32(max(1, Int((size.z / bucketH).rounded(.up)) + 1)))
        let bn = Int(bdim.x) * Int(bdim.y) * Int(bdim.z)

        @inline(__always) func bkey(_ p: SIMD3<Float>) -> SIMD3<Int32> {
            let q = (p - box.lo) / bucketH
            return SIMD3<Int32>(
                Int32(min(max(Int(q.x), 0), Int(bdim.x) - 1)),
                Int32(min(max(Int(q.y), 0), Int(bdim.y) - 1)),
                Int32(min(max(Int(q.z), 0), Int(bdim.z) - 1)))
        }
        @inline(__always) func bidx(_ b: SIMD3<Int32>) -> Int {
            (Int(b.z) * Int(bdim.y) + Int(b.y)) * Int(bdim.x) + Int(b.x)
        }

        // counting sort cells into buckets
        var counts = [Int32](repeating: 0, count: bn + 1)
        var inBox = [Bool](repeating: false, count: centres.count)
        for (i, c) in centres.enumerated() {
            if all(c .>= box.lo) && all(c .<= box.hi) {
                inBox[i] = true
                counts[bidx(bkey(c)) + 1] += 1
            }
        }
        for i in 1...bn { counts[i] += counts[i - 1] }
        var cursor = counts
        var items = [Int32](repeating: 0, count: Int(counts[bn]))
        for (i, c) in centres.enumerated() where inBox[i] {
            let b = bidx(bkey(c))
            items[Int(cursor[b])] = Int32(i)
            cursor[b] += 1
        }

        progress?("Resampling velocity", 0.85)

        // --- for each voxel take the nearest cell centre within a few buckets ---
        let nx = Int(dim.x), ny = Int(dim.y), nz = Int(dim.z)
        u.withUnsafeMutableBufferPointer { ub in
            hasData.withUnsafeMutableBufferPointer { hb in
                let uu = ub, hh = hb
                DispatchQueue.concurrentPerform(iterations: nz) { k in
                    for j in 0..<ny {
                        for i in 0..<nx {
                            let p = box.lo + SIMD3<Float>(Float(i), Float(j), Float(k)) * h
                            let b0 = bkey(p)
                            var best: Float = .greatestFiniteMagnitude
                            var bestV = SIMD3<Float>.zero
                            var found = false
                            var ring: Int32 = 1
                            while !found && ring <= 3 {
                                var z = max(b0.z - ring, 0)
                                while z <= min(b0.z + ring, bdim.z - 1) {
                                    var y = max(b0.y - ring, 0)
                                    while y <= min(b0.y + ring, bdim.y - 1) {
                                        var x = max(b0.x - ring, 0)
                                        while x <= min(b0.x + ring, bdim.x - 1) {
                                            let bi = bidx(SIMD3<Int32>(x, y, z))
                                            for s in Int(counts[bi])..<Int(counts[bi + 1]) {
                                                let ci = Int(items[s])
                                                let d = simd_distance_squared(centres[ci], p)
                                                if d < best { best = d; bestV = values[ci]; found = true }
                                            }
                                            x += 1
                                        }
                                        y += 1
                                    }
                                    z += 1
                                }
                                ring += 1
                            }
                            let o = (k * ny + j) * nx + i
                            uu[o] = bestV
                            hh[o] = found
                        }
                    }
                }
            }
        }

        smooth(passes: 2)
        for v in u { maxSpeed = max(maxSpeed, simd_length(v)) }
    }

    /// Box blur over valid voxels — nearest-neighbour sampling is piecewise
    /// constant, and streamlines through it look faceted without this.
    private func smooth(passes: Int) {
        let nx = Int(dim.x), ny = Int(dim.y), nz = Int(dim.z)
        for _ in 0..<passes {
            var out = u
            out.withUnsafeMutableBufferPointer { ob in
                let oo = ob
                u.withUnsafeBufferPointer { ib in
                    let ii = ib
                    hasData.withUnsafeBufferPointer { hb in
                        let hh = hb
                        DispatchQueue.concurrentPerform(iterations: nz) { k in
                            for j in 0..<ny {
                                for i in 0..<nx {
                                    let o = (k * ny + j) * nx + i
                                    guard hh[o] else { continue }
                                    var acc = SIMD3<Float>.zero
                                    var w: Float = 0
                                    for dk in -1...1 {
                                        let kk = k + dk; if kk < 0 || kk >= nz { continue }
                                        for dj in -1...1 {
                                            let jj = j + dj; if jj < 0 || jj >= ny { continue }
                                            for di in -1...1 {
                                                let iidx = i + di; if iidx < 0 || iidx >= nx { continue }
                                                let q = (kk * ny + jj) * nx + iidx
                                                if hh[q] { acc += ii[q]; w += 1 }
                                            }
                                        }
                                    }
                                    if w > 0 { oo[o] = acc / w }
                                }
                            }
                        }
                    }
                }
            }
            u = out
        }
    }

    /// Trilinearly interpolated velocity. Returns nil outside the grid.
    @inline(__always)
    public func sample(_ p: SIMD3<Float>) -> SIMD3<Float>? {
        let q = (p - origin) / spacing
        let nx = Int(dim.x), ny = Int(dim.y), nz = Int(dim.z)
        let i = Int(q.x), j = Int(q.y), k = Int(q.z)
        guard i >= 0, j >= 0, k >= 0, i < nx - 1, j < ny - 1, k < nz - 1 else { return nil }
        let f = q - SIMD3<Float>(Float(i), Float(j), Float(k))
        var acc = SIMD3<Float>.zero
        var wsum: Float = 0
        for dk in 0...1 {
            let wz = dk == 0 ? 1 - f.z : f.z
            for dj in 0...1 {
                let wy = dj == 0 ? 1 - f.y : f.y
                for di in 0...1 {
                    let wx = di == 0 ? 1 - f.x : f.x
                    let o = ((k + dk) * ny + (j + dj)) * nx + (i + di)
                    guard hasData[o] else { continue }
                    let w = wx * wy * wz
                    acc += u[o] * w
                    wsum += w
                }
            }
        }
        return wsum > 1e-6 ? acc / wsum : nil
    }
}
