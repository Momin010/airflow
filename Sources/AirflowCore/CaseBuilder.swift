import Foundation
#if canImport(simd)
import simd
#endif

/// How much CPU to spend. Each step up roughly quadruples the cell count.
public enum MeshFidelity: String, Codable, Sendable, CaseIterable {
    case quick      // minutes — sanity check the setup
    case standard   // ~15-30 min on 12 cores — the useful default
    case fine       // an hour or more — for a number you intend to quote

    var surfaceLevels: (Int, Int) {
        switch self {
        case .quick:    return (2, 3)
        case .standard: return (4, 5)
        case .fine:     return (5, 6)
        }
    }
    var baseCellsPerBodyDiameter: Double {
        switch self {
        case .quick: return 1.0
        case .standard: return 1.7
        case .fine: return 2.4
        }
    }
    var nearLevels: Int { self == .quick ? 2 : 3 }
    var wakeLevels: Int { self == .quick ? 1 : 2 }
    var boundaryLayers: Int {
        switch self {
        case .quick: return 3
        case .standard: return 5
        case .fine: return 8
        }
    }
    var iterations: Int {
        switch self {
        case .quick: return 400
        case .standard: return 1200
        case .fine: return 2500
        }
    }
    var maxCells: Int {
        switch self {
        case .quick: return 1_500_000
        case .standard: return 8_000_000
        case .fine: return 20_000_000
        }
    }
}

public struct CaseSetup: Codable, Sendable {
    public var caseName: String
    public var caseDir: String
    public var stlPath: String
    public var speed: Double
    public var altitude: Double
    public var angleOfAttackDeg: Double
    public var fidelity: MeshFidelity
    public var processors: Int
    public var diagnosis: STLDiagnosis
    /// Domain extents in the canonical frame, metres.
    public var domainHalfWidth: Double
    public var domainUpstream: Double
    public var domainDownstream: Double
    public var baseCellSize: Double
    public var estimatedCells: Int
}

public enum CaseBuilder {

