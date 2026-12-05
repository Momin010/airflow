import Foundation
import SwiftUI
import simd
import FoamKit

@MainActor
final class AppModel: ObservableObject {

    // ---- loaded data ----
    @Published var caseName: String = ""
    @Published var times: [String] = []
    @Published var selectedTime: String = ""
    @Published var patches: [FoamPatch] = []
    @Published var selectedPatch: String = ""
    @Published var scalarFields: [String] = []
    @Published var colourField: String = "p"

    // ---- status ----
    @Published var status: String = "No case loaded"
    @Published var busy = false
    @Published var progress: Double = 0
    @Published var stats: String = ""
    @Published var errorText: String?

    // ---- visual settings (mirrored into the renderer) ----
    @Published var surfaceColormap: Colormap = .coolWarm { didSet { renderer?.setSurfaceColormap(surfaceColormap) } }
    @Published var colormap: Colormap = .turbo   { didSet { renderer?.setLineColormap(colormap) } }
    @Published var showSurface = true            { didSet { renderer?.showSurface = showSurface } }
    @Published var showLines = true              { didSet { renderer?.showLines = showLines } }
    @Published var animate = true                { didSet { renderer?.animate = animate } }
    @Published var animSpeed: Double = 0.6       { didSet { renderer?.animSpeed = Float(animSpeed) } }
    @Published var lineWidth: Double = 0.45       { didSet { renderer?.lineWidth = Float(lineWidth) * 0.001 } }
    @Published var lineOpacity: Double = 1.0     { didSet { renderer?.lineOpacity = Float(lineOpacity) } }
    @Published var exposure: Double = 1.0       { didSet { renderer?.exposure = Float(exposure) } }
    @Published var bloom: Double = 0.32          { didSet { renderer?.bloom = Float(bloom) } }
    @Published var surfaceNeutral = false        { didSet { renderer?.surfaceNeutral = surfaceNeutral } }

    // ---- seeding ----
    /// How the seed points are arranged upstream of the body.
    enum SeedMode: String, CaseIterable, Identifiable {
        case sheet  = "Sheet"     // one flat curtain — body stays visible
        case cross  = "Cross"     // two perpendicular curtains
        case tube   = "Tube"      // ring of lines wrapping the body
        case volume = "Volume"    // full grid, densest
        var id: String { rawValue }
    }
    @Published var seedMode: SeedMode = .sheet   { didSet { retrace() } }
    @Published var seedCount: Double = 40        // per side of the rake
    @Published var seedSpread: Double = 1.7     // multiple of body radius
    @Published var gridRes: Double = 320

    @Published var speedRange = SIMD2<Float>(0, 60)
    @Published var surfRange = SIMD2<Float>(0, 1)

    weak var renderer: Renderer?

    private var mesh: PolyMesh?
    private var fcase: FoamCase?
    private var field: VelocityField?
    private var wallSurface: SurfaceMesh?
    private var cellU: [SIMD3<Float>] = []
    private var cellScalar: [Float] = []
    /// Body bounds in mesh space — all physics (seeding, tracing) happens here.
    private var surfBounds = Bounds()
    /// Body bounds after the display rotation — what the camera frames.
    private var displayBounds = Bounds()
    /// Applied on the CPU when filling vertex buffers, so the shaders need no
    /// model matrix. Passing one through the renderer proved fragile when
    /// SwiftUI rebuilt the view tree and swapped Renderer instances.
    private var displayRotation = matrix_identity_float4x4
    private var loadedURL: URL?

    // MARK: - loading

    func open(url: URL) {
        // SwiftUI can rebuild the view tree and re-fire onAppear; don't reload
        // the same 3.6M-cell case three times over.
        if loadedURL == url && !busy { return }
        guard let c = FoamCase(root: url) else {
            errorText = "\(url.lastPathComponent) is not an OpenFOAM case — no constant/polyMesh/points inside."
            return
        }
        loadedURL = url
        fcase = c
        caseName = c.name
        times = c.times
        selectedTime = c.latestTime ?? c.times.first ?? "0"
        errorText = nil
        Task { await loadAll() }
    }

    func reloadTime() { Task { await loadAll() } }

    /// Re-trace only (cheap): seeding or grid changed.
    func retrace() { Task { await buildStreamlines(rebuildGrid: true) } }

    private func setProgress(_ s: String, _ p: Double) {
        status = s; progress = p
    }

