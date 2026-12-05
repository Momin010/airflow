import Foundation
#if canImport(simd)
import simd
#endif
import FoamKit

public enum Analyzer {

    /// OpenFOAM's `wallShearStress` function object writes
    /// `-(devRhoReff & n)` with `n` pointing out of the *domain*. The force the
    /// forces FO integrates is `Sf & devRhoReff`, which is therefore
    /// `-area * wallShearStress`. So the traction the fluid actually applies to
    /// the skin is the negative of the reported field.
    static let tractionSign = -1.0

    public static func analyze(_ w: WallDataset,
                               conditions c: FlowConditions,
                               caseDir: String,
                               caseName: String) -> AirflowReport {

        let n = w.faces.count
        let q = c.dynamicPressure
        let rho = c.atmosphere.density
        let U = c.speed
        let d = c.axis                       // aft
        let seg = w.seg

        // ---- per-face derived quantities -------------------------------------
        var area = [Double](repeating: 0, count: n)
        var normal = [SIMD3<Double>](repeating: .zero, count: n)
        var traction = [SIMD3<Double>](repeating: .zero, count: n)   // Pa, on the skin
        var tauMag = [Double](repeating: 0, count: n)
        var cp = [Double](repeating: 0, count: n)
        var cf = [Double](repeating: 0, count: n)

        for i in 0..<n {
            area[i] = Double(w.faces.area[i])
            normal[i] = SIMD3<Double>(Double(w.faces.normal[i].x),
                                      Double(w.faces.normal[i].y),
                                      Double(w.faces.normal[i].z))
            cp[i] = q > 0 ? w.pressure[i] / q : 0
            if w.hasShear {
                traction[i] = w.shear[i] * tractionSign
                tauMag[i] = simd_length(traction[i])
                cf[i] = q > 0 ? tauMag[i] / q : 0
            }
        }

        // ---- forces ----------------------------------------------------------
        // Pressure force on the body is -p*n̂*A with n̂ pointing into the fluid;
        // viscous force is the wall traction times area.
        var Fp = SIMD3<Double>.zero, Fv = SIMD3<Double>.zero
        var Mnose = SIMD3<Double>.zero
        let noseTip = seg.axisOrigin

        var regionDragP = [Region: Double](), regionDragV = [Region: Double]()
        var regionArea = [Region: Double](), regionFaces = [Region: Int]()

        for i in 0..<n {
            let dFp = -w.pressure[i] * normal[i] * area[i]
            let dFv = traction[i] * area[i]
            Fp += dFp; Fv += dFv

            let ci = SIMD3<Double>(Double(w.faces.centre[i].x),
                                   Double(w.faces.centre[i].y),
                                   Double(w.faces.centre[i].z))
            Mnose += simd_cross(ci - noseTip, dFp + dFv)

            let r = seg.region[i]
            regionDragP[r, default: 0] += simd_dot(dFp, d)
            regionDragV[r, default: 0] += simd_dot(dFv, d)
            regionArea[r, default: 0] += area[i]
            regionFaces[r, default: 0] += 1
        }

        let F = Fp + Fv
        let dragN = simd_dot(F, d)
        let refQA = q * c.referenceArea
        let cd = refQA > 0 ? dragN / refQA : 0

        // Lift/side: the two directions perpendicular to the flow. Pick a stable
        // basis rather than assuming the case's own liftDir.
        let up = abs(d.y) < 0.9 ? SIMD3<Double>(0, 1, 0) : SIMD3<Double>(1, 0, 0)
        let liftDir = simd_normalize(up - d * simd_dot(up, d))
        let sideDir = simd_cross(d, liftDir)
        let liftN = simd_dot(F, liftDir)
        let sideN = simd_dot(F, sideDir)
        let cl = refQA > 0 ? liftN / refQA : 0
        let cs = refQA > 0 ? sideN / refQA : 0

        let pressureDrag = regionDragP.values.reduce(0, +)
        let viscousDrag  = regionDragV.values.reduce(0, +)

        // Pitching moment about the case's centre of rotation, nondimensional.
        let cmPitch = refQA * c.referenceLength > 0
            ? simd_dot(Mnose, sideDir) / (refQA * c.referenceLength) : 0

        var byRegionForces: [RegionForces] = []
        for r in Region.allCases {
            guard let a = regionArea[r], a > 0 else { continue }
            let dp = regionDragP[r] ?? 0, dv = regionDragV[r] ?? 0
            byRegionForces.append(RegionForces(
                region: r.rawValue, label: r.label,
                faceCount: regionFaces[r] ?? 0, wettedArea: a,
                dragNewtons: dp + dv,
                dragCoefficient: refQA > 0 ? (dp + dv) / refQA : 0,
                pressureDragNewtons: dp, viscousDragNewtons: dv,
                shareOfTotalDrag: dragN != 0 ? (dp + dv) / dragN : 0))
        }
        byRegionForces.sort { $0.dragNewtons > $1.dragNewtons }

        let solverCd = readSolverCoefficient(caseDir: caseDir, column: 1)
        let solverCl = readSolverCoefficient(caseDir: caseDir, column: 4)
        let agreement: Double? = solverCd.map { abs(cd - $0) / max(abs($0), 1e-9) }

        let interiorDrag = (regionDragP[.interior] ?? 0) + (regionDragV[.interior] ?? 0)
        let forces = ForceSummary(
            dragCoefficient: cd, dragNewtons: dragN,
            dragCoefficientExternalOnly: refQA > 0 ? (dragN - interiorDrag) / refQA : 0,
            interiorDragContribution: refQA > 0 ? interiorDrag / refQA : 0,
            pressureDragShare: dragN != 0 ? pressureDrag / dragN : 0,
            viscousDragShare: dragN != 0 ? viscousDrag / dragN : 0,
            liftCoefficient: cl, sideCoefficient: cs,
            pitchingMomentCoefficient: cmPitch,
            momentReferencePoint: Vec3(noseTip.x, noseTip.y, noseTip.z),
            byRegion: byRegionForces,
            solverReportedCd: solverCd, solverReportedCl: solverCl,
            integrationAgreement: agreement)

        // ---- friction --------------------------------------------------------
        let friction = frictionSummary(w, tauMag: tauMag, cf: cf, area: area,
                                       regionArea: regionArea, q: q, U: U, d: d,
                                       traction: traction)

        // ---- pressure --------------------------------------------------------
        let pressureSummary = pressureAnalysis(w, cp: cp, area: area, d: d, normal: normal,
                                               regionArea: regionArea,
                                               baseDragShare: dragN != 0
                                                ? (regionDragP[.base] ?? 0) / dragN : nil)

        // ---- thermal ---------------------------------------------------------
        let thermal = thermalAnalysis(w, cf: cf, area: area, conditions: c,
                                      regionArea: regionArea)

        // ---- separation ------------------------------------------------------
        let separation = separationAnalysis(w, traction: traction, tauMag: tauMag,
                                           area: area, d: d, regionArea: regionArea)

        // ---- boundary layer --------------------------------------------------
        let bl = boundaryLayerAnalysis(w, area: area)

        // ---- stability -------------------------------------------------------
        let normalForce = F - d * simd_dot(F, d)
        let normalMag = simd_length(normalForce)
        let cn = refQA > 0 ? normalMag / refQA : 0
        var cpFromNose: Double? = nil
        if cn > 0.02 {
            // Moment of the normal force about the nose tip gives its line of action.
            let momentAboutNose = simd_length(Mnose - d * simd_dot(Mnose, d))
            cpFromNose = normalMag > 0 ? momentAboutNose / normalMag : nil
        }
        let stability = StabilitySummary(
            angleOfAttackDeg: c.angleOfAttackDeg,
            normalForceCoefficient: cn,
            centreOfPressureFromNoseM: cpFromNose,
            centreOfPressureCalibers: cpFromNose.map { $0 / max(2 * seg.bodyRadius, 1e-9) },
            note: cn > 0.02
                ? "Centre of pressure located from the integrated normal-force moment about the nose tip."
                : "Normal force is essentially zero, so this solve carries no centre-of-pressure information. "
                + "CP needs a solve at a non-zero angle of attack (2-6 deg is the useful range).")

        // ---- geometry --------------------------------------------------------
        let wetted = area.reduce(0, +)
        var areaFractions: [String: Double] = [:]
        for (r, a) in regionArea { areaFractions[r.rawValue] = wetted > 0 ? a / wetted : 0 }
        let geometry = GeometrySummary(
            lengthM: seg.length, maxDiameterM: 2 * seg.maxRadius,
            bodyDiameterM: 2 * seg.bodyRadius, noseLengthM: seg.noseLength,
            finSpanStartM: seg.finStart, finSpanEndM: seg.finEnd,
            finenessRatio: seg.finenessRatio, wettedAreaM2: wetted,
            frontalAreaM2: c.referenceArea, regionAreaFractions: areaFractions)

        // ---- trust -----------------------------------------------------------
        let trust = trustAssessment(w, conditions: c, caseDir: caseDir,
                                    bl: bl, agreement: agreement,
                                    cpMax: pressureSummary.cpMax,
                                    interiorFraction: areaFractions[Region.interior.rawValue] ?? 0)

        let info = CaseInfo(
            name: caseName, path: caseDir, time: w.time,
            cellCount: w.nCells, wallFaceCount: n, patch: w.patchName,
            solver: "simpleFoam / k-omega SST (incompressible RANS)",
            generatedAt: ISO8601DateFormatter().string(from: Date()))

        var report = AirflowReport(
            caseInfo: info, conditions: c,
            reynoldsNumber: c.reynolds(length: seg.length), mach: c.mach,
            geometry: geometry, forces: forces, friction: friction,
            pressure: pressureSummary, thermal: thermal, separation: separation,
            boundaryLayer: bl, stability: stability, trust: trust, findings: [])
        report.findings = Findings.derive(report)
        return report
    }

