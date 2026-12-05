import Foundation
#if canImport(simd)
import simd
#endif

public struct FoamPatch: Sendable, Hashable {
    public var name: String
    public var type: String
    public var nFaces: Int
    public var startFace: Int
    /// Patches that bound a solid body (as opposed to inlet/outlet/farfield).
    public var isWall: Bool { type == "wall" }
}

/// A triangulated patch surface, ready to hand to Metal.
public struct SurfaceMesh: Sendable {
    public var positions: [SIMD3<Float>] = []
    public var normals: [SIMD3<Float>] = []
    /// Owner cell of the face each vertex came from — used to colour by a cell field.
    public var cellIndex: [Int32] = []
    public var indices: [UInt32] = []
    public var triangleCount: Int { indices.count / 3 }
}

public struct Bounds: Sendable {
    public var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
    public var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
    public init() {}
    public var centre: SIMD3<Float> { (lo + hi) * 0.5 }
    public var size: SIMD3<Float> { hi - lo }
    public var radius: Float { simd_length(size) * 0.5 }
    public mutating func add(_ p: SIMD3<Float>) { lo = simd_min(lo, p); hi = simd_max(hi, p) }
}

/// OpenFOAM `constant/polyMesh` — points, faces, owner/neighbour, boundary.
public final class PolyMesh {
    public private(set) var points: [SIMD3<Float>] = []
    public private(set) var owner: [Int32] = []
    public private(set) var neighbour: [Int32] = []
    public private(set) var patches: [FoamPatch] = []
    public private(set) var cellCentres: [SIMD3<Float>] = []
    public private(set) var nCells: Int = 0
    public private(set) var bounds = Bounds()

    private var faceOffsets: [Int32] = []
    private var faceVerts: [Int32] = []
    public var nFaces: Int { max(faceOffsets.count - 1, 0) }

    public init(polyMeshDir: String, progress: ((String, Double) -> Void)? = nil) throws {
        let dir = polyMeshDir

        // After the FoamFile header the cursor sits directly on the data list,
        // so the plain list readers are all we need.
        progress?("Reading points", 0.05)
        points = try FoamFile(path: dir + "/points").readVectorList()
        for p in points { bounds.add(p) }

        progress?("Reading faces", 0.25)
        try readFaces(dir + "/faces")

        progress?("Reading connectivity", 0.5)
        owner = try FoamFile(path: dir + "/owner").readLabelList()
        neighbour = try FoamFile(path: dir + "/neighbour").readLabelList()

        var maxCell: Int32 = -1
        for c in owner where c > maxCell { maxCell = c }
        for c in neighbour where c > maxCell { maxCell = c }
        nCells = Int(maxCell) + 1

        progress?("Reading boundary", 0.6)
        try readBoundary(dir + "/boundary")

        progress?("Computing cell centres", 0.7)
        computeCellCentres()
    }

    // MARK: - faces

    private func readFaces(_ path: String) throws {
        let f = try FoamFile(path: path)
        if f.header.className == "faceCompactList" {
            // two back-to-back label lists: offsets then vertex indices
            faceOffsets = try f.readLabelList()
            faceVerts = try f.readLabelList()
        } else {
            // faceList: nFaces( 4(a b c d) 3(a b c) ... )
            let n = try f.readInt()
            try f.expect("(")
            faceOffsets = [0]
            faceOffsets.reserveCapacity(n + 1)
            faceVerts.reserveCapacity(n * 4)
            var running: Int32 = 0
            for _ in 0..<n {
                let k = try f.readInt()
                try f.expect("(")
                for _ in 0..<k { faceVerts.append(Int32(try f.readInt())) }
                try f.expect(")")
                running += Int32(k)
                faceOffsets.append(running)
            }
            try f.expect(")")
        }
    }

    @inline(__always)
    private func faceVertexRange(_ i: Int) -> Range<Int> {
        Int(faceOffsets[i])..<Int(faceOffsets[i + 1])
    }

    @inline(__always)
    private func faceCentre(_ i: Int) -> SIMD3<Float> {
        let r = faceVertexRange(i)
        var acc = SIMD3<Float>.zero
        for k in r { acc += points[Int(faceVerts[k])] }
        return acc / Float(r.count)
    }

    // MARK: - boundary

    private func readBoundary(_ path: String) throws {
        patches = try PolyMesh.readBoundaryFile(path)
    }

    /// Read just `constant/polyMesh/boundary`. It is a small ASCII dictionary, so
    /// callers can list patches without paying for the whole mesh.
    public static func readBoundaryFile(_ path: String) throws -> [FoamPatch] {
        var patches: [FoamPatch] = []
        let f = try FoamFile(path: path)
        let n = try f.readInt()
        try f.expect("(")
        for _ in 0..<n {
            let name = f.token()
            if name == ")" || name.isEmpty { break }
            try f.expect("{")
            var type = "patch", nFaces = 0, startFace = 0
            while true {
                let k = f.token()
                if k == "}" || k.isEmpty { break }
                var vals: [String] = []
                while true {
                    let v = f.token()
                    if v == ";" || v.isEmpty { break }
                    vals.append(v)
                }
                switch k {
                case "type":      type = vals.first ?? "patch"
                case "nFaces":    nFaces = Int(vals.first ?? "0") ?? 0
                case "startFace": startFace = Int(vals.first ?? "0") ?? 0
                default: break
                }
            }
            patches.append(FoamPatch(name: name, type: type, nFaces: nFaces, startFace: startFace))
        }
        return patches
    }