    /// Build a complete, runnable OpenFOAM case from an STL.
    ///
    /// The geometry is normalised into the canonical frame first (metres, nose at
    /// +Z), so a single proven set of dictionaries covers every rocket rather than
    /// each one needing its own hand-written domain.
    public static func build(stl stlPath: String,
                             caseDir: String,
                             caseName: String? = nil,
                             speed: Double = 50,
                             altitude: Double = 0,
                             angleOfAttackDeg: Double = 0,
                             fidelity: MeshFidelity = .standard,
                             processors: Int = ProcessInfo.processInfo.activeProcessorCount - 2,
                             unitScale: Double? = nil) throws -> CaseSetup {

        let fm = FileManager.default
        let stl = (stlPath as NSString).expandingTildeInPath
        let dir = (caseDir as NSString).expandingTildeInPath
        let name = caseName ?? ((stl as NSString).lastPathComponent as NSString)
            .deletingPathExtension.lowercased()

        let g = try STLReader.read(path: stl)
        let d = try STLReader.diagnose(path: stl, unitScale: unitScale)

        // Geometry in the canonical frame: tail at z=0, nose at z=L.
        let L = d.lengthM
        let Dmax = d.maxDiameterM
        guard L > 0.01, L < 20 else {
            throw AirflowError.badGeometry(String(format:
                "normalised length is %.3f m, which is not a model rocket. Check the unit scale.", L))
        }

        // Domain: far enough that the farfield boundary does not push on the body.
        let halfWidth = max(4 * Dmax, 1.2 * L)
        let upstream = 2.2 * L          // ahead of the nose
        let downstream = 3.8 * L        // behind the tail, to contain the wake

        // Base cell size from the body diameter, then the surface refinement
        // levels take it down from there.
        let bodyDiameter = Dmax > 0 ? min(Dmax, L / 4) : L / 10
        var h = bodyDiameter / fidelity.baseCellsPerBodyDiameter
        var nx = 0, ny = 0, nz = 0
        // Shrink the base cell until the block mesh is a sane size.
        for _ in 0..<12 {
            nx = max(8, Int((2 * halfWidth / h).rounded()))
            ny = nx
            nz = max(8, Int(((upstream + downstream + L) / h).rounded()))
            if nx * ny * nz <= 600_000 { break }
            h *= 1.25
        }

        for sub in ["system", "constant/triSurface", "0.orig"] {
            try fm.createDirectory(atPath: dir + "/" + sub, withIntermediateDirectories: true)
        }

        try STLReader.writeNormalised(g, diagnosis: d,
                                      to: dir + "/constant/triSurface/\(name).stl")

        let atmo = Atmosphere(altitude: altitude)
        // Angle of attack tilts the inlet velocity rather than the rocket, which
        // avoids remeshing for a sweep.
        let a = angleOfAttackDeg * .pi / 180
        let U = SIMD3<Double>(0, speed * sin(a), -speed * cos(a))
        let refArea = Double.pi * bodyDiameter * bodyDiameter / 4

        let z0 = -downstream, z1 = L + upstream
        let w = halfWidth

        // --- system ---
        try write(dir + "/system/controlDict", controlDict(
            name: name, iterations: fidelity.iterations, speed: speed,
            density: atmo.density, refArea: refArea, refLength: bodyDiameter,
            cofR: L / 2))
        try write(dir + "/system/blockMeshDict", blockMeshDict(
            w: w, z0: z0, z1: z1, nx: nx, ny: ny, nz: nz))
        try write(dir + "/system/snappyHexMeshDict", snappyDict(
            name: name, L: L, D: Dmax, fidelity: fidelity, w: w, z1: z1))
        try write(dir + "/system/surfaceFeatureExtractDict", featureDict(name: name))
        try write(dir + "/system/meshQualityDict", meshQualityDict())
        try write(dir + "/system/fvSchemes", fvSchemes())
        try write(dir + "/system/fvSolution", fvSolution())
        try write(dir + "/system/decomposeParDict", decomposeDict(processors))

        // --- constant ---
        try write(dir + "/constant/transportProperties",
                  header("dictionary", "transportProperties")
                  + "\ntransportModel  Newtonian;\nnu              "
                  + String(format: "%.6e", atmo.kinematicViscosity) + ";\n")
        try write(dir + "/constant/turbulenceProperties",
                  header("dictionary", "turbulenceProperties")
                  + "\nsimulationType  RAS;\nRAS { model kOmegaSST; turbulence on; printCoeffs on; }\n")

        // --- initial fields ---
        // k and omega from a 1% turbulence intensity and a mixing length of a
        // tenth of the body diameter, which is the usual external-aero starting point.
        let k = 1.5 * pow(speed * 0.01, 2)
        let omega = pow(k, 0.5) / (0.09 * 0.1 * bodyDiameter)
        let nut = k / omega
        for (field, body) in [
            ("U", fieldU(U)),
            ("p", fieldP()),
            ("k", fieldScalar("k", "m2/s2", k, wall: "kqRWallFunction")),
            ("omega", fieldScalar("omega", "1/s", omega, wall: "omegaWallFunction")),
            ("nut", fieldScalar("nut", "m2/s", nut, wall: "nutkWallFunction")),
        ] { try write(dir + "/0.orig/" + field, body) }

        let estimated = min(fidelity.maxCells,
                            Int(Double(nx * ny * nz) * 1.0
                                + Double(d.triangleCount) * pow(2, Double(fidelity.surfaceLevels.1)) * 0.5))

        return CaseSetup(caseName: name, caseDir: dir, stlPath: stl, speed: speed,
                         altitude: altitude, angleOfAttackDeg: angleOfAttackDeg,
                         fidelity: fidelity, processors: max(1, processors), diagnosis: d,
                         domainHalfWidth: w, domainUpstream: upstream,
                         domainDownstream: downstream, baseCellSize: h,
                         estimatedCells: estimated)
    }

    // MARK: - dictionaries