    // MARK: - friction

    private static func frictionSummary(_ w: WallDataset, tauMag: [Double], cf: [Double],
                                        area: [Double], regionArea: [Region: Double],
                                        q: Double, U: Double, d: SIMD3<Double>,
                                        traction: [SIMD3<Double>]) -> FrictionSummary {
        let n = w.faces.count
        guard w.hasShear else {
            return FrictionSummary(shearMeanPa: 0, shearMaxPa: 0, skinFrictionMean: 0,
                                   totalFrictionPowerWatts: 0, byRegion: [], hotspots: [])
        }
        var areaWeighted = 0.0, totalArea = 0.0, maxTau = 0.0, cfW = 0.0, power = 0.0
        var perRegion = [Region: [Double]]()
        var regionPower = [Region: Double]()
        for i in 0..<n {
            areaWeighted += tauMag[i] * area[i]; totalArea += area[i]
            cfW += cf[i] * area[i]
            maxTau = max(maxTau, tauMag[i])
            // rate of freestream kinetic energy lost to this face's skin friction
            let p = simd_dot(traction[i], d) * area[i] * U
            power += p
            let r = w.seg.region[i]
            perRegion[r, default: []].append(tauMag[i])
            regionPower[r, default: 0] += p
        }

        var byRegion: [RegionFriction] = []
        for r in Region.allCases {
            guard let vals = perRegion[r], !vals.isEmpty, let a = regionArea[r], a > 0 else { continue }
            let s = vals.sorted()
            let mean = vals.reduce(0, +) / Double(vals.count)
            byRegion.append(RegionFriction(
                region: r.rawValue, label: r.label,
                shearMeanPa: mean,
                shearP95Pa: s[min(Int(Double(s.count) * 0.95), s.count - 1)],
                shearMaxPa: s[s.count - 1],
                skinFrictionMean: q > 0 ? mean / q : 0,
                frictionPowerWatts: regionPower[r] ?? 0))
        }
        byRegion.sort { $0.frictionPowerWatts > $1.frictionPowerWatts }

        let hot = topHotspots(w, values: tauMag, count: 8, unit: "Pa") { i, v in
            let pct = q > 0 ? v / q : 0
            return String(format: "Wall shear %.2f Pa (Cf %.4f) on the %@ at %.0f%% of body length",
                          v, pct, w.seg.region[i].label.lowercased(),
                          w.seg.station[i] / max(w.seg.length, 1e-9) * 100)
        }

        return FrictionSummary(
            shearMeanPa: totalArea > 0 ? areaWeighted / totalArea : 0,
            shearMaxPa: maxTau,
            skinFrictionMean: totalArea > 0 ? cfW / totalArea : 0,
            totalFrictionPowerWatts: power,
            byRegion: byRegion, hotspots: hot)
    }