    // MARK: - cell centres

    /// Cell centre approximated as the mean of its face centres. Accurate enough
    /// for sampling a velocity field; we are not doing finite-volume maths here.
    private func computeCellCentres() {
        var acc = [SIMD3<Float>](repeating: .zero, count: nCells)
        var cnt = [Float](repeating: 0, count: nCells)
        let nInternal = neighbour.count
        for i in 0..<nFaces {
            let c = faceCentre(i)
            let o = Int(owner[i])
            if o >= 0 && o < nCells { acc[o] += c; cnt[o] += 1 }
            if i < nInternal {
                let nb = Int(neighbour[i])
                if nb >= 0 && nb < nCells { acc[nb] += c; cnt[nb] += 1 }
            }
        }
        cellCentres = [SIMD3<Float>](repeating: .zero, count: nCells)
        for i in 0..<nCells where cnt[i] > 0 { cellCentres[i] = acc[i] / cnt[i] }
    }

    // MARK: - surface extraction

    public func patch(named name: String) -> FoamPatch? { patches.first { $0.name == name } }

    /// Triangulate one boundary patch into a render-ready surface.
    public func surface(for patch: FoamPatch) -> SurfaceMesh {
        var m = SurfaceMesh()
        m.positions.reserveCapacity(patch.nFaces * 4)
        m.indices.reserveCapacity(patch.nFaces * 6)

        for fi in patch.startFace..<(patch.startFace + patch.nFaces) {
            guard fi + 1 < faceOffsets.count else { break }
            let r = faceVertexRange(fi)
            guard r.count >= 3 else { continue }

            // Newell's method — robust face normal for any polygon.
            var nrm = SIMD3<Float>.zero
            for k in r {
                let a = points[Int(faceVerts[k])]
                let b = points[Int(faceVerts[k + 1 == r.upperBound ? r.lowerBound : k + 1])]
                nrm.x += (a.y - b.y) * (a.z + b.z)
                nrm.y += (a.z - b.z) * (a.x + b.x)
                nrm.z += (a.x - b.x) * (a.y + b.y)
            }
            // Boundary face normals point out of the domain, i.e. into the body;
            // flip so they face the viewer.
            nrm = simd_length(nrm) > 0 ? -simd_normalize(nrm) : SIMD3<Float>(0, 0, 1)

            let base = UInt32(m.positions.count)
            let cell = owner[fi]
            for k in r {
                m.positions.append(points[Int(faceVerts[k])])
                m.normals.append(nrm)
                m.cellIndex.append(cell)
            }
            // fan triangulation (snappyHexMesh faces are convex)
            for t in 1..<(r.count - 1) {
                m.indices.append(base)
                m.indices.append(base + UInt32(t))
                m.indices.append(base + UInt32(t + 1))
            }
        }
        return m
    }

    /// Per-face geometry for one boundary patch, in force-integration form.
    ///
    /// `normal` points **out of the body into the fluid**. OpenFOAM winds
    /// boundary faces so their normal points out of the mesh domain, and for
    /// external aero the domain is the air *around* the rocket — so the raw
    /// normal aims into the solid and has to be flipped.
    public struct WallFaces: Sendable {
        public var centre: [SIMD3<Float>] = []
        public var normal: [SIMD3<Float>] = []
        public var area: [Float] = []
        /// Cell just outside the wall — the fallback value for zeroGradient BCs.
        public var owner: [Int32] = []
        public var count: Int { area.count }
        public var totalArea: Float { area.reduce(0, +) }
    }

    public func wallFaces(for patch: FoamPatch) -> WallFaces {
        var w = WallFaces()
        let n = patch.nFaces
        w.centre.reserveCapacity(n); w.normal.reserveCapacity(n)
        w.area.reserveCapacity(n);   w.owner.reserveCapacity(n)

        for fi in patch.startFace..<(patch.startFace + patch.nFaces) {
            guard fi + 1 < faceOffsets.count else { break }
            let r = faceVertexRange(fi)
            guard r.count >= 3 else { continue }

            // Newell: magnitude is twice the polygon area, direction is the
            // right-hand normal of the stored winding.
            var nrm = SIMD3<Float>.zero
            for k in r {
                let a = points[Int(faceVerts[k])]
                let b = points[Int(faceVerts[k + 1 == r.upperBound ? r.lowerBound : k + 1])]
                nrm.x += (a.y - b.y) * (a.z + b.z)
                nrm.y += (a.z - b.z) * (a.x + b.x)
                nrm.z += (a.x - b.x) * (a.y + b.y)
            }
            let mag = simd_length(nrm)
            guard mag > 0 else { continue }

            w.centre.append(faceCentre(fi))
            w.normal.append(-nrm / mag)          // flip: out of the body
            w.area.append(mag * 0.5)
            w.owner.append(owner[fi])
        }
        return w
    }

    /// Free the big topology arrays once surfaces and centres have been built.
    public func releaseTopology() {
        faceVerts = []
    }
}
