import Foundation
import AirflowCore

// airflow-mcp — the Airflow pipeline as an MCP server over stdio.
//
// Protocol: newline-delimited JSON-RPC 2.0 on stdin/stdout. Anything the server
// wants to say to a human goes to stderr, because stdout is the wire.
//
// Design note: solves take minutes to an hour, which is far longer than any MCP
// client will wait on a single call. So solving is a job — `airflow_solve` starts
// it and returns immediately, `airflow_job` reports progress. Everything else is
// fast enough to answer inline.

let out = FileHandle.standardOutput
let err = FileHandle.standardError

func log(_ s: String) { err.write(Data((s + "\n").utf8)) }

// MARK: - job registry

final class JobRegistry {
    struct Job {
        var id: String
        var caseDir: String
        var state: String            // running, done, failed
        var stage: String
        var progress: Double
        var startedAt: Date
        var finishedAt: Date?
        var message: String
        var lastLines: [String]
    }
    private var jobs: [String: Job] = [:]
    private let lock = NSLock()
    private var counter = 0

    func create(caseDir: String) -> String {
        lock.lock(); defer { lock.unlock() }
        counter += 1
        let id = "job\(counter)"
        jobs[id] = Job(id: id, caseDir: caseDir, state: "running", stage: "starting",
                       progress: 0, startedAt: Date(), finishedAt: nil,
                       message: "", lastLines: [])
        return id
    }
    func update(_ id: String, _ body: (inout Job) -> Void) {
        lock.lock(); defer { lock.unlock() }
        if var j = jobs[id] { body(&j); jobs[id] = j }
    }
    func get(_ id: String) -> Job? { lock.lock(); defer { lock.unlock() }; return jobs[id] }
    func all() -> [Job] { lock.lock(); defer { lock.unlock() }; return Array(jobs.values) }
}
let jobs = JobRegistry()

// MARK: - analysis cache
//
// Re-analysing a 3.6M-cell case takes a couple of seconds; a conversation asks
// about the same case a dozen times over.

final class ReportCache {
    private var store: [String: AirflowReport] = [:]
    private let lock = NSLock()

    func report(caseDir: String, patch: String?, time: String?,
                speed: Double?, altitude: Double, alpha: Double,
                diameter: Double?) throws -> AirflowReport {
        let parts: [String] = [caseDir, patch ?? "-", time ?? "latest",
                               speed.map { String($0) } ?? "-",
                               String(altitude), String(alpha),
                               diameter.map { String($0) } ?? "-"]
        let key = parts.joined(separator: "|")
        lock.lock()
        if let r = store[key] { lock.unlock(); return r }
        lock.unlock()
        let r = try Pipeline.analyzeCase(caseDir: caseDir, patch: patch, time: time,
                                        speed: speed, altitude: altitude,
                                        angleOfAttackDeg: alpha, bodyDiameter: diameter)
        lock.lock(); store[key] = r; lock.unlock()
        return r
    }
}
let cache = ReportCache()

// MARK: - argument helpers

func encodeToAny<T: Encodable>(_ v: T) throws -> Any {
    let d = try JSONEncoder().encode(v)
    return try JSONSerialization.jsonObject(with: d)
}

func str(_ p: [String: Any], _ k: String) -> String? {
    if let s = p[k] as? String, !s.isEmpty { return (s as NSString).expandingTildeInPath }
    return nil
}
func num(_ p: [String: Any], _ k: String) -> Double? {
    if let d = p[k] as? Double { return d }
    if let i = p[k] as? Int { return Double(i) }
    if let s = p[k] as? String { return Double(s) }
    return nil
}
func boolean(_ p: [String: Any], _ k: String) -> Bool { (p[k] as? Bool) ?? false }

// MARK: - tool schemas

func schema(_ props: [String: Any], required: [String] = []) -> [String: Any] {
    ["type": "object", "properties": props, "required": required]
}
let sString: [String: Any] = ["type": "string"]
let sNumber: [String: Any] = ["type": "number"]
let sBool: [String: Any] = ["type": "boolean"]

func described(_ base: [String: Any], _ d: String) -> [String: Any] {
    var b = base; b["description"] = d; return b
}