    // MARK: - pressure

    private static func pressureAnalysis(_ w: WallDataset, cp: [Double], area: [Double],
                                         d: SIMD3<Double>, normal: [SIMD3<Double>],
                                         regionArea: [Region: Double],
                                         baseDragShare: Double?) -> PressureSummary {
        let n = w.faces.count
        var perRegion = [Region: (sum: Double, area: Double, lo: Double, hi: Double,
                                  pLo: Double, pHi: Double)]()
        var cpMin = Double.greatestFiniteMagnitude, cpMax = -Double.greatestFiniteMagnitude

        for i in 0..<n {
            cpMin = min(cpMin, cp[i]); cpMax = max(cpMax, cp[i])
            let r = w.seg.region[i]
            var e = perRegion[r] ?? (0, 0, .greatestFiniteMagnitude, -.greatestFiniteMagnitude,
                                     .greatestFiniteMagnitude, -.greatestFiniteMagnitude)
            e.sum += cp[i] * area[i]; e.area += area[i]
            e.lo = min(e.lo, cp[i]); e.hi = max(e.hi, cp[i])
            e.pLo = min(e.pLo, w.pressure[i]); e.pHi = max(e.pHi, w.pressure[i])
            perRegion[r] = e
        }

        var byRegion: [RegionPressure] = []
        for r in Region.allCases {
            guard let e = perRegion[r], e.area > 0 else { continue }
            byRegion.append(RegionPressure(region: r.rawValue, label: r.label,
                                           cpMean: e.sum / e.area, cpMin: e.lo, cpMax: e.hi,
                                           gaugePressureMinPa: e.pLo, gaugePressureMaxPa: e.pHi))
        }

        let stag = topHotspots(w, values: cp, count: 1, unit: "Cp") { i, v in
            String(format: "Stagnation region, Cp %.3f (%.0f Pa above ambient) at %.1f%% of body length",
                   v, w.pressure[i], w.seg.station[i] / max(w.seg.length, 1e-9) * 100)
        }.first

        // Suction peaks: most negative Cp, spatially separated so we do not
        // report the same corner eight times.
        let inverted = cp.map { -$0 }
        let suction = topHotspots(w, values: inverted, count: 6, unit: "Cp") { i, _ in
            String(format: "Suction peak Cp %.3f (%.0f Pa below ambient) on the %@ at %.0f%% of body length",
                   cp[i], -w.pressure[i], w.seg.region[i].label.lowercased(),
                   w.seg.station[i] / max(w.seg.length, 1e-9) * 100)
        }.map { h -> Hotspot in
            var h2 = h; h2.value = -h.value; return h2
        }

        var baseCp: Double? = nil
        if let e = perRegion[.base], e.area > 0 { baseCp = e.sum / e.area }

        return PressureSummary(cpMin: cpMin, cpMax: cpMax, stagnation: stag,
                               suctionPeaks: suction, baseCpMean: baseCp,
                               baseDragShare: baseDragShare, byRegion: byRegion)
    }