    private static func write(_ path: String, _ text: String) throws {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private static func header(_ cls: String, _ object: String, location: String? = nil) -> String {
        var s = "FoamFile\n{\n    version 2.0;\n    format ascii;\n    class \(cls);\n"
        if let l = location { s += "    location \"\(l)\";\n" }
        s += "    object \(object);\n}\n"
        return s
    }

    private static func controlDict(name: String, iterations: Int, speed: Double,
                                   density: Double, refArea: Double, refLength: Double,
                                   cofR: Double) -> String {
        header("dictionary", "controlDict") + """

        application     simpleFoam;
        startFrom       startTime;
        startTime       0;
        stopAt          endTime;
        endTime         \(iterations);
        deltaT          1;
        writeControl    runTime;
        writeInterval   \(max(iterations / 4, 100));
        purgeWrite      2;
        writeFormat     binary;
        writePrecision  8;
        writeCompression off;
        timeFormat      general;
        timePrecision   6;
        runTimeModifiable true;

        functions
        {
            forceCoeffs
            {
                type            forceCoeffs;
                libs            ("libforces.so");
                patches         (\(name));
                rho             rhoInf;
                rhoInf          \(fmt(density));
                liftDir         (0 1 0);
                dragDir         (0 0 -1);
                pitchAxis       (1 0 0);
                CofR            (0 0 \(fmt(cofR)));
                magUInf         \(fmt(speed));
                lRef            \(fmt(refLength));
                Aref            \(fmt(refArea));
                writeControl    timeStep;
                writeInterval   1;
            }
            residuals
            {
                type            solverInfo;
                libs            ("libutilityFunctionObjects.so");
                fields          (U p k omega);
                writeControl    timeStep;
            }
            yPlus
            {
                type            yPlus;
                libs            ("libfieldFunctionObjects.so");
                writeControl    writeTime;
            }
            wallShearStress
            {
                type            wallShearStress;
                libs            ("libfieldFunctionObjects.so");
                patches         (\(name));
                writeControl    writeTime;
            }
        }

        """
    }

    private static func blockMeshDict(w: Double, z0: Double, z1: Double,
                                     nx: Int, ny: Int, nz: Int) -> String {
        let n = fmt(-w), p = fmt(w)
        return header("dictionary", "blockMeshDict") + """

        scale 1;

        vertices
        (
            (\(n) \(n) \(fmt(z0))) (\(p) \(n) \(fmt(z0))) (\(p) \(p) \(fmt(z0))) (\(n) \(p) \(fmt(z0)))
            (\(n) \(n) \(fmt(z1))) (\(p) \(n) \(fmt(z1))) (\(p) \(p) \(fmt(z1))) (\(n) \(p) \(fmt(z1)))
        );

        blocks ( hex (0 1 2 3 4 5 6 7) (\(nx) \(ny) \(nz)) simpleGrading (1 1 1) );

        edges ();

        boundary
        (
            inlet    { type patch; faces ((4 5 6 7)); }
            outlet   { type patch; faces ((0 3 2 1)); }
            farfield { type patch; faces ((0 1 5 4) (2 3 7 6) (1 2 6 5) (3 0 4 7)); }
        );

        mergePatchPairs ();

        """
    }

    private static func snappyDict(name: String, L: Double, D: Double,
                                  fidelity: MeshFidelity, w: Double, z1: Double) -> String {
        let lv = fidelity.surfaceLevels
        // Refinement boxes sized off the body, in the canonical frame.
        let nearR = max(D * 1.4, L * 0.06)
        let wakeR = max(D * 2.6, L * 0.12)
        return header("dictionary", "snappyHexMeshDict") + """

        castellatedMesh true;
        snap            true;
        addLayers       true;

        geometry
        {
            \(name).stl { type triSurfaceMesh; name \(name); }

            refineNear
            {
                type searchableBox;
                min (\(fmt(-nearR)) \(fmt(-nearR)) \(fmt(-L * 0.55)));
                max (\(fmt(nearR)) \(fmt(nearR)) \(fmt(L * 1.08)));
            }
            refineWake
            {
                type searchableBox;
                min (\(fmt(-wakeR)) \(fmt(-wakeR)) \(fmt(-L * 2.0)));
                max (\(fmt(wakeR)) \(fmt(wakeR)) \(fmt(L * 1.15)));
            }
        }

        castellatedMeshControls
        {
            maxLocalCells       \(fidelity.maxCells / 4);
            maxGlobalCells      \(fidelity.maxCells);
            minRefinementCells  10;
            maxLoadUnbalance    0.10;
            nCellsBetweenLevels 3;

            features ( { file "\(name).eMesh"; level \(lv.1); } );

            refinementSurfaces
            {
                \(name) { level (\(lv.0) \(lv.1)); patchInfo { type wall; } }
            }

            resolveFeatureAngle 30;

            refinementRegions
            {
                refineNear { mode inside; levels ((1e15 \(fidelity.nearLevels))); }
                refineWake { mode inside; levels ((1e15 \(fidelity.wakeLevels))); }
            }

            // A point in the freestream, deliberately in a corner well clear of
            // the body so it can never land inside the airframe.
            locationInMesh (\(fmt(w * 0.75)) \(fmt(w * 0.75)) \(fmt(z1 * 0.8)));
            allowFreeStandingZoneFaces true;
        }

        snapControls
        {
            nSmoothPatch    3;
            tolerance       2.0;
            nSolveIter      50;
            nRelaxIter      5;
            nFeatureSnapIter 15;
            implicitFeatureSnap false;
            explicitFeatureSnap true;
            multiRegionFeatureSnap false;
        }

        addLayersControls
        {
            relativeSizes    true;
            layers { \(name) { nSurfaceLayers \(fidelity.boundaryLayers); } }
            expansionRatio      1.2;
            finalLayerThickness 0.5;
            minThickness        0.05;
            nGrow               0;
            featureAngle        130;
            nRelaxIter          5;
            nSmoothSurfaceNormals 1;
            nSmoothNormals      3;
            nSmoothThickness    10;
            maxFaceThicknessRatio 0.5;
            maxThicknessToMedialRatio 0.3;
            minMedialAxisAngle  90;
            nBufferCellsNoExtrude 0;
            nLayerIter          50;
            nRelaxedIter        20;
        }

        meshQualityControls
        {
            #include "meshQualityDict"
        }

        mergeTolerance 1e-6;

        """
    }

    private static func featureDict(name: String) -> String {
        header("dictionary", "surfaceFeatureExtractDict") + """

        \(name).stl
        {
            extractionMethod    extractFromSurface;
            extractFromSurfaceCoeffs { includedAngle 150; }
            subsetFeatures { nonManifoldEdges no; openEdges yes; }
            writeObj no;
        }

        """
    }

    private static func meshQualityDict() -> String {
        header("dictionary", "meshQualityDict") + """

        maxNonOrtho         65;
        maxBoundarySkewness 20;
        maxInternalSkewness 4;
        maxConcave          80;
        minVol              1e-13;
        minTetQuality       1e-15;
        minArea             -1;
        minTwist            0.02;
        minDeterminant      0.001;
        minFaceWeight       0.02;
        minVolRatio         0.01;
        minTriangleTwist    -1;
        nSmoothScale        4;
        errorReduction      0.75;
        relaxed { maxNonOrtho 75; }

        """
    }

    private static func fvSchemes() -> String {
        header("dictionary", "fvSchemes") + """

        ddtSchemes      { default steadyState; }
        gradSchemes     { default Gauss linear; limited cellLimited Gauss linear 1; }
        divSchemes
        {
            default         none;
            div(phi,U)      bounded Gauss linearUpwind limited;
            div(phi,k)      bounded Gauss limitedLinear 1;
            div(phi,omega)  bounded Gauss limitedLinear 1;
            div((nuEff*dev2(T(grad(U))))) Gauss linear;
            div(nonlinearStress) Gauss linear;
        }
        laplacianSchemes { default Gauss linear corrected; }
        interpolationSchemes { default linear; }
        snGradSchemes   { default corrected; }
        wallDist        { method meshWave; }

        """
    }

    private static func fvSolution() -> String {
        header("dictionary", "fvSolution") + """

        solvers
        {
            p     { solver GAMG; smoother GaussSeidel; tolerance 1e-7; relTol 0.01; }
            Phi   { solver GAMG; smoother DIC;         tolerance 1e-6; relTol 0.01; }
            "(U|k|omega)" { solver smoothSolver; smoother symGaussSeidel;
                            tolerance 1e-8; relTol 0.01; }
        }
        SIMPLE
        {
            nNonOrthogonalCorrectors 1;
            consistent      yes;
            residualControl { p 1e-4; U 1e-4; "(k|omega)" 1e-4; }
        }
        relaxationFactors { equations { U 0.9; ".*" 0.9; } }
        potentialFlow { nNonOrthogonalCorrectors 10; }

        """
    }

    private static func decomposeDict(_ n: Int) -> String {
        let procs = max(1, n)
        // Factor into an x*y*z split, weighted along the flow axis where the
        // domain is longest.
        var best = (1, 1, procs)
        for x in 1...procs where procs % x == 0 {
            let rem = procs / x
            for y in 1...rem where rem % y == 0 {
                let z = rem / y
                if x == y && z >= x && x * y * z == procs { best = (x, y, z) }
            }
        }
        return header("dictionary", "decomposeParDict") + """

        numberOfSubdomains \(procs);
        method             hierarchical;
        hierarchicalCoeffs { n (\(best.0) \(best.1) \(best.2)); delta 0.001; order xyz; }

        """
    }

    // MARK: - fields
    //
    // Every field carries a `procBoundary.*` entry. Without it a decomposed run
    // dies with "Cannot find patchField entry for procBoundary0to1" the moment
    // the fields are copied into the processor directories.

    private static let procEntry = "    \"procBoundary.*\" { type processor; value $internalField; }\n"

    private static func fieldU(_ U: SIMD3<Double>) -> String {
        let v = "(\(fmt(U.x)) \(fmt(U.y)) \(fmt(U.z)))"
        return header("volVectorField", "U", location: "0") + """

        dimensions      [0 1 -1 0 0 0 0];
        internalField   uniform \(v);

        boundaryField
        {
        \(procEntry)    inlet    { type fixedValue; value uniform \(v); }
            outlet   { type inletOutlet; inletValue uniform \(v); value uniform \(v); }
            farfield { type freestream; freestreamValue uniform \(v); }
            ".*"     { type noSlip; }
        }

        """
    }

    private static func fieldP() -> String {
        header("volScalarField", "p", location: "0") + """

        dimensions      [0 2 -2 0 0 0 0];
        internalField   uniform 0;

        boundaryField
        {
        \(procEntry)    inlet    { type zeroGradient; }
            outlet   { type fixedValue; value uniform 0; }
            farfield { type freestreamPressure; freestreamValue uniform 0; }
            ".*"     { type zeroGradient; }
        }

        """
    }

    private static func fieldScalar(_ name: String, _ dims: String, _ value: Double,
                                   wall: String) -> String {
        let d: String
        switch name {
        case "k":     d = "[0 2 -2 0 0 0 0]"
        case "omega": d = "[0 0 -1 0 0 0 0]"
        default:      d = "[0 2 -1 0 0 0 0]"
        }
        return header("volScalarField", name, location: "0") + """

        dimensions      \(d);
        internalField   uniform \(fmt(value));

        boundaryField
        {
        \(procEntry)    inlet    { type fixedValue; value uniform \(fmt(value)); }
            outlet   { type inletOutlet; inletValue uniform \(fmt(value));
                       value uniform \(fmt(value)); }
            farfield { type freestream; freestreamValue uniform \(fmt(value)); }
            ".*"     { type \(wall); value uniform \(fmt(value)); }
        }

        """
    }

    private static func fmt(_ v: Double) -> String {
        if v == 0 { return "0" }
        if abs(v) < 1e-4 || abs(v) >= 1e6 { return String(format: "%.6e", v) }
        return String(format: "%g", v)
    }
}