let caseDirProp = described(sString,
    "Path to an OpenFOAM case directory that has already been solved.")

let tools: [[String: Any]] = [
    [
        "name": "airflow_check_geometry",
        "description": """
            Inspect an STL before spending CPU on it. Reports triangle count, units, length \
            and diameter, and whether the surface is closed and manifold. Run this first on \
            any new export from Fusion: a surface that is not closed, or one made of several \
            nested shells, makes the mesher fill the inside of the airframe, which corrupts \
            the drag number in a way that still looks plausible. Returns findings with fixes.
            """,
        "inputSchema": schema([
            "stl_path": described(sString, "Path to the STL file."),
            "unit_scale": described(sNumber,
                "Multiplier to reach metres. Omit to auto-detect (mm vs m)."),
        ], required: ["stl_path"]),
    ],
    [
        "name": "airflow_setup_case",
        "description": """
            Write a complete, runnable OpenFOAM case from an STL without solving it. \
            Normalises the geometry (metres, nose at +Z), sizes the domain and mesh from the \
            body diameter, and writes every dictionary and initial field. Use this to inspect \
            or hand-edit the setup before committing CPU to a solve.
            """,
        "inputSchema": schema([
            "stl_path": described(sString, "Path to the STL file."),
            "case_dir": described(sString, "Where to write the case. Defaults to ~/rocket-cfd/<name>."),
            "speed": described(sNumber, "Freestream speed in m/s. Default 50."),
            "altitude": described(sNumber, "Site altitude in m, for air properties. Default 0."),
            "alpha": described(sNumber,
                "Angle of attack in degrees. Non-zero is required to get a centre of pressure."),
            "fidelity": described(["type": "string", "enum": ["quick", "standard", "fine"]],
                "quick = minutes, standard = 15-30 min, fine = an hour or more. Default standard."),
            "processors": described(sNumber, "Cores to use. Defaults to all but two."),
            "unit_scale": described(sNumber, "Multiplier to reach metres. Omit to auto-detect."),
        ], required: ["stl_path"]),
    ],
    [
        "name": "airflow_solve",
        "description": """
            Start a full solve in the background: mesh, initialise, run simpleFoam, \
            reconstruct, and compute wall shear stress. Returns a job id immediately because \
            this takes minutes to an hour. Poll airflow_job for progress, then call \
            airflow_summary when it reports done.
            """,
        "inputSchema": schema([
            "stl_path": described(sString, "STL to build a case from."),
            "case_dir": described(sString, "Where to write the case."),
            "speed": described(sNumber, "Freestream speed in m/s. Default 50."),
            "altitude": described(sNumber, "Site altitude in m. Default 0."),
            "alpha": described(sNumber, "Angle of attack in degrees. Default 0."),
            "fidelity": described(["type": "string", "enum": ["quick", "standard", "fine"]],
                "Default standard."),
            "processors": described(sNumber, "Cores to use."),
            "force": described(sBool, "Solve even if the geometry is not watertight."),
        ], required: ["stl_path"]),
    ],
    [
        "name": "airflow_job",
        "description": "Progress of a solve started by airflow_solve. Omit job_id to list all jobs.",
        "inputSchema": schema(["job_id": described(sString, "Job id, e.g. job1.")]),
    ],
    [
        "name": "airflow_summary",
        "description": """
            The headline results for a solved case: drag coefficient and its error bar, the \
            pressure/friction split, drag by airframe region, trust grade, and the top \
            findings. Start here — it is compact enough to read in full, and it tells you \
            which of the detail tools is worth calling.
            """,
        "inputSchema": schema([
            "case_dir": caseDirProp,
            "patch": described(sString, "Body patch name. Defaults to the first wall patch."),
            "time": described(sString, "Time directory, or 'latest'. Default latest."),
            "speed": described(sNumber, "Override the freestream speed."),
            "altitude": described(sNumber, "Site altitude in m."),
            "alpha": described(sNumber, "Angle of attack the case was solved at, in degrees."),
            "body_diameter": described(sNumber,
                "Reference diameter in m. Defaults to the case's own forceCoeffs Aref."),
        ], required: ["case_dir"]),
    ],
    [
        "name": "airflow_findings",
        "description": """
            The ranked, actionable findings for a case: what is wrong or notable, the numbers \
            behind each claim, and what to change. Filter by minimum severity to cut noise.
            """,
        "inputSchema": schema([
            "case_dir": caseDirProp,
            "min_severity": described(["type": "string",
                                       "enum": ["critical", "warning", "note", "good"]],
                "Only findings at least this severe. Default note."),
            "region": described(sString, "Restrict to one region: nose, body, fins, base, interior."),
        ], required: ["case_dir"]),
    ],
    [
        "name": "airflow_region",
        "description": """
            Everything measured about one part of the airframe: drag split into pressure and \
            friction, wall shear statistics, Cp range, convective film coefficient, separated \
            area, and the hotspots that fall on it. Use after airflow_summary points at a \
            region worth investigating.
            """,
        "inputSchema": schema([
            "case_dir": caseDirProp,
            "region": described(["type": "string",
                                 "enum": ["nose", "body", "fins", "base", "interior"]],
                "Which region."),
        ], required: ["case_dir", "region"]),
    ],
    [
        "name": "airflow_hotspots",
        "description": """
            Ranked, spatially separated extremes on the body surface, with 3D positions and \
            axial stations. friction = highest wall shear, suction = most negative Cp (where \
            the skin is pulled outward and joints peel), thermal = best convective cooling.
            """,
        "inputSchema": schema([
            "case_dir": caseDirProp,
            "kind": described(["type": "string",
                               "enum": ["friction", "suction", "thermal", "all"]],
                "Which quantity. Default all."),
            "limit": described(sNumber, "How many to return. Default 5."),
        ], required: ["case_dir"]),
    ],
    [
        "name": "airflow_trust",
        "description": """
            Whether the numbers can be believed. Returns the A-D grade, the drag error bar, \
            and every individual check with its measured value: force convergence, Mach \
            validity, stagnation-Cp sanity, wall y+ resolution, geometry closure, and \
            agreement between Airflow's own force integration and OpenFOAM's. Call this \
            before quoting any absolute number.
            """,
        "inputSchema": schema(["case_dir": caseDirProp], required: ["case_dir"]),
    ],
    [
        "name": "airflow_full_report",
        "description": """
            The complete analysis document as JSON — every field, every region, every \
            hotspot. Large. Prefer airflow_summary, airflow_region and airflow_findings \
            unless you specifically need a field none of those expose.
            """,
        "inputSchema": schema([
            "case_dir": caseDirProp,
            "write_to": described(sString,
                "Optional path to write the JSON to instead of returning it inline."),
        ], required: ["case_dir"]),
    ],
    [
        "name": "airflow_report_html",
        "description": "Render the analysis as a self-contained HTML report and write it to disk.",
        "inputSchema": schema([
            "case_dir": caseDirProp,
            "output_path": described(sString, "Where to write the .html file."),
        ], required: ["case_dir"]),
    ],
    [
        "name": "airflow_preflight",
        "description": """
            Verify a rocket design against the failure modes CFD cannot see: recovery harness \
            continuity, ejection pressure integrity (whether the nose joint can actually \
            build and release pressure), wadding, propellant moisture and launch weather, \
            stability margin, fin flutter, rail exit velocity, descent rate and range \
            clearance. Also estimates the flight: thrust-to-weight, apogee, optimal ejection \
            delay. Returns go / hold / no-go with a reason for every finding. Pass case_dir \
            too to cross-check the assumed drag against a real solve.
            """,
        "inputSchema": schema([
            "spec": described(["type": "object"],
                "The rocket spec object. Call airflow_spec_template for its shape."),
            "spec_path": described(sString, "Path to a spec JSON file, instead of an inline spec."),
            "case_dir": described(sString,
                "Solved case to cross-check against. Optional but makes the checks sharper."),
        ]),
    ],
    [
        "name": "airflow_spec_template",
        "description": """
            A filled-in example rocket spec with every field set to a sane value. Use it as \
            the starting point for airflow_preflight rather than guessing field names. The \
            enum fields matter most: noseRetention and noseAnchor decide whether recovery \
            works at all.
            """,
        "inputSchema": schema([:]),
    ],
    [
        "name": "airflow_list_cases",
        "description": "Find OpenFOAM cases under a directory and report which are solved.",
        "inputSchema": schema([
            "root": described(sString, "Directory to search. Default ~/rocket-cfd."),
        ]),
    ],
]