    // MARK: - thermal

    private static func thermalAnalysis(_ w: WallDataset, cf: [Double], area: [Double],
                                        conditions c: FlowConditions,
                                        regionArea: [Region: Double]) -> ThermalSummary {
        let Pr = Atmosphere.prandtl
        let cpAir = Atmosphere.cp
        let rho = c.atmosphere.density
        let U = c.speed
        // Chilton-Colburn analogy: St = (Cf/2) / Pr^(2/3), then h = St*rho*cp*U.
        let stFactor = 0.5 / pow(Pr, 2.0 / 3.0)
        let recoveryFactor = pow(Pr, 1.0 / 3.0)
        let dTstag = U * U / (2 * cpAir)
        let dTrecovery = recoveryFactor * dTstag

        var h = [Double](repeating: 0, count: w.faces.count)
        var hW = 0.0, aSum = 0.0, hMax = 0.0
        var perRegion = [Region: (sum: Double, area: Double)]()
        for i in 0..<w.faces.count {
            let st = cf[i] * stFactor
            h[i] = st * rho * cpAir * U
            hW += h[i] * area[i]; aSum += area[i]
            hMax = max(hMax, h[i])
            var e = perRegion[w.seg.region[i]] ?? (0, 0)
            e.sum += h[i] * area[i]; e.area += area[i]
            perRegion[w.seg.region[i]] = e
        }

        var byRegion: [RegionThermal] = []
        for r in Region.allCases {
            guard let e = perRegion[r], e.area > 0 else { continue }
            let hr = e.sum / e.area
            byRegion.append(RegionThermal(
                region: r.rawValue, label: r.label, filmCoefficient: hr,
                adiabaticWallRiseK: dTrecovery,
                note: hr > (aSum > 0 ? hW / aSum : 0) * 1.3
                    ? "Sheds heat faster than average — a good place to dump motor or electronics heat."
                    : "Average or poor convective cooling."))
        }
        byRegion.sort { $0.filmCoefficient > $1.filmCoefficient }

        let hotspots = topHotspots(w, values: h, count: 5, unit: "W/(m2.K)") { i, v in
            String(format: "Film coefficient %.0f W/(m2.K) on the %@ at %.0f%% of body length",
                   v, w.seg.region[i].label.lowercased(),
                   w.seg.station[i] / max(w.seg.length, 1e-9) * 100)
        }

        // The honest verdict. At Mach 0.15 aerodynamic heating is a rounding
        // error; the film coefficient still matters because it sets how fast the
        // airframe can shed heat coming from the motor.
        let verdict: String
        if dTrecovery < 5 {
            verdict = String(format:
                "Aerodynamic heating is negligible: the adiabatic wall temperature is only %.1f K above "
                + "ambient at %.0f m/s (Mach %.2f). No part of this airframe gets hot from the air. "
                + "The useful number here is the film coefficient — %.0f W/(m2.K) area-averaged — which "
                + "governs how fast the skin carries away heat from the motor casing and electronics. "
                + "Skin heating only becomes a real design driver above roughly Mach 0.8.",
                dTrecovery, U, c.mach, aSum > 0 ? hW / aSum : 0)
        } else if dTrecovery < 40 {
            verdict = String(format:
                "Mild aerodynamic heating: %.0f K adiabatic wall rise at Mach %.2f. Worth checking any "
                + "3D-printed PLA parts, which soften around 55-60 C, but not a structural concern.",
                dTrecovery, c.mach)
        } else {
            verdict = String(format:
                "Significant aerodynamic heating: %.0f K adiabatic wall rise at Mach %.2f. Nose-tip and "
                + "fin leading-edge material choice matters, and this incompressible solve is no longer "
                + "the right tool — rerun compressible with energy transport.",
                dTrecovery, c.mach)
        }

        return ThermalSummary(
            stagnationTemperatureRiseK: dTstag,
            recoveryTemperatureK: c.atmosphere.temperature + dTrecovery,
            filmCoefficientMean: aSum > 0 ? hW / aSum : 0,
            filmCoefficientMax: hMax, byRegion: byRegion,
            hotspots: hotspots, verdict: verdict)
    }

