import Foundation

/// Drives the native OpenFOAM installation. No Docker: OpenFOAM v2506 is
/// installed as an app bundle, and its environment comes from an etc/bashrc that
/// has to be sourced into a login shell before any solver binary is on PATH.
public enum OpenFOAM {

    /// Locate the bashrc that sets up the OpenFOAM environment.
    public static func findBashrc() -> String? {
        let fm = FileManager.default
        // The app-bundle install, which is what is actually on this machine.
        if let apps = try? fm.contentsOfDirectory(atPath: "/Applications") {
            for app in apps.filter({ $0.hasPrefix("OpenFOAM") }).sorted().reversed() {
                let p = "/Applications/\(app)/Contents/Resources/etc/bashrc"
                if fm.fileExists(atPath: p) { return p }
            }
        }
        // Homebrew and source installs.
        for p in ["/usr/lib/openfoam/openfoam2506/etc/bashrc", "/opt/homebrew/opt/openfoam/share/openfoam/etc/bashrc",
                  "/usr/local/opt/openfoam/share/openfoam/etc/bashrc",
                  (NSHomeDirectory() + "/OpenFOAM/OpenFOAM-v2506/etc/bashrc")] {
            if fm.fileExists(atPath: p) { return p }
        }
        return nil
    }

    public static var isAvailable: Bool { findBashrc() != nil }

    /// One step of the pipeline, and what it produced.
    public struct StepResult: Codable, Sendable {
        public var name: String
        public var command: String
        public var exitCode: Int32
        public var durationS: Double
        public var logPath: String
        /// Last few lines, so a failure explains itself without opening the log.
        public var tail: String
        public var succeeded: Bool { exitCode == 0 }
    }

    /// Run a command with the OpenFOAM environment loaded, from inside `caseDir`.
    @discardableResult
    public static func run(_ command: String, in caseDir: String, logName: String,
                           name: String,
                           onLine: ((String) -> Void)? = nil) throws -> StepResult {
        guard let bashrc = findBashrc() else {
            throw AirflowError.solverFailed("environment",
                log: "No OpenFOAM installation found. Looked in /Applications, Homebrew and $HOME.")
        }
        let logPath = caseDir + "/log." + logName
        let script = """
        source "\(bashrc)" >/dev/null 2>&1
        cd "\(caseDir)" || exit 90
        \(command)
        """

        let start = Date()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-lc", script]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice

        var captured = Data()
        let handle = pipe.fileHandleForReading
        try p.run()

        // Stream so long meshing and solving steps can report progress.
        var pending = ""
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            captured.append(chunk)
            if let onLine {
                pending += String(decoding: chunk, as: UTF8.self)
                while let nl = pending.firstIndex(of: "\n") {
                    onLine(String(pending[pending.startIndex..<nl]))
                    pending = String(pending[pending.index(after: nl)...])
                }
            }
        }
        p.waitUntilExit()
        try? captured.write(to: URL(fileURLWithPath: logPath))

        let text = String(decoding: captured, as: UTF8.self)
        let lines = text.split(separator: "\n")
        return StepResult(name: name, command: command, exitCode: p.terminationStatus,
                          durationS: Date().timeIntervalSince(start), logPath: logPath,
                          tail: lines.suffix(12).joined(separator: "\n"))
    }
}

public struct SolveResult: Codable, Sendable {
    public var setup: CaseSetup
    public var steps: [OpenFOAM.StepResult]
    public var succeeded: Bool
    public var totalDurationS: Double
    public var finalTime: String?
    public var cellCount: Int?
    public var message: String
}

public enum Solver {