    func loadAll() async {
        guard let c = fcase else { return }
        busy = true
        defer { busy = false }
        let time = selectedTime
        setProgress("Reading mesh…", 0.05)

        do {
            let polyDir = c.polyMeshDir
            let m = try await Task.detached(priority: .userInitiated) {
                try PolyMesh(polyMeshDir: polyDir)
            }.value
            mesh = m
            patches = m.patches
            if selectedPatch.isEmpty || m.patch(named: selectedPatch) == nil {
                selectedPatch = (m.patches.first { $0.isWall } ?? m.patches.last)?.name ?? ""
            }
            scalarFields = c.fields(at: time).filter { ["p","k","omega","nut","yPlus"].contains($0) }
            if !scalarFields.contains(colourField) { colourField = scalarFields.first ?? "p" }

            setProgress("Reading fields…", 0.55)
            let uURL = c.fieldURL("U", at: time).path
            let n = m.nCells
            cellU = try await Task.detached(priority: .userInitiated) {
                try FoamFile(path: uURL).readInternalVectorField(cellCount: n)
            }.value

            await loadScalar()
            await buildSurface()
            await buildStreamlines(rebuildGrid: true)

            let tris = wallSurface?.triangleCount ?? 0
            stats = "\(m.nCells.formatted()) cells · \(tris.formatted()) tris"
            setProgress("Ready", 1)
        } catch {
            errorText = "\(error.localizedDescription)"
            setProgress("Failed", 0)
        }
    }

    private func loadScalar() async {
        guard let c = fcase, let m = mesh else { return }
        let path = c.fieldURL(colourField, at: selectedTime).path
        let n = m.nCells
        cellScalar = (try? await Task.detached(priority: .userInitiated) {
            try FoamFile(path: path).readInternalScalarField(cellCount: n)
        }.value) ?? [Float](repeating: 0, count: n)
    }

    func changeColourField() {
        Task {
            await loadScalar()
            await buildSurface()
        }
    }

    func changePatch() {
        Task {
            await buildSurface()
            await buildStreamlines(rebuildGrid: true)
        }
    }

    // MARK: - surface

    private func buildSurface() async {
        guard let m = mesh, let p = m.patch(named: selectedPatch) else { return }
        setProgress("Building surface…", 0.7)
        let surf = m.surface(for: p)
        wallSurface = surf

        surfBounds = Bounds()
        for v in surf.positions { surfBounds.add(v) }

        // robust colour range: 2nd..98th percentile, so one hot cell doesn't
        // flatten the whole map
        var vals = [Float](repeating: 0, count: surf.cellIndex.count)
        let sc = cellScalar
        for (i, ci) in surf.cellIndex.enumerated() {
            let k = Int(ci)
            vals[i] = (k >= 0 && k < sc.count) ? sc[k] : 0
        }
        let range = percentileRange(vals)
        surfRange = range

        // Bake the display rotation into the vertices.
        displayRotation = orientation(longAxis: longestAxis(surfBounds))
        let R = displayRotation
        displayBounds = Bounds()

        var verts = [SurfVert](); verts.reserveCapacity(surf.positions.count)
        for i in 0..<surf.positions.count {
            let p = rotate(R, surf.positions[i])
            let nr = rotate(R, surf.normals[i])
            displayBounds.add(p)
            verts.append(SurfVert(px: p.x, py: p.y, pz: p.z,
                                  nx: nr.x, ny: nr.y, nz: nr.z, val: vals[i]))
        }

        var sd = SceneData()
        sd.surfVerts = verts
        sd.surfIndices = surf.indices
        sd.surfRange = range
        sd.speedRange = speedRange
        pushSurface(sd)
    }

    private func pushSurface(_ sd: SceneData) {
        guard let r = renderer else { return }
        r.modelMatrix = matrix_identity_float4x4   // rotation already baked in
        r.surfRange = sd.surfRange
        r.uploadSurface(verts: sd.surfVerts, indices: sd.surfIndices)
        frameCamera()
    }

    @inline(__always)
    private func rotate(_ m: float4x4, _ v: SIMD3<Float>) -> SIMD3<Float> {
        let r = m * SIMD4<Float>(v.x, v.y, v.z, 0)
        return SIMD3<Float>(r.x, r.y, r.z)
    }

    // MARK: - streamlines