// MARK: - tool implementations

func report(_ p: [String: Any]) throws -> AirflowReport {
    guard let dir = str(p, "case_dir") else {
        throw AirflowError.internalFailure("case_dir is required")
    }
    return try cache.report(caseDir: dir, patch: str(p, "patch"), time: str(p, "time"),
                            speed: num(p, "speed"), altitude: num(p, "altitude") ?? 0,
                            alpha: num(p, "alpha") ?? 0, diameter: num(p, "body_diameter"))
}

func buildSetup(_ p: [String: Any]) throws -> CaseSetup {
    guard let stl = str(p, "stl_path") else {
        throw AirflowError.internalFailure("stl_path is required")
    }
    return try CaseBuilder.build(
        stl: stl, caseDir: str(p, "case_dir") ?? defaultCaseDir(for: stl),
        speed: num(p, "speed") ?? 50,
        altitude: num(p, "altitude") ?? 0,
        angleOfAttackDeg: num(p, "alpha") ?? 0,
        fidelity: MeshFidelity(rawValue: (p["fidelity"] as? String) ?? "standard") ?? .standard,
        processors: Int(num(p, "processors")
                        ?? Double(ProcessInfo.processInfo.activeProcessorCount - 2)),
        unitScale: num(p, "unit_scale"))
}

