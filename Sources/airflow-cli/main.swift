import Foundation
import AirflowCore
#if canImport(simd)
import simd
#endif

// airflow-cli — the pipeline from a terminal.
//
//   airflow-cli analyze <caseDir> [--patch rocket] [--speed 50] [--time latest]
//                                 [--diameter 0.05] [--json out.json] [--html out.html]

func die(_ msg: String) -> Never {
    FileHandle.standardError.write(Data(("error: " + msg + "\n").utf8))
    exit(1)
}

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else {
    print("""
    airflow — rocket CFD, from an STL to things worth changing

      export-cp <caseDir>   Surface Cp per wall face as x,y,z,cp CSV (for RocketScope)
        --out <path>        Output file (default: cp.csv)
        --speed <m/s>       Freestream speed (default: the case's inlet)

      check <stl>           Geometry sanity. Run this before spending CPU on a mesh.
        --scale <f>         Multiplier to metres (default: auto-detect mm vs m)
        --json              Emit JSON instead of text
                            Exits 3 if the surface is not closed and manifold.

      run <stl>             The whole pipeline: build a case, mesh, solve, analyse
        --case <dir>        Where to put the case (default: ~/rocket-cfd/<name>)
        --speed <m/s>       Freestream speed (default: 50)
        --altitude <m>      Site altitude, for air properties (default: 0)
        --alpha <deg>       Angle of attack. Needed for a centre of pressure.
        --fidelity <f>      quick | standard | fine (default: standard)
        --procs <n>         Cores to use (default: all but two)
        --setup-only        Write the case and stop
        --force             Solve even if the geometry is not watertight
        --verbose           Stream the solver output

      analyze <caseDir>     Analyse an already-solved case
        --patch <name>      Body patch (default: first wall patch)
        --speed <m/s>       Override the freestream speed
        --altitude <m>      Site altitude (default: 0)
        --diameter <m>      Reference diameter (default: the case's own Aref)
        --time <dir>        Time directory (default: latest)
        --json <path>       Write the full report as JSON
        --html <path>       Write a self-contained HTML report
        --quiet             Suppress the terminal summary

      preflight <spec.json> Verify a design against the failure modes CFD cannot see
        --case <dir>        Cross-check against a solved case
        --report <path>     Cross-check against a saved report JSON
        --json <path>       Write the result as JSON
                            Exits 2 on a no-go.

      spec-template         Print an example rocket spec to edit

    Reports carry a trust grade A-D. Read it before quoting an absolute number.
    """)
    exit(0)
}

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: "--" + name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let flag = { (n: String) in args.contains("--" + n) }

switch command {
case "analyze":
    guard args.count > 1, !args[1].hasPrefix("--") else { die("analyze needs a case directory") }
    let caseDir = (args[1] as NSString).expandingTildeInPath
    do {
        let report = try Pipeline.analyzeCase(
            caseDir: caseDir,
            patch: option("patch"),
            time: option("time"),
            speed: option("speed").flatMap(Double.init),
            altitude: option("altitude").flatMap(Double.init) ?? 0,
            bodyDiameter: option("diameter").flatMap(Double.init),
            progress: flag("quiet") ? nil : { msg, frac in
                FileHandle.standardError.write(Data(String(format: "  %3.0f%%  %@\n",
                                                           frac * 100, msg).utf8))
            })

        if let p = option("json") {
            try report.json().write(toFile: (p as NSString).expandingTildeInPath,
                                    atomically: true, encoding: .utf8)
            FileHandle.standardError.write(Data("wrote \(p)\n".utf8))
        }
        if let p = option("html") {
            try ReportHTML.render(report).write(toFile: (p as NSString).expandingTildeInPath,
                                               atomically: true, encoding: .utf8)
            FileHandle.standardError.write(Data("wrote \(p)\n".utf8))
        }
        if !flag("quiet") { print(TerminalReport.render(report)) }
        if option("json") == nil && option("html") == nil && flag("quiet") {
            print(try report.json())
        }
    } catch {
        die(error.localizedDescription)
    }

case "export-cp":
    // Surface pressure coefficient per wall face, as the x,y,z,cp CSV that
    // RocketScope paints onto the airframe.
    guard args.count > 1, !args[1].hasPrefix("--") else { die("export-cp needs a case directory") }
    let caseDir = (args[1] as NSString).expandingTildeInPath
    do {
        guard let time = Pipeline.solvedTimes(caseDir: caseDir).last else {
            throw AirflowError.noSolvedTime(caseDir)
        }
        let all = try Pipeline.patches(caseDir: caseDir)
        guard let patch = option("patch") ?? all.first(where: { $0.isWall })?.name else {
            throw AirflowError.missingPatch("(any wall)", available: all.map(\.name))
        }
        let uInf = Pipeline.freestreamVelocity(caseDir: caseDir)
        let speed = option("speed").flatMap(Double.init) ?? uInf.map { simd_length($0) } ?? 50
        let dir = uInf.map { simd_normalize($0) } ?? SIMD3<Double>(0, 0, -1)
        let cond = FlowConditions(speed: speed, altitude: 0, angleOfAttackDeg: 0,
                                  flowDirection: [dir.x, dir.y, dir.z],
                                  referenceArea: 1, referenceLength: 1)
        let wall = try WallLoader.load(caseDir: caseDir, time: time, patch: patch, conditions: cond)
        let q = 0.5 * cond.atmosphere.density * speed * speed
        var out = "x,y,z,cp\n"
        out.reserveCapacity(wall.faces.count * 40)
        for i in 0..<wall.faces.count {
            let c = wall.faces.centre[i]
            out += String(format: "%.6f,%.6f,%.6f,%.5f\n", c.x, c.y, c.z, wall.pressure[i] / q)
        }
        let path = ((option("out") ?? "cp.csv") as NSString).expandingTildeInPath
        try out.write(toFile: path, atomically: true, encoding: .utf8)
        FileHandle.standardError.write(Data("wrote \(wall.faces.count) faces to \(path)\n".utf8))
    } catch {
        die(error.localizedDescription)
    }

case "check":
    // Geometry sanity before spending an hour of CPU on it.
    guard args.count > 1, !args[1].hasPrefix("--") else { die("check needs an STL path") }
    do {
        let d = try STLReader.diagnose(path: (args[1] as NSString).expandingTildeInPath,
                                       unitScale: option("scale").flatMap(Double.init))
        if flag("json") {
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try enc.encode(d), as: UTF8.self))
        } else {
            print(TerminalReport.renderSTL(d))
        }
        if !d.isWatertight { exit(3) }
    } catch { die(error.localizedDescription) }