    // MARK: - separation

    private static func separationAnalysis(_ w: WallDataset, traction: [SIMD3<Double>],
                                           tauMag: [Double], area: [Double],
                                           d: SIMD3<Double>,
                                           regionArea: [Region: Double]) -> SeparationSummary {
        guard w.hasShear else {
            return SeparationSummary(separatedAreaFraction: 0, onsetStationFraction: nil,
                                     onsetStationMetres: nil, reattaches: false, byRegion: [:],
                                     detail: "No wallShearStress field, so separation cannot be located. "
                                     + "Run: simpleFoam -postProcess -func wallShearStress -latestTime")
        }
        let n = w.faces.count
        var sepArea = 0.0, totalArea = 0.0
        var perRegionSep = [Region: Double]()
        var sepStations: [Double] = []
        var attachedAftOfSeparation = 0.0

        // Reversed axial skin friction is the textbook separation signature.
        for i in 0..<n {
            totalArea += area[i]
            let axial = simd_dot(traction[i], d)
            let r = w.seg.region[i]
            if axial < 0 {
                sepArea += area[i]
                perRegionSep[r, default: 0] += area[i]
                if r != .base && r != .interior { sepStations.append(w.seg.station[i]) }
            }
        }

        var onset: Double? = nil
        if !sepStations.isEmpty {
            let s = sepStations.sorted()
            // 5th percentile, so one stray cell does not define the onset
            onset = s[min(Int(Double(s.count) * 0.05), s.count - 1)]
            if let o = onset {
                for i in 0..<n where w.seg.station[i] > o + w.seg.length * 0.05
                    && w.seg.region[i] == .body && simd_dot(traction[i], d) > 0 {
                    attachedAftOfSeparation += area[i]
                }
            }
        }

        var fractions: [String: Double] = [:]
        for (r, a) in perRegionSep {
            fractions[r.rawValue] = (regionArea[r] ?? 0) > 0 ? a / regionArea[r]! : 0
        }

        let frac = totalArea > 0 ? sepArea / totalArea : 0
        let detail: String
        if frac < 0.02 {
            detail = String(format: "Flow stays attached over %.1f%% of the wetted area. "
                            + "No separation worth chasing.", (1 - frac) * 100)
        } else if let o = onset {
            detail = String(format:
                "Reversed skin friction over %.1f%% of the wetted area, first appearing %.0f mm aft of the "
                + "nose tip (%.0f%% of body length). Separated flow there means the pressure recovery is "
                + "lost, which shows up directly as pressure drag.",
                frac * 100, o * 1000, o / max(w.seg.length, 1e-9) * 100)
        } else {
            detail = String(format: "Reversed skin friction over %.1f%% of the wetted area, confined to the "
                            + "base — that is the normal base wake, not a design fault.", frac * 100)
        }

        return SeparationSummary(
            separatedAreaFraction: frac,
            onsetStationFraction: onset.map { $0 / max(w.seg.length, 1e-9) },
            onsetStationMetres: onset,
            reattaches: attachedAftOfSeparation > 0,
            byRegion: fractions, detail: detail)
    }

