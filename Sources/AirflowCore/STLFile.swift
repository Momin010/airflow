import Foundation
#if canImport(simd)
import simd
#endif

/// A triangle soup read from an STL, plus the checks that decide whether it is
/// safe to mesh. The watertightness test matters more than anything else here:
/// an open shell lets snappyHexMesh flow air into the airframe and mesh its
/// hollow interior, which silently corrupts the drag number.
public struct STLGeometry: Sendable {
    public var triangles: [(SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)] = []
    public var loBound = SIMD3<Double>(repeating: .greatestFiniteMagnitude)
    public var hiBound = SIMD3<Double>(repeating: -.greatestFiniteMagnitude)

    public var size: SIMD3<Double> { hiBound - loBound }
    public var triangleCount: Int { triangles.count }
}

public struct STLDiagnosis: Codable, Sendable {
    public var path: String
    public var triangleCount: Int
    /// Bounding box in the file's own units.
    public var rawSizeMM: [Double]
    /// Multiplier applied to reach metres.
    public var unitScale: Double
    public var unitsGuess: String
    public var lengthM: Double
    public var maxDiameterM: Double
    /// Edges used by exactly one triangle. Zero means closed.
    public var openEdgeCount: Int
    /// Edges used by more than two triangles — non-manifold junctions.
    public var nonManifoldEdgeCount: Int
    public var shellCount: Int
    public var isWatertight: Bool
    /// Index of the axis the body is longest along, 0=x 1=y 2=z.
    public var longAxis: Int
    /// True when the pointy end is at the axis maximum.
    public var noseAtMax: Bool
    public var findings: [Finding]
}

public enum STLReader {