func callTool(_ name: String, _ p: [String: Any]) throws -> Any {
    switch name {

    case "airflow_check_geometry":
        guard let path = str(p, "stl_path") else {
            throw AirflowError.internalFailure("stl_path is required")
        }
        return try encodeToAny(try STLReader.diagnose(path: path,
                                                     unitScale: num(p, "unit_scale")))

    case "airflow_setup_case":
        return try encodeToAny(try buildSetup(p))

    case "airflow_solve":
        let setup = try buildSetup(p)
        if !setup.diagnosis.isWatertight && !boolean(p, "force") {
            return ["error": "The geometry is not closed, so the mesher will mesh the inside of "
                    + "the airframe and the drag number will be wrong while still looking "
                    + "plausible. Fix the STL, or pass force: true to solve anyway — either "
                    + "way the analysis measures how much of the wetted area ended up interior.",
                    "geometry": try encodeToAny(setup.diagnosis)]
        }

        let id = jobs.create(caseDir: setup.caseDir)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let r = try Solver.run(setup, progress: { stage, frac in
                    jobs.update(id) { $0.stage = stage; $0.progress = frac }
                }, logLine: { line in
                    jobs.update(id) {
                        $0.lastLines.append(line)
                        if $0.lastLines.count > 30 { $0.lastLines.removeFirst() }
                    }
                })
                jobs.update(id) {
                    $0.state = r.succeeded ? "done" : "failed"
                    $0.progress = r.succeeded ? 1 : $0.progress
                    $0.stage = r.succeeded ? "complete" : "failed"
                    $0.message = r.message
                    $0.finishedAt = Date()
                }
            } catch {
                jobs.update(id) {
                    $0.state = "failed"; $0.stage = "failed"
                    $0.message = error.localizedDescription; $0.finishedAt = Date()
                }
            }
        }
        return ["job_id": id, "case_dir": setup.caseDir,
                "estimated_cells": setup.estimatedCells,
                "fidelity": setup.fidelity.rawValue,
                "processors": setup.processors,
                "note": "Solve started. Poll airflow_job with this job_id. When it reports "
                      + "done, call airflow_summary on the case_dir."]

    case "airflow_job":
        if let id = p["job_id"] as? String {
            guard let j = jobs.get(id) else { throw AirflowError.internalFailure("no job \(id)") }
            return jobDict(j)
        }
        return ["jobs": jobs.all().sorted { $0.id < $1.id }.map(jobDict)]

    case "airflow_summary":
        return try encodeToAny(ReportSummary(try report(p)))

    case "airflow_findings":
        let r = try report(p)
        let floor = Severity(rawValue: (p["min_severity"] as? String) ?? "note") ?? .note
        var f = r.findings.filter { $0.severity <= floor }
        if let region = p["region"] as? String { f = f.filter { $0.region == region } }
        return ["caseName": r.caseInfo.name, "count": f.count, "findings": try encodeToAny(f)]

    case "airflow_region":
        let r = try report(p)
        guard let region = p["region"] as? String else {
            throw AirflowError.internalFailure("region is required")
        }
        guard let d = RegionDetail(r, region: region) else {
            return ["error": "No region '\(region)' in this case.",
                    "available": r.forces.byRegion.map(\.region)]
        }
        return try encodeToAny(d)

    case "airflow_hotspots":
        let r = try report(p)
        let limit = Int(num(p, "limit") ?? 5)
        let kind = (p["kind"] as? String) ?? "all"
        var result: [String: Any] = [:]
        if kind == "friction" || kind == "all" {
            result["friction"] = try encodeToAny(Array(r.friction.hotspots.prefix(limit)))
        }
        if kind == "suction" || kind == "all" {
            result["suction"] = try encodeToAny(Array(r.pressure.suctionPeaks.prefix(limit)))
            if let s = r.pressure.stagnation { result["stagnation"] = try encodeToAny(s) }
        }
        if kind == "thermal" || kind == "all" {
            result["thermal"] = try encodeToAny(Array(r.thermal.hotspots.prefix(limit)))
        }
        return result

    case "airflow_trust":
        return try encodeToAny(try report(p).trust)

    case "airflow_full_report":
        let r = try report(p)
        if let path = str(p, "write_to") {
            try r.json().write(toFile: path, atomically: true, encoding: .utf8)
            return ["written_to": path, "schemaVersion": r.schemaVersion]
        }
        return try encodeToAny(r)

    case "airflow_report_html":
        let r = try report(p)
        let path = str(p, "output_path") ?? (r.caseInfo.path + "/airflow-report.html")
        try ReportHTML.render(r).write(toFile: path, atomically: true, encoding: .utf8)
        return ["written_to": path]

    case "airflow_preflight":
        var spec: RocketSpec
        if let inline = p["spec"] as? [String: Any] {
            let d = try JSONSerialization.data(withJSONObject: inline)
            spec = try JSONDecoder().decode(RocketSpec.self, from: d)
        } else if let path = str(p, "spec_path") {
            spec = try JSONDecoder().decode(RocketSpec.self,
                                            from: Data(contentsOf: URL(fileURLWithPath: path)))
        } else {
            throw AirflowError.internalFailure("either spec or spec_path is required")
        }
        var cfd: AirflowReport? = nil
        if let dir = str(p, "case_dir") {
            cfd = try? cache.report(caseDir: dir, patch: nil, time: nil, speed: nil,
                                    altitude: 0, alpha: 0, diameter: nil)
        }
        return try encodeToAny(Preflight.check(spec, cfd: cfd))

    case "airflow_spec_template":
        return try encodeToAny(RocketSpec.template)

    case "airflow_list_cases":
        let root = str(p, "root") ?? (NSHomeDirectory() + "/rocket-cfd")
        let fm = FileManager.default
        var found: [[String: Any]] = []
        for item in ((try? fm.contentsOfDirectory(atPath: root)) ?? []).sorted() {
            let dir = root + "/" + item
            guard fm.fileExists(atPath: dir + "/system/controlDict") else { continue }
            let times = Pipeline.solvedTimes(caseDir: dir)
            found.append([
                "name": item, "path": dir,
                "meshed": fm.fileExists(atPath: dir + "/constant/polyMesh/owner"),
                "solved": !times.filter { (Double($0) ?? 0) > 0 }.isEmpty,
                "times": times,
                "latestTime": times.last ?? "none",
            ])
        }
        return ["root": root, "count": found.count, "cases": found]

    default:
        throw AirflowError.internalFailure("unknown tool '\(name)'")
    }
}