case "run":
    // The whole pipeline: STL to findings.
    guard args.count > 1, !args[1].hasPrefix("--") else { die("run needs an STL path") }
    let stl = (args[1] as NSString).expandingTildeInPath
    do {
        let fidelity = MeshFidelity(rawValue: option("fidelity") ?? "standard") ?? .standard
        let dir = option("case").map { ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() + "/rocket-cfd/"
                + ((stl as NSString).lastPathComponent as NSString)
                    .deletingPathExtension.lowercased())

        guard OpenFOAM.isAvailable else { die("no OpenFOAM installation found") }

        let setup = try CaseBuilder.build(
            stl: stl, caseDir: dir,
            speed: option("speed").flatMap(Double.init) ?? 50,
            altitude: option("altitude").flatMap(Double.init) ?? 0,
            angleOfAttackDeg: option("alpha").flatMap(Double.init) ?? 0,
            fidelity: fidelity,
            processors: option("procs").flatMap(Int.init)
                ?? max(1, ProcessInfo.processInfo.activeProcessorCount - 2),
            unitScale: option("scale").flatMap(Double.init))

        FileHandle.standardError.write(Data(TerminalReport.renderSTL(setup.diagnosis).utf8))
        if !setup.diagnosis.isWatertight && !flag("force") {
            die("geometry is not watertight — fix it, or pass --force to solve anyway "
                + "(the analysis will quantify the error either way)")
        }
        FileHandle.standardError.write(Data(String(format:
            "\nCase written to %@\n  %@ fidelity, %d cores, roughly %d cells\n\n",
            dir, fidelity.rawValue, setup.processors, setup.estimatedCells).utf8))

        if flag("setup-only") { exit(0) }

        let solve = try Solver.run(setup, progress: { msg, frac in
            FileHandle.standardError.write(Data(String(format: "  %3.0f%%  %@\n",
                                                       frac * 100, msg).utf8))
        }, logLine: flag("verbose") ? { line in
            FileHandle.standardError.write(Data(("      " + line + "\n").utf8))
        } : nil)

        guard solve.succeeded else { die(solve.message) }
        FileHandle.standardError.write(Data(String(format:
            "\nSolved in %.1f min\n", solve.totalDurationS / 60).utf8))

        let report = try Pipeline.analyzeCase(caseDir: dir)
        let out = dir + "/airflow-report"
        try report.json().write(toFile: out + ".json", atomically: true, encoding: .utf8)
        try ReportHTML.render(report).write(toFile: out + ".html", atomically: true, encoding: .utf8)
        print(TerminalReport.render(report))
        FileHandle.standardError.write(Data("\nwrote \(out).json and \(out).html\n".utf8))
    } catch { die(error.localizedDescription) }

case "preflight":
    guard args.count > 1, !args[1].hasPrefix("--") else { die("preflight needs a spec JSON file") }
    let specPath = (args[1] as NSString).expandingTildeInPath
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: specPath))
        let spec = try JSONDecoder().decode(RocketSpec.self, from: data)

        // An Airflow report makes the checks sharper: real Cd, real fin loads.
        var cfd: AirflowReport? = nil
        if let casePath = option("case") {
            cfd = try? Pipeline.analyzeCase(caseDir: (casePath as NSString).expandingTildeInPath)
        } else if let reportPath = option("report"),
                  let d = try? Data(contentsOf: URL(fileURLWithPath:
                      (reportPath as NSString).expandingTildeInPath)) {
            cfd = try? JSONDecoder().decode(AirflowReport.self, from: d)
        }

        let result = Preflight.check(spec, cfd: cfd)
        if let p = option("json") {
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(result).write(to: URL(fileURLWithPath: (p as NSString).expandingTildeInPath))
            FileHandle.standardError.write(Data("wrote \(p)\n".utf8))
        }
        if !flag("quiet") { print(TerminalReport.renderPreflight(result)) }
        if result.decision == "no-go" { exit(2) }
    } catch {
        die(error.localizedDescription)
    }

case "spec-template":
    // A filled-in example, so there is something to edit rather than a blank page.
    let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: try! enc.encode(RocketSpec.template), as: UTF8.self))

default:
    die("unknown command '\(command)'")
}