    // MARK: - boundary layer

    private static func boundaryLayerAnalysis(_ w: WallDataset, area: [Double]) -> BoundaryLayerSummary {
        guard w.hasYPlus else {
            return BoundaryLayerSummary(yPlusMin: 0, yPlusMean: 0, yPlusMax: 0,
                                        fractionInBufferLayer: 0, fractionResolved: 0,
                                        fractionLogLayer: 0,
                                        verdict: "No yPlus field — mesh quality at the wall is unknown.")
        }
        var lo = Double.greatestFiniteMagnitude, hi = 0.0, sum = 0.0, aSum = 0.0
        var buffer = 0.0, resolved = 0.0, log = 0.0
        for i in 0..<w.faces.count {
            let y = w.yPlus[i], a = area[i]
            lo = min(lo, y); hi = max(hi, y)
            sum += y * a; aSum += a
            if y < 5 { resolved += a }
            else if y < 30 { buffer += a }
            else if y <= 300 { log += a }
        }
        let bufFrac = aSum > 0 ? buffer / aSum : 0
        let verdict: String
        if bufFrac > 0.5 {
            verdict = String(format:
                "%.0f%% of the wall sits in the buffer layer (5 < y+ < 30). This is the one place wall "
                + "functions are least reliable — they are built for y+ < 5 or y+ > 30, not between. "
                + "Skin-friction drag here carries the largest single error in the solve.", bufFrac * 100)
        } else if (aSum > 0 ? resolved / aSum : 0) > 0.7 {
            verdict = "Boundary layer is wall-resolved over most of the body (y+ < 5). Skin friction is trustworthy."
        } else {
            verdict = "Most of the wall sits in the log layer (y+ > 30), which is what wall functions are designed for."
        }
        return BoundaryLayerSummary(
            yPlusMin: lo == .greatestFiniteMagnitude ? 0 : lo,
            yPlusMean: aSum > 0 ? sum / aSum : 0, yPlusMax: hi,
            fractionInBufferLayer: bufFrac,
            fractionResolved: aSum > 0 ? resolved / aSum : 0,
            fractionLogLayer: aSum > 0 ? log / aSum : 0, verdict: verdict)
    }

