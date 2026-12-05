import Foundation
#if canImport(simd)
import simd
#endif
import FoamKit

/// Per-face wall data for one solved time, in SI units, ready to integrate.
///
/// OpenFOAM's incompressible solvers store `p` and `wallShearStress` divided by
/// density, so both are multiplied by rho on the way in. Getting that wrong is
/// a silent 1.225x error, which is why it happens exactly once, here.
public struct WallDataset: Sendable {
    public var faces: PolyMesh.WallFaces
    public var seg: Segmentation
    /// Gauge pressure, Pa.
    public var pressure: [Double]
    /// Wall shear stress vector, Pa. Points along the direction the fluid drags
    /// the surface, so a negative axial component means reversed (separated) flow.
    public var shear: [SIMD3<Double>]
    /// Wall-normal y+ of the first cell. Empty if the case has no yPlus field.
    public var yPlus: [Double]
    public var patchName: String
    public var time: String
    public var nCells: Int
    public var hasShear: Bool { !shear.isEmpty }
    public var hasYPlus: Bool { !yPlus.isEmpty }
}

public enum WallLoader {

    /// Load the wall dataset for `patch` at `time` from a reconstructed case.
    ///
    /// `p` is read from the owner cells rather than the patch: its wall BC is
    /// `zeroGradient`, which writes no value list but means the cell value *is*
    /// the face value.
    public static func load(caseDir: String,
                            time: String,
                            patch patchName: String,
                            conditions: FlowConditions,
                            progress: ((String, Double) -> Void)? = nil) throws -> WallDataset {

        progress?("Reading mesh", 0.05)
        let mesh = try PolyMesh(polyMeshDir: caseDir + "/constant/polyMesh")
        guard let patch = mesh.patch(named: patchName) else {
            throw AirflowError.missingPatch(patchName, available: mesh.patches.map(\.name))
        }
        progress?("Extracting wall faces", 0.45)
        let faces = mesh.wallFaces(for: patch)
        let seg = Segmenter.segment(faces, flow: conditions.axis)

        let rho = conditions.atmosphere.density
        let tDir = caseDir + "/" + time

        progress?("Reading pressure", 0.6)
        var pressure = [Double](repeating: 0, count: faces.count)
        let pFile = try FoamFile(path: tDir + "/p")
        let pCells = try pFile.readInternalScalarField(cellCount: mesh.nCells)
        for i in 0..<faces.count {
            let c = Int(faces.owner[i])
            if c >= 0 && c < pCells.count { pressure[i] = Double(pCells[c]) * rho }
        }

        progress?("Reading wall shear", 0.8)
        var shear: [SIMD3<Double>] = []
        if let tau = try? FoamFile(path: tDir + "/wallShearStress")
            .readPatchVectorField(patchName, faceCount: patch.nFaces), tau.count >= faces.count {
            shear = (0..<faces.count).map {
                SIMD3<Double>(Double(tau[$0].x), Double(tau[$0].y), Double(tau[$0].z)) * rho
            }
        }

        progress?("Reading y+", 0.92)
        var yPlus: [Double] = []
        if let yp = try? FoamFile(path: tDir + "/yPlus")
            .readPatchScalarField(patchName, faceCount: patch.nFaces), yp.count >= faces.count {
            yPlus = (0..<faces.count).map { Double(yp[$0]) }
        }

        return WallDataset(faces: faces, seg: seg, pressure: pressure, shear: shear,
                           yPlus: yPlus, patchName: patchName, time: time, nCells: mesh.nCells)
    }
}

public enum AirflowError: LocalizedError {
    case missingPatch(String, available: [String])
    case noSolvedTime(String)
    case missingField(String, String)
    case internalFailure(String)
    case solverFailed(String, log: String)
    case badGeometry(String)

    public var errorDescription: String? {
        switch self {
        case .missingPatch(let p, let a):
            return "No patch '\(p)' in this case. Available: \(a.joined(separator: ", "))"
        case .noSolvedTime(let d):
            return "No solved time directory in \(d) — has the case been run and reconstructed?"
        case .missingField(let f, let t):
            return "Field '\(f)' missing at time \(t). Run: simpleFoam -postProcess -func \(f) -latestTime"
        case .internalFailure(let w): return "Internal failure: \(w)"
        case .solverFailed(let s, _):  return "OpenFOAM step '\(s)' failed"
        case .badGeometry(let w):      return "Geometry problem: \(w)"
        }
    }
}