    public static func read(path: String) throws -> STLGeometry {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw AirflowError.badGeometry("cannot read \(path)")
        }
        var g = STLGeometry()
        // An ASCII STL starts with "solid", but so do some binary files written
        // by careless exporters — so also check the length implied by the header.
        let isBinaryLength: Bool = {
            guard data.count >= 84 else { return false }
            let n = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 80, as: UInt32.self) }
            return 84 + Int(n) * 50 == data.count
        }()

        if isBinaryLength {
            let n = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 80, as: UInt32.self) }
            g.triangles.reserveCapacity(Int(n))
            data.withUnsafeBytes { raw in
                for i in 0..<Int(n) {
                    let base = 84 + i * 50 + 12          // skip the face normal
                    func vert(_ o: Int) -> SIMD3<Double> {
                        SIMD3(Double(raw.loadUnaligned(fromByteOffset: base + o,      as: Float32.self)),
                              Double(raw.loadUnaligned(fromByteOffset: base + o + 4,  as: Float32.self)),
                              Double(raw.loadUnaligned(fromByteOffset: base + o + 8,  as: Float32.self)))
                    }
                    g.triangles.append((vert(0), vert(12), vert(24)))
                }
            }
        } else {
            guard let text = String(data: data, encoding: .utf8) else {
                throw AirflowError.badGeometry("\(path) is neither valid binary nor UTF-8 ASCII STL")
            }
            var verts: [SIMD3<Double>] = []
            for line in text.split(separator: "\n") {
                let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" })
                guard t.count >= 4, t[0] == "vertex" else { continue }
                verts.append(SIMD3(Double(t[1]) ?? 0, Double(t[2]) ?? 0, Double(t[3]) ?? 0))
                if verts.count == 3 {
                    g.triangles.append((verts[0], verts[1], verts[2]))
                    verts.removeAll(keepingCapacity: true)
                }
            }
        }
        guard !g.triangles.isEmpty else { throw AirflowError.badGeometry("no triangles in \(path)") }
        for t in g.triangles {
            for v in [t.0, t.1, t.2] {
                g.loBound = simd_min(g.loBound, v); g.hiBound = simd_max(g.hiBound, v)
            }
        }
        return g
    }

    /// Everything worth knowing before spending an hour of CPU on a mesh.
    public static func diagnose(path: String, unitScale explicitScale: Double? = nil) throws -> STLDiagnosis {
        let g = try read(path: path)
        let raw = g.size

        // Units: a model rocket is 0.2-3 m. Anything larger than 5 in file units
        // is almost certainly millimetres from Fusion.
        let longest = max(raw.x, max(raw.y, raw.z))
        let scale = explicitScale ?? (longest > 5 ? 0.001 : 1.0)
        let units = explicitScale != nil ? "given" : (scale == 0.001 ? "millimetres" : "metres")

        // Edge topology. Vertex positions are quantised so that separately
        // written but coincident vertices match.
        let quant = longest * 1e-6
        func key(_ v: SIMD3<Double>) -> SIMD3<Int64> {
            SIMD3(Int64((v.x / quant).rounded()), Int64((v.y / quant).rounded()),
                  Int64((v.z / quant).rounded()))
        }
        var edgeUse: [SIMD3<Int64>: [SIMD3<Int64>: Int]] = [:]
        var vertexIDs: [SIMD3<Int64>: Int] = [:]
        var adjacency: [Int: Set<Int>] = [:]

        func edge(_ a: SIMD3<Int64>, _ b: SIMD3<Int64>) {
            // Order-independent so the two triangles sharing an edge collide.
            let (lo, hi) = lexLess(a, b) ? (a, b) : (b, a)
            edgeUse[lo, default: [:]][hi, default: 0] += 1
        }

        for t in g.triangles {
            let ka = key(t.0), kb = key(t.1), kc = key(t.2)
            edge(ka, kb); edge(kb, kc); edge(kc, ka)
            var ids: [Int] = []
            for k in [ka, kb, kc] {
                if let id = vertexIDs[k] { ids.append(id) }
                else { let id = vertexIDs.count; vertexIDs[k] = id; ids.append(id) }
            }
            for i in ids { for j in ids where i != j { adjacency[i, default: []].insert(j) } }
        }

        var open = 0, nonManifold = 0
        for (_, inner) in edgeUse {
            for (_, count) in inner {
                if count == 1 { open += 1 } else if count > 2 { nonManifold += 1 }
            }
        }

        // Connected shells: flood fill over vertex adjacency.
        var seen = Set<Int>(), shells = 0
        for start in adjacency.keys where !seen.contains(start) {
            shells += 1
            var stack = [start]; seen.insert(start)
            while let v = stack.popLast() {
                for w in adjacency[v] ?? [] where seen.insert(w).inserted { stack.append(w) }
            }
        }

        // Orientation: which axis is longest, and which end is pointy.
        let sizes = [raw.x, raw.y, raw.z]
        let longAxis = sizes.firstIndex(of: sizes.max()!) ?? 2
        let lengthM = sizes[longAxis] * scale
        let lateral = (0..<3).filter { $0 != longAxis }.map { sizes[$0] }.max() ?? 0
        let maxDiameterM = lateral * scale

        // Compare cross-sectional extent in the first and last tenth of the body:
        // the nose is the end where the body is narrower.
        func spread(fromMaxEnd: Bool) -> Double {
            let lo = g.loBound[longAxis], hi = g.hiBound[longAxis]
            let band = (hi - lo) * 0.1
            let range = fromMaxEnd ? (hi - band)...hi : lo...(lo + band)
            var maxR = 0.0
            let others = (0..<3).filter { $0 != longAxis }
            let c0 = (g.loBound[others[0]] + g.hiBound[others[0]]) / 2
            let c1 = (g.loBound[others[1]] + g.hiBound[others[1]]) / 2
            for t in g.triangles {
                for v in [t.0, t.1, t.2] where range.contains(v[longAxis]) {
                    let dx = v[others[0]] - c0, dy = v[others[1]] - c1
                    maxR = max(maxR, (dx * dx + dy * dy).squareRoot())
                }
            }
            return maxR
        }
        let noseAtMax = spread(fromMaxEnd: true) < spread(fromMaxEnd: false)

        var findings: [Finding] = []
        let watertight = open == 0 && nonManifold == 0

        if open > 0 {
            findings.append(Finding(
                id: "stl.open_edges",
                severity: .critical,
                title: "\(open) open edges — this STL is not a closed surface",
                detail: "Every edge of a closed solid is shared by exactly two triangles. \(open) edges here "
                      + "are used by only one, which means there are holes. snappyHexMesh finds those holes "
                      + "and meshes the hollow inside of the airframe as if it were part of the airflow. The "
                      + "interior faces then contribute forces that no real rocket experiences, and the drag "
                      + "coefficient comes out wrong in a way that looks perfectly plausible.",
                evidence: ["openEdgeCount": Double(open), "triangleCount": Double(g.triangleCount)],
                recommendation: "In Fusion: select all bodies, Modify > Combine with Join, then export one "
                              + "STL. If the parts genuinely do not touch, add a thin connecting feature or "
                              + "export only the outer hull.",
                region: nil))
        }
        if shells > 1 {
            // The common Fusion case: each part exports as its own closed shell,
            // so there are no open edges, but the shells nest and touch. The
            // mesher then treats the voids between them as fluid and meshes the
            // inside of the airframe. This is subtler than a hole and easier to
            // miss, because every per-part check passes.
            findings.append(Finding(
                id: "stl.multiple_shells",
                severity: .warning,
                title: "\(shells) separate closed shells — the mesher will mesh the gaps between them",
                detail: open == 0
                    ? "Every shell here is individually closed (no open edges), which is why a per-part check "
                    + "passes. The problem is that they are \(shells) distinct bodies packed inside one "
                    + "another: nose, body bay, fin can, sled and fins each with their own inner and outer "
                    + "wall. snappyHexMesh sees the voids between those walls as regions the air can occupy, "
                    + "and meshes the inside of the airframe. Those interior faces then appear in the force "
                    + "integration, and because the trapped air is nearly stagnant they usually push the "
                    + "drag number in the wrong direction."
                    : "The file contains \(shells) disconnected pieces of surface, some of them open.",
                evidence: ["shellCount": Double(shells), "openEdgeCount": Double(open)],
                recommendation: "Export a single outer hull: in Fusion, Modify > Combine the flight parts with "
                              + "Join, or build one sketch-driven outer body for aero purposes and keep the "
                              + "detailed assembly separate. Airflow measures how much of the wetted area "
                              + "ended up interior, so you can see whether it mattered.",
                region: nil))
        }
        if nonManifold > 0 {
            findings.append(Finding(
                id: "stl.non_manifold",
                severity: .warning,
                title: "\(nonManifold) non-manifold edges",
                detail: "These edges are shared by three or more triangles, usually where two parts intersect "
                      + "instead of being merged. The mesher's surface snapping behaves unpredictably there.",
                evidence: ["nonManifoldEdgeCount": Double(nonManifold)],
                recommendation: "Boolean-union the overlapping parts in Fusion before exporting.",
                region: nil))
        }
        if explicitScale == nil && scale == 0.001 {
            findings.append(Finding(
                id: "stl.units",
                severity: .note,
                title: String(format: "Interpreting the file as millimetres (%.0f mm long)", longest),
                detail: "Fusion exports STLs in millimetres by default while OpenFOAM works in metres. "
                      + "Getting this wrong changes the Reynolds number by a factor of a thousand and makes "
                      + "every result meaningless.",
                evidence: ["rawLongestDimension": longest, "unitScale": scale],
                recommendation: String(format: "Confirm the rocket really is %.0f mm long. If not, pass an "
                                       + "explicit unit scale.", longest),
                region: nil))
        }
        if g.triangleCount < 2000 {
            findings.append(Finding(
                id: "stl.coarse",
                severity: .warning,
                title: "Only \(g.triangleCount) triangles — the export is coarse",
                detail: "Curved surfaces will be visibly faceted, and the mesher snaps to the facets rather "
                      + "than to the shape you designed. Nose-cone curvature and fin leading edges suffer most.",
                evidence: ["triangleCount": Double(g.triangleCount)],
                recommendation: "Re-export at high refinement from Fusion.",
                region: nil))
        }
        if watertight {
            findings.append(Finding(
                id: "stl.watertight",
                severity: .good,
                title: "Closed, manifold surface",
                detail: "Every edge is shared by exactly two triangles, so the mesher will stay outside the "
                      + "airframe where it belongs.",
                evidence: ["triangleCount": Double(g.triangleCount)],
                recommendation: "Nothing to fix.",
                region: nil))
        }

        return STLDiagnosis(
            path: path, triangleCount: g.triangleCount,
            rawSizeMM: [raw.x, raw.y, raw.z], unitScale: scale, unitsGuess: units,
            lengthM: lengthM, maxDiameterM: maxDiameterM,
            openEdgeCount: open, nonManifoldEdgeCount: nonManifold, shellCount: shells,
            isWatertight: watertight, longAxis: longAxis, noseAtMax: noseAtMax,
            findings: findings.sorted { $0.severity < $1.severity })
    }

    /// Rewrite the STL in the canonical frame the case template expects: metres,
    /// long axis along Z, nose at +Z, tail at z = 0, centred on the Z axis.
    ///
    /// Normalising the geometry instead of the case means one proven set of
    /// dictionaries works for any rocket, whatever orientation it came out of CAD in.
    public static func writeNormalised(_ g: STLGeometry, diagnosis d: STLDiagnosis,
                                       to path: String, solidName: String = "rocket") throws {
        let axis = d.longAxis
        let others = (0..<3).filter { $0 != axis }
        let c0 = (g.loBound[others[0]] + g.hiBound[others[0]]) / 2
        let c1 = (g.loBound[others[1]] + g.hiBound[others[1]]) / 2
        let s = d.unitScale

        func map(_ v: SIMD3<Double>) -> SIMD3<Float> {
            let x = (v[others[0]] - c0) * s
            let y = (v[others[1]] - c1) * s
            // Flip if the nose sits at the axis minimum, so it ends up at +Z.
            let zRaw = d.noseAtMax ? (v[axis] - g.loBound[axis]) : (g.hiBound[axis] - v[axis])
            return SIMD3<Float>(Float(x), Float(y), Float(zRaw * s))
        }

        var out = Data()
        out.append(Data(count: 80))
        var n = UInt32(g.triangles.count).littleEndian
        withUnsafeBytes(of: &n) { out.append(contentsOf: $0) }
        for t in g.triangles {
            var a = map(t.0), b = map(t.1), c = map(t.2)
            // A mirrored axis reverses winding, so swap two vertices to keep
            // the outward normal outward.
            if !d.noseAtMax { swap(&b, &c) }
            var nrm = simd_normalize(simd_cross(b - a, c - a))
            if !nrm.x.isFinite { nrm = SIMD3<Float>(0, 0, 1) }
            for v in [nrm, a, b, c] {
                for comp in [v.x, v.y, v.z] {
                    var f = comp.bitPattern.littleEndian
                    withUnsafeBytes(of: &f) { out.append(contentsOf: $0) }
                }
            }
            out.append(contentsOf: [0, 0])
        }
        try out.write(to: URL(fileURLWithPath: path))
    }

    private static func lexLess(_ a: SIMD3<Int64>, _ b: SIMD3<Int64>) -> Bool {
        if a.x != b.x { return a.x < b.x }
        if a.y != b.y { return a.y < b.y }
        return a.z < b.z
    }
}