    /// Mesh and solve a case that CaseBuilder has already written.
    ///
    /// The step order is the part that took the longest to get right, so it is
    /// fixed here rather than left to the caller: features before snapping,
    /// potentialFoam to give SIMPLE a sane starting field, decompose before the
    /// parallel run, and reconstruct plus a wallShearStress pass afterwards so
    /// the analysis has everything it needs.
    public static func run(_ setup: CaseSetup,
                           progress: ((String, Double) -> Void)? = nil,
                           logLine: ((String) -> Void)? = nil) throws -> SolveResult {

        let dir = setup.caseDir
        let n = setup.processors
        let parallel = n > 1
        let mpi = parallel ? "mpirun -np \(n) " : ""
        let par = parallel ? " -parallel" : ""
        let start = Date()
        var steps: [OpenFOAM.StepResult] = []

        // A fresh 0 from 0.orig every run, so a re-run is never contaminated by
        // the previous solution.
        let fm = FileManager.default
        try? fm.removeItem(atPath: dir + "/0")
        try fm.copyItem(atPath: dir + "/0.orig", toPath: dir + "/0")

        var plan: [(String, String, Double)] = [
            ("blockMesh", "blockMesh", 0.05),
            ("surfaceFeatureExtract", "surfaceFeatureExtract", 0.08),
            ("snappyHexMesh", "snappyHexMesh -overwrite", 0.45),
            ("checkMesh", "checkMesh -constant -allGeometry -allTopology || true", 0.50),
        ]
        if parallel {
            plan += [
                ("decomposePar", "decomposePar -force", 0.55),
                ("potentialFoam", "\(mpi)potentialFoam\(par) -writephi", 0.60),
                ("simpleFoam", "\(mpi)simpleFoam\(par)", 0.90),
                ("reconstructParMesh", "reconstructParMesh -constant", 0.93),
                ("reconstructPar", "reconstructPar -latestTime", 0.96),
            ]
        } else {
            plan += [
                ("potentialFoam", "potentialFoam -writephi", 0.60),
                ("simpleFoam", "simpleFoam", 0.94),
            ]
        }
        // The analysis needs wall shear; compute it on the reconstructed case.
        plan.append(("wallShearStress",
                     "simpleFoam -postProcess -func wallShearStress -latestTime", 0.99))

        var message = "Solve complete."
        var ok = true
        for (name, cmd, frac) in plan {
            progress?(label(name), frac)
            let r = try OpenFOAM.run(cmd, in: dir, logName: name, name: name, onLine: logLine)
            steps.append(r)
            // checkMesh is advisory; everything else is load-bearing.
            if !r.succeeded && name != "checkMesh" {
                ok = false
                message = "Failed at \(name) (exit \(r.exitCode)). Tail of log.\(name):\n" + r.tail
                break
            }
        }

        let times = Pipeline.solvedTimes(caseDir: dir)
        var cells: Int? = nil
        if let log = try? String(contentsOfFile: dir + "/log.checkMesh", encoding: .utf8),
           let r = log.range(of: "cells:") {
            cells = Int(log[r.upperBound...].prefix(20)
                .split(whereSeparator: { $0 == " " || $0 == "\n" }).first ?? "")
        }

        if ok && times.isEmpty {
            ok = false
            message = "Solver reported success but wrote no time directory."
        }

        return SolveResult(setup: setup, steps: steps, succeeded: ok,
                           totalDurationS: Date().timeIntervalSince(start),
                           finalTime: times.last, cellCount: cells, message: message)
    }

    private static func label(_ step: String) -> String {
        switch step {
        case "blockMesh":             return "Building the background mesh"
        case "surfaceFeatureExtract": return "Extracting sharp edges from the geometry"
        case "snappyHexMesh":         return "Meshing around the rocket"
        case "checkMesh":             return "Checking mesh quality"
        case "decomposePar":          return "Splitting the case across cores"
        case "potentialFoam":         return "Initialising the flow field"
        case "simpleFoam":            return "Solving"
        case "reconstructParMesh":    return "Reassembling the mesh"
        case "reconstructPar":        return "Reassembling the solution"
        case "wallShearStress":       return "Computing wall shear stress"
        default:                      return step
        }
    }
}
