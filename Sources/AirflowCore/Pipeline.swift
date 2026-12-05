import Foundation
#if canImport(simd)
import simd
#endif
import FoamKit

/// Case discovery and the analyse entry point. Everything here exists so a
/// caller can say "analyse this directory" without knowing how the case was set
/// up — speed, flow direction, body patch and reference area are all measured
/// from the case itself rather than supplied by hand.
public enum Pipeline {

    /// Time directories present, sorted numerically. `0` and `0.orig` excluded
    /// unless nothing else exists.
    public static func solvedTimes(caseDir: String) -> [String] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: caseDir) else { return [] }
        let numeric = items.filter { Double($0) != nil }
        let solved = numeric.filter { (Double($0) ?? 0) > 0 }
        let use = solved.isEmpty ? numeric : solved
        return use.sorted { (Double($0) ?? 0) < (Double($1) ?? 0) }
    }

    public static func patches(caseDir: String) throws -> [FoamPatch] {
        try PolyMesh.readBoundaryFile(caseDir + "/constant/polyMesh/boundary")
    }

    /// Freestream velocity vector, read from the inlet BC of a `U` file.
    /// Returns nil if no U file has a parseable inlet.
    public static func freestreamVelocity(caseDir: String) -> SIMD3<Double>? {
        let candidates = ["0.orig/U", "0/U"] + solvedTimes(caseDir: caseDir).map { "\($0)/U" }
        for rel in candidates {
            guard let text = try? String(contentsOfFile: caseDir + "/" + rel, encoding: .utf8)
            else { continue }
            // Find the first `uniform (x y z)` inside an inlet-like entry.
            for key in ["inlet", "freestreamValue", "inletValue"] {
                guard let r = text.range(of: key) else { continue }
                let tail = text[r.upperBound...]
                guard let open = tail.firstIndex(of: "("),
                      let close = tail[open...].firstIndex(of: ")") else { continue }
                let nums = tail[tail.index(after: open)..<close]
                    .split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
                    .compactMap { Double($0) }
                if nums.count == 3 && simd_length(SIMD3(nums[0], nums[1], nums[2])) > 0 {
                    return SIMD3(nums[0], nums[1], nums[2])
                }
            }
        }
        return nil
    }

    /// Kinematic viscosity from `constant/transportProperties`, if present.
    public static func caseViscosity(caseDir: String) -> Double? {
        guard let text = try? String(contentsOfFile: caseDir + "/constant/transportProperties",
                                     encoding: .utf8),
              let r = text.range(of: "nu") else { return nil }
        let tail = text[r.upperBound...]
        guard let semi = tail.firstIndex(of: ";") else { return nil }
        return tail[..<semi].split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
            .compactMap { Double($0) }.last
    }

    /// Reference quantities the case's own `forceCoeffs` function object uses.
    ///
    /// Worth reading rather than measuring: if Airflow references drag to a
    /// different area than OpenFOAM did, the two Cd values differ by exactly that
    /// area ratio and the disagreement looks like a physics error when it is only
    /// bookkeeping.
    public struct ForceReference: Sendable {
        public var referenceArea: Double?
        public var referenceLength: Double?
        public var speed: Double?
        public var density: Double?
    }

    public static func caseForceReference(caseDir: String) -> ForceReference {
        var ref = ForceReference()
        let candidates = ["/system/controlDict", "/system/functions", "/system/forceCoeffs"]
        for rel in candidates {
            guard let text = try? String(contentsOfFile: caseDir + rel, encoding: .utf8) else { continue }
            func scalar(_ key: String) -> Double? {
                guard let k = text.range(of: key) else { return nil }
                let tail = text[k.upperBound...]
                guard let semi = tail.firstIndex(of: ";") else { return nil }
                return tail[..<semi].split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
                    .compactMap { Double($0) }.first
            }
            ref.referenceArea = ref.referenceArea ?? scalar("Aref")
            ref.referenceLength = ref.referenceLength ?? scalar("lRef")
            ref.speed = ref.speed ?? scalar("magUInf")
            ref.density = ref.density ?? scalar("rhoInf")
        }
        return ref
    }

    /// Analyse a solved case end to end.
    public static func analyzeCase(caseDir: String,
                                   patch: String? = nil,
                                   time: String? = nil,
                                   speed: Double? = nil,
                                   altitude: Double = 0,
                                   angleOfAttackDeg: Double = 0,
                                   bodyDiameter: Double? = nil,
                                   progress: ((String, Double) -> Void)? = nil) throws -> AirflowReport {

        let times = solvedTimes(caseDir: caseDir)
        let chosenTime: String
        if let t = time, t != "latest" {
            guard times.contains(t) else { throw AirflowError.noSolvedTime(caseDir) }
            chosenTime = t
        } else {
            guard let t = times.last else { throw AirflowError.noSolvedTime(caseDir) }
            chosenTime = t
        }

        let all = try patches(caseDir: caseDir)
        let bodyPatch: String
        if let p = patch {
            guard all.contains(where: { $0.name == p }) else {
                throw AirflowError.missingPatch(p, available: all.map(\.name))
            }
            bodyPatch = p
        } else if let w = all.first(where: { $0.isWall }) {
            bodyPatch = w.name
        } else {
            throw AirflowError.missingPatch("(any wall)", available: all.map(\.name))
        }

        let uInf = freestreamVelocity(caseDir: caseDir)
        let magnitude = speed ?? uInf.map { simd_length($0) } ?? 50
        // The air travels along the inlet velocity vector, so that is "aft".
        let direction = uInf.map { simd_normalize($0) } ?? SIMD3<Double>(0, 0, -1)

        // Reference area needs the body radius, which needs the segmentation,
        // which needs only the flow axis — so load once with a provisional area
        // and rebuild the conditions from what was measured.
        var provisional = FlowConditions(
            speed: magnitude, altitude: altitude, angleOfAttackDeg: angleOfAttackDeg,
            flowDirection: [direction.x, direction.y, direction.z],
            referenceArea: 1, referenceLength: 1)

        let wall = try WallLoader.load(caseDir: caseDir, time: chosenTime, patch: bodyPatch,
                                       conditions: provisional, progress: progress)

        // Prefer, in order: what the caller asked for, what the case's own
        // forceCoeffs used, then the measured body radius.
        let caseRef = caseForceReference(caseDir: caseDir)
        if let d = bodyDiameter {
            provisional.referenceArea = .pi * d * d / 4
            provisional.referenceLength = d
        } else if let a = caseRef.referenceArea, a > 0 {
            provisional.referenceArea = a
            provisional.referenceLength = caseRef.referenceLength ?? (2 * (a / .pi).squareRoot())
        } else {
            let radius = wall.seg.bodyRadius
            provisional.referenceArea = .pi * radius * radius
            provisional.referenceLength = 2 * radius
        }

        progress?("Analysing", 0.95)
        let name = (caseDir as NSString).lastPathComponent
        return Analyzer.analyze(wall, conditions: provisional, caseDir: caseDir, caseName: name)
    }
}