    // MARK: - trust

    private static func trustAssessment(_ w: WallDataset, conditions c: FlowConditions,
                                        caseDir: String, bl: BoundaryLayerSummary,
                                        agreement: Double?, cpMax: Double,
                                        interiorFraction: Double) -> Trust {
        var checks: [TrustCheck] = []

        // 1. Did the forces stop moving?
        let conv = forceConvergence(caseDir: caseDir)
        if let conv {
            checks.append(TrustCheck(
                id: "force_convergence", passed: conv < 0.01,
                severity: conv < 0.01 ? .good : (conv < 0.05 ? .warning : .critical),
                detail: String(format: "Drag coefficient varied %.2f%% over the last quarter of the run.",
                               conv * 100), value: conv))
        } else {
            checks.append(TrustCheck(id: "force_convergence", passed: false, severity: .warning,
                                     detail: "No forceCoeffs history found, so convergence is unverified.",
                                     value: nil))
        }

        // 2. Compressibility
        checks.append(TrustCheck(
            id: "incompressible_valid", passed: c.mach < 0.3,
            severity: c.mach < 0.3 ? .good : .critical,
            detail: String(format: "Mach %.3f. Incompressible flow is valid below about 0.3.", c.mach),
            value: c.mach))

        // 3. Stagnation pressure sanity — Cp at the nose tip must land near 1.0
        //    or the pressure reference is wrong and every Cp is offset.
        checks.append(TrustCheck(
            id: "stagnation_cp", passed: abs(cpMax - 1.0) < 0.15,
            severity: abs(cpMax - 1.0) < 0.15 ? .good : .warning,
            detail: String(format: "Peak Cp is %.3f; theory says 1.000 at the stagnation point.", cpMax),
            value: cpMax))

        // 4. Wall treatment
        checks.append(TrustCheck(
            id: "wall_resolution", passed: bl.fractionInBufferLayer < 0.3,
            severity: bl.fractionInBufferLayer < 0.3 ? .good : .warning,
            detail: bl.verdict, value: bl.fractionInBufferLayer))

        // 5. Geometry watertightness, measured rather than assumed
        checks.append(TrustCheck(
            id: "geometry_closed", passed: interiorFraction < 0.02,
            severity: interiorFraction < 0.02 ? .good : (interiorFraction < 0.15 ? .warning : .critical),
            detail: String(format: "%.1f%% of the wetted area is interior surface, which only exists if the "
                           + "STL had open shells and the mesher got inside the airframe.",
                           interiorFraction * 100), value: interiorFraction))

        // 6. Our integration vs the solver's own
        if let a = agreement {
            checks.append(TrustCheck(
                id: "integration_agreement", passed: a < 0.02,
                severity: a < 0.02 ? .good : .warning,
                detail: String(format: "Airflow's force integration is within %.2f%% of OpenFOAM's own "
                               + "forceCoeffs output.", a * 100), value: a))
        }

        // 7. Enough wall faces to resolve anything
        let faces = Double(w.faces.count)
        checks.append(TrustCheck(
            id: "surface_resolution", passed: faces > 20_000,
            severity: faces > 20_000 ? .good : .warning,
            detail: "\(w.faces.count) faces on the body surface.", value: faces))

        // Grade: critical failures dominate, warnings cost a little each.
        let criticals = checks.filter { $0.severity == .critical }.count
        let warnings = checks.filter { $0.severity == .warning }.count
        var score = 1.0 - Double(criticals) * 0.3 - Double(warnings) * 0.1
        score = max(0, min(1, score))
        let grade = criticals > 0 ? (score < 0.5 ? "D" : "C") : (warnings == 0 ? "A" : (warnings <= 2 ? "B" : "C"))
        let uncertainty = [ "A": 0.05, "B": 0.15, "C": 0.30, "D": 0.50 ][grade] ?? 0.3

        let summary: String
        switch grade {
        case "A": summary = "Quotable. The solve passed every check; treat the drag number as good to about 5%."
        case "B": summary = "Solid for design comparison. Absolute drag is good to roughly 15%; trends between "
                          + "variants are better than that because the errors are shared."
        case "C": summary = "Use for ranking design changes, not for absolute numbers. Drag could be off by 30%."
        default:  summary = "Shape of the answer only. Fix the critical checks before drawing conclusions."
        }

        return Trust(grade: grade, score: score, dragUncertainty: uncertainty,
                     checks: checks.sorted { $0.severity < $1.severity }, summary: summary)
    }