func jobDict(_ j: JobRegistry.Job) -> [String: Any] {
    var d: [String: Any] = [
        "job_id": j.id, "case_dir": j.caseDir, "state": j.state, "stage": j.stage,
        "progress_percent": Int(j.progress * 100),
        "elapsed_seconds": Int((j.finishedAt ?? Date()).timeIntervalSince(j.startedAt)),
    ]
    if !j.message.isEmpty { d["message"] = j.message }
    if j.state == "running" && !j.lastLines.isEmpty {
        d["recent_output"] = j.lastLines.suffix(6).joined(separator: "\n")
    }
    if j.state == "done" { d["next"] = "Call airflow_summary with case_dir '\(j.caseDir)'." }
    return d
}

func defaultCaseDir(for stl: String) -> String {
    let base = ((stl as NSString).lastPathComponent as NSString)
        .deletingPathExtension.lowercased()
    return NSHomeDirectory() + "/rocket-cfd/" + base
}

// MARK: - JSON-RPC loop

func send(_ obj: [String: Any]) {
    guard let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
    out.write(d)
    out.write(Data("\n".utf8))
}

func respond(id: Any?, result: Any) {
    var m: [String: Any] = ["jsonrpc": "2.0", "result": result]
    if let id { m["id"] = id }
    send(m)
}