    private func buildStreamlines(rebuildGrid: Bool) async {
        guard let m = mesh, !cellU.isEmpty else { return }
        setProgress("Resampling flow…", 0.8)

        let sb = surfBounds
        let axis = longestAxis(sb)
        let span = sb.size
        let bodyR = max(span[(axis + 1) % 3], span[(axis + 2) % 3]) * 0.5

        // A focused box: tight across the body, long downstream to hold the wake.
        var box = Bounds()
        var lo = sb.lo, hi = sb.hi
        for a in 0..<3 where a != axis {
            lo[a] -= bodyR * Float(seedSpread) * 1.1
            hi[a] += bodyR * Float(seedSpread) * 1.1
        }
        // flow runs from +axis (nose) toward -axis
        lo[axis] -= span[axis] * 1.5
        hi[axis] += span[axis] * 0.35
        box.add(lo); box.add(hi)

        if rebuildGrid || field == nil {
            let centres = m.cellCentres, vals = cellU
            let res = Int(gridRes)
            field = await Task.detached(priority: .userInitiated) {
                VelocityField(centres: centres, values: vals, box: box, targetVoxels: res)
            }.value
        }
        guard let f = field else { return }

        setProgress("Tracing streamlines…", 0.92)
        var axisVec = SIMD3<Float>(0, 0, 0)
        axisVec[axis] = 1

        var centre = sb.centre
        centre[axis] = box.hi[axis] - f.spacing * 2
        let half = bodyR * Float(seedSpread)
        let n = max(2, Int(seedCount))

        // A dense 2-D seed cloud builds an opaque shell of ribbons that hides the
        // body, so only Volume/Tube fill both axes; Sheet keeps one curtain.
        var rakes: [SeedRake] = []
        switch seedMode {
        case .sheet:
            // spread across the horizontal cross-stream axis so the curtain is
            // seen in perspective rather than face-on as a solid wall
            rakes = [SeedRake(centre: centre, halfSize: SIMD2<Float>(0, half),
                              axis: axisVec, countU: 1, countV: n)]
        case .cross:
            rakes = [SeedRake(centre: centre, halfSize: SIMD2<Float>(half, 0),
                              axis: axisVec, countU: n, countV: 1),
                     SeedRake(centre: centre, halfSize: SIMD2<Float>(0, half),
                              axis: axisVec, countU: 1, countV: n)]
        case .tube:
            var r = SeedRake(centre: centre, halfSize: SIMD2<Float>(half, half),
                             axis: axisVec, countU: max(6, n / 3), countV: max(6, n / 3))
            r.disc = true
            rakes = [r]
        case .volume:
            var r = SeedRake(centre: centre, halfSize: SIMD2<Float>(half, half),
                             axis: axisVec, countU: n, countV: n)
            r.disc = true
            rakes = [r]
        }

        let rakeList = rakes
        let lines = await Task.detached(priority: .userInitiated) {
            rakeList.flatMap {
                Streamlines.trace(field: f, rake: $0, stepScale: 0.55,
                                  maxSteps: 6000, minSpeedFrac: 0.008)
            }
        }.value

        var smin: Float = .greatestFiniteMagnitude, smax: Float = 0
        for l in lines { for s in l.speeds { smin = min(smin, s); smax = max(smax, s) } }
        if smin > smax { smin = 0; smax = 1 }
        speedRange = SIMD2<Float>(0, smax)

        let (lv, li) = Self.ribbons(from: lines, rotation: displayRotation)
        renderer?.speedRange = speedRange
        renderer?.uploadLines(verts: lv, indices: li)
        setProgress("Ready", 1)
    }

    /// Expand polylines into camera-facing ribbon strips.
    static func ribbons(from lines: [Streamline],
                        rotation R: float4x4) -> ([LineVert], [UInt32]) {
        var verts: [LineVert] = []
        var idx: [UInt32] = []
        verts.reserveCapacity(lines.reduce(0) { $0 + $1.points.count } * 2)

        @inline(__always) func rot(_ v: SIMD3<Float>) -> SIMD3<Float> {
            let r = R * SIMD4<Float>(v.x, v.y, v.z, 0)
            return SIMD3<Float>(r.x, r.y, r.z)
        }

        for line in lines {
            let n = line.points.count
            guard n >= 2 else { continue }
            let base = UInt32(verts.count)
            var arc: Float = 0
            for i in 0..<n {
                let p = rot(line.points[i])
                let a = line.points[max(i - 1, 0)]
                let b = line.points[min(i + 1, n - 1)]
                var t = b - a
                if simd_length(t) < 1e-9 { t = SIMD3<Float>(0, 0, 1) }
                t = rot(simd_normalize(t))
                if i > 0 { arc += simd_distance(line.points[i], line.points[i - 1]) }
                for s in [Float(-1), Float(1)] {
                    verts.append(LineVert(px: p.x, py: p.y, pz: p.z,
                                          tx: t.x, ty: t.y, tz: t.z,
                                          speed: line.speeds[i], arc: arc, side: s))
                }
            }
            for i in 0..<(n - 1) {
                let a = base + UInt32(i * 2)
                idx.append(contentsOf: [a, a + 1, a + 2, a + 1, a + 3, a + 2])
            }
        }
        return (verts, idx)
    }

    // MARK: - helpers

    private func percentileRange(_ v: [Float]) -> SIMD2<Float> {
        guard !v.isEmpty else { return SIMD2(0, 1) }
        var s = v.filter { $0.isFinite }
        guard !s.isEmpty else { return SIMD2(0, 1) }
        s.sort()
        let lo = s[Int(Double(s.count) * 0.01)]
        let hi = s[min(Int(Double(s.count) * 0.99), s.count - 1)]
        return hi > lo ? SIMD2(lo, hi) : SIMD2(lo, lo + 1)
    }

    private func longestAxis(_ b: Bounds) -> Int {
        let s = b.size
        if s.x >= s.y && s.x >= s.z { return 0 }
        if s.y >= s.z { return 1 }
        return 2
    }

    func frameCamera() {
        guard let r = renderer else { return }
        let b = displayBounds
        guard b.radius.isFinite, b.radius > 0 else { return }
        r.camera.target = b.centre
        r.camera.distance = b.radius * 3.3
    }
}

extension FileHandle {
    func write(_ s: String, using: String.Encoding) {
        if let d = s.data(using: .utf8) { self.write(d) }
    }
}