    // MARK: - helpers

    /// Ranked, spatially separated extremes of a per-face quantity.
    private static func topHotspots(_ w: WallDataset, values: [Double], count: Int,
                                    unit: String,
                                    describe: (Int, Double) -> String) -> [Hotspot] {
        let n = min(values.count, w.faces.count)
        guard n > 0 else { return [] }
        let order = (0..<n).sorted { values[$0] > values[$1] }
        let minSep = w.seg.length * 0.04
        var picked: [Int] = []
        for i in order {
            let c = w.faces.centre[i]
            let far = picked.allSatisfy { j in
                simd_distance(SIMD3<Double>(Double(c.x), Double(c.y), Double(c.z)),
                              SIMD3<Double>(Double(w.faces.centre[j].x),
                                            Double(w.faces.centre[j].y),
                                            Double(w.faces.centre[j].z))) > minSep
            }
            if far { picked.append(i) }
            if picked.count >= count { break }
        }
        return picked.enumerated().map { (k, i) in
            let c = w.faces.centre[i]
            return Hotspot(rank: k + 1, region: w.seg.region[i].rawValue,
                           position: Vec3(Double(c.x), Double(c.y), Double(c.z)),
                           stationFraction: w.seg.station[i] / max(w.seg.length, 1e-9),
                           stationMetres: w.seg.station[i],
                           value: values[i], unit: unit, detail: describe(i, values[i]))
        }
    }

    /// Last value of a column in postProcessing/forceCoeffs/*/coefficient.dat.
    private static func readSolverCoefficient(caseDir: String, column: Int) -> Double? {
        guard let rows = coefficientRows(caseDir: caseDir), let last = rows.last,
              column < last.count else { return nil }
        return last[column]
    }

    private static func coefficientRows(caseDir: String) -> [[Double]]? {
        let fm = FileManager.default
        let root = caseDir + "/postProcessing/forceCoeffs"
        guard let subs = try? fm.contentsOfDirectory(atPath: root) else { return nil }
        // Latest restart wins.
        let dirs = subs.compactMap { Double($0) != nil ? $0 : nil }.sorted {
            (Double($0) ?? 0) < (Double($1) ?? 0)
        }
        guard let last = dirs.last,
              let text = try? String(contentsOfFile: root + "/" + last + "/coefficient.dat",
                                     encoding: .utf8) else { return nil }
        var rows: [[Double]] = []
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { Double($0) }
            if f.count > 4 { rows.append(f) }
        }
        return rows.isEmpty ? nil : rows
    }

    /// Peak-to-peak drift of Cd across the final quarter of the run, as a fraction.
    private static func forceConvergence(caseDir: String) -> Double? {
        guard let rows = coefficientRows(caseDir: caseDir), rows.count > 20 else { return nil }
        let tail = rows.suffix(rows.count / 4).map { $0[1] }
        guard let lo = tail.min(), let hi = tail.max() else { return nil }
        let mean = tail.reduce(0, +) / Double(tail.count)
        return abs(mean) > 1e-9 ? (hi - lo) / abs(mean) : nil
    }
}
