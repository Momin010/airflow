import Foundation
import FoamKit
#if canImport(simd)
import simd
#endif

// Validate the FoamKit pipeline end-to-end against a real case.
// usage: foamprobe <caseDir> [wallPatchName]

let args = CommandLine.arguments
guard args.count >= 2 else {
    print("usage: foamprobe <caseDir> [wallPatch]")
    exit(2)
}
let caseURL = URL(fileURLWithPath: args[1])
let wallName = args.count > 2 ? args[2] : nil

func stamp(_ label: String, _ t0: Date) {
    print(String(format: "  %-26s %6.2f s", (label as NSString).utf8String!, -t0.timeIntervalSinceNow))
}

guard let fcase = FoamCase(root: caseURL) else {
    print("Not an OpenFOAM case: \(caseURL.path)"); exit(1)
}
print("case      : \(fcase.name)")
print("times     : \(fcase.times)")
guard let time = fcase.latestTime else { print("no time dirs"); exit(1) }
print("using time: \(time)")
print("fields    : \(fcase.fields(at: time))")

var t0 = Date()
let mesh = try PolyMesh(polyMeshDir: fcase.polyMeshDir) { msg, _ in
    print("  .. \(msg)")
}
stamp("mesh load", t0)
print("points    : \(mesh.points.count)")
print("faces     : \(mesh.nFaces)")
print("cells     : \(mesh.nCells)")
print("bounds    : lo=\(mesh.bounds.lo) hi=\(mesh.bounds.hi)")
print("patches   :")
for p in mesh.patches {
    print("   \(p.name.padding(toLength: 12, withPad: " ", startingAt: 0)) \(p.type)  nFaces=\(p.nFaces) start=\(p.startFace)")
}

// --- wall surface ---
let wall = wallName.flatMap { mesh.patch(named: $0) } ?? mesh.patches.first { $0.isWall }
guard let wall else { print("no wall patch found"); exit(1) }
t0 = Date()
let surf = mesh.surface(for: wall)
stamp("surface extract", t0)
print("surface   : \(surf.positions.count) verts, \(surf.triangleCount) tris on '\(wall.name)'")
var sb = Bounds()
for p in surf.positions { sb.add(p) }
print("surf bbox : lo=\(sb.lo) hi=\(sb.hi)")

// --- velocity field ---
t0 = Date()
let uf = try FoamFile(path: fcase.fieldURL("U", at: time).path)
let U = try uf.readInternalVectorField(cellCount: mesh.nCells)
stamp("U load", t0)
print("U cells   : \(U.count)  (expected \(mesh.nCells))")
var umax: Float = 0
for v in U { umax = max(umax, simd_length(v)) }
print("max |U|   : \(umax) m/s")

// --- resample + trace ---
var box = Bounds()
box.add(sb.lo - SIMD3<Float>(0.09, 0.09, 0.55))
box.add(sb.hi + SIMD3<Float>(0.09, 0.09, 0.16))
t0 = Date()
let field = VelocityField(centres: mesh.cellCentres, values: U, box: box, targetVoxels: 320)
stamp("resample grid", t0)
print("grid      : \(field.dim.x)x\(field.dim.y)x\(field.dim.z) @ \(field.spacing) m  maxSpeed=\(field.maxSpeed)")

// seed upstream of the nose, on a plane normal to the flow (rocket axis = Z)
let rake = SeedRake(centre: SIMD3<Float>(sb.centre.x, sb.centre.y, box.hi.z - field.spacing * 2),
                    halfSize: SIMD2<Float>(0.075, 0.075),
                    axis: SIMD3<Float>(0, 0, 1),
                    countU: 40, countV: 40)
t0 = Date()
let lines = Streamlines.trace(field: field, rake: rake)
stamp("trace 1600 seeds", t0)
let totalPts = lines.reduce(0) { $0 + $1.points.count }
print("lines     : \(lines.count) traced, \(totalPts) points, avg \(totalPts / max(lines.count,1)) pts/line")
if let longest = lines.max(by: { $0.points.count < $1.points.count }) {
    print("longest   : \(longest.points.count) pts, start=\(longest.points.first!) end=\(longest.points.last!)")
}
print("OK")