func respondError(id: Any?, code: Int, _ message: String) {
    var m: [String: Any] = ["jsonrpc": "2.0", "error": ["code": code, "message": message]]
    if let id { m["id"] = id }
    send(m)
}

log("airflow-mcp ready. OpenFOAM: \(OpenFOAM.findBashrc() ?? "NOT FOUND")")

while let line = readLine(strippingNewline: true) {
    guard !line.isEmpty,
          let data = line.data(using: .utf8),
          let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { continue }

    let id = msg["id"]
    let method = msg["method"] as? String ?? ""
    let params = msg["params"] as? [String: Any] ?? [:]

    switch method {
    case "initialize":
        respond(id: id, result: [
            "protocolVersion": "2024-11-05",
            "capabilities": ["tools": [:] as [String: Any]],
            "serverInfo": ["name": "airflow", "version": airflowSchemaVersion],
            "instructions": """
                Airflow turns a rocket STL into structured aerodynamic findings via OpenFOAM.

                Normal order of work:
                  1. airflow_check_geometry on the STL. Fix anything critical first — an \
                unclosed or multi-shell export makes the mesher fill the inside of the \
                airframe, and the drag number comes out wrong while still looking plausible.
                  2. airflow_solve to start a background solve, then poll airflow_job.
                  3. airflow_summary for the headline numbers and the trust grade.
                  4. airflow_region, airflow_hotspots and airflow_findings for detail.
                  5. airflow_preflight to check the design against the failure modes CFD \
                cannot see: recovery harness, ejection pressure, propellant moisture, \
                stability, flutter, rail exit velocity.

                Always read the trust grade before quoting an absolute number. Grade A is \
                good to about 5%, B to 15%, C to 30%, D means shape-of-the-answer only. A \
                zero-angle-of-attack solve carries no centre-of-pressure information, so \
                solve at alpha 3-5 degrees if you need CP.
                """,
        ])

    case "notifications/initialized", "initialized":
        break   // a notification: no response expected

    case "tools/list":
        respond(id: id, result: ["tools": tools])

    case "tools/call":
        let name = params["name"] as? String ?? ""
        let args = params["arguments"] as? [String: Any] ?? [:]
        do {
            let value = try callTool(name, args)
            let pretty = try JSONSerialization.data(withJSONObject: value,
                                                    options: [.prettyPrinted, .sortedKeys])
            respond(id: id, result: [
                "content": [["type": "text", "text": String(decoding: pretty, as: UTF8.self)]],
                "isError": false,
            ])
        } catch {
            // Errors come back as tool content rather than protocol errors, so the
            // model can read the explanation and correct itself.
            respond(id: id, result: [
                "content": [["type": "text",
                             "text": "Airflow error: " + error.localizedDescription]],
                "isError": true,
            ])
        }

    case "ping":
        respond(id: id, result: [:] as [String: Any])

    case "resources/list":
        respond(id: id, result: ["resources": [] as [Any]])

    case "prompts/list":
        respond(id: id, result: ["prompts": [] as [Any]])

    default:
        if id != nil { respondError(id: id, code: -32601, "Method not found: \(method)") }
    }
}
