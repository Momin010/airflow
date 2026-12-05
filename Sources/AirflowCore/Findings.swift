import Foundation

/// Turns the measured quantities into a ranked list of things worth acting on.
///
/// Every finding names the numbers it rests on, so a claim can be argued with.
/// Nothing here invents data: if a field is missing the finding is not emitted.
public enum Findings {

    public static func derive(_ r: AirflowReport) -> [Finding] {
        var out: [Finding] = []
        out += geometryFindings(r)
        out += dragFindings(r)
        out += frictionFindings(r)
        out += pressureFindings(r)
        out += separationFindings(r)
        out += thermalFindings(r)
        out += trustFindings(r)
        return out.sorted { $0.severity < $1.severity }
    }

    // MARK: - geometry

    private static func geometryFindings(_ r: AirflowReport) -> [Finding] {
        var out: [Finding] = []
        let g = r.geometry

        if let interior = g.regionAreaFractions[Region.interior.rawValue], interior > 0.02 {
            out.append(Finding(
                id: "geometry.not_watertight",
                severity: interior > 0.15 ? .critical : .warning,
                title: "Air is being meshed inside the airframe",
                detail: String(format:
                    "%.1f%% of the wetted area (%.0f of %d faces' worth) sits at a radius well inside the "
                    + "outer skin, behind the nose. Air should not be able to reach there. Either the STL "
                    + "has open edges, or — more often with a Fusion export — it contains several nested "
                    + "closed shells and the mesher treated the voids between them as fluid. Run the "
                    + "geometry check on the source STL to tell the two apart. Either way these interior "
                    + "faces contribute pressure and friction forces that no real rocket experiences.",
                    interior * 100, interior * Double(r.caseInfo.wallFaceCount), r.caseInfo.wallFaceCount)
                    + String(format: " Their net contribution is %+.4f to Cd: with them removed the external "
                             + "drag coefficient is %.4f rather than %.4f.",
                             r.forces.interiorDragContribution,
                             r.forces.dragCoefficientExternalOnly, r.forces.dragCoefficient),
                evidence: ["interiorAreaFraction": interior, "wettedAreaM2": g.wettedAreaM2,
                           "interiorDragContribution": r.forces.interiorDragContribution,
                           "cdExternalOnly": r.forces.dragCoefficientExternalOnly,
                           "cdAsSolved": r.forces.dragCoefficient],
                recommendation: "In Fusion, combine the parts into one body and export a single closed shell, "
                    + "or run the STL through a wrap/remesh before meshing. Until that is fixed, use the "
                    + "external-only Cd and treat it as a comparison between variants.",
                region: Region.interior.rawValue))
        }

        if g.finenessRatio < 8 && g.finenessRatio > 0 {
            out.append(Finding(
                id: "geometry.fineness_low",
                severity: .note,
                title: String(format: "Fineness ratio %.1f is on the stubby side", g.finenessRatio),
                detail: String(format:
                    "Length %.0f mm over body diameter %.0f mm gives a fineness ratio of %.1f. Below about "
                    + "8 the base wake is a large share of total drag, and the rocket is also more sensitive "
                    + "to angle of attack because there is less body to generate restoring force.",
                    g.lengthM * 1000, g.bodyDiameterM * 1000, g.finenessRatio),
                evidence: ["finenessRatio": g.finenessRatio, "lengthM": g.lengthM,
                           "bodyDiameterM": g.bodyDiameterM],
                recommendation: "If drag matters more than mass, a longer body tube for the same diameter is "
                    + "the cheapest improvement available. Ratios of 10-15 are the usual sweet spot for "
                    + "model rockets.",
                region: nil))
        }
        return out
    }

    // MARK: - drag

    private static func dragFindings(_ r: AirflowReport) -> [Finding] {
        var out: [Finding] = []
        let f = r.forces

        out.append(Finding(
            id: "drag.total",
            severity: .note,
            title: String(format: "Cd %.3f — %.1f N of drag at %.0f m/s",
                          f.dragCoefficient, f.dragNewtons, r.conditions.speed),
            detail: String(format:
                "Referenced to the %.1f cm2 body frontal area. %.0f%% of it is pressure drag (shape) and "
                + "%.0f%% is skin friction (surface area and finish). Trust grade %@: read this as "
                + "%.3f plus or minus %.0f%%.",
                r.conditions.referenceArea * 1e4, f.pressureDragShare * 100,
                f.viscousDragShare * 100, r.trust.grade,
                f.dragCoefficient, r.trust.dragUncertainty * 100),
            evidence: ["cd": f.dragCoefficient, "dragNewtons": f.dragNewtons,
                       "pressureDragShare": f.pressureDragShare,
                       "viscousDragShare": f.viscousDragShare],
            recommendation: f.pressureDragShare > 0.6
                ? "Pressure-dominated, so shape changes pay: a longer nose cone, a boat-tail, and thinner fin "
                  + "sections. Polishing the surface will do almost nothing."
                : "Friction-dominated, so surface finish and wetted area pay: sand and seal the body tube and "
                  + "fins. Reshaping the nose will do little.",
            region: nil))

        // Which part is costing the most, relative to how much surface it has.
        if let worst = f.byRegion.first(where: { $0.region != Region.interior.rawValue }),
           worst.shareOfTotalDrag > 0.15, r.geometry.wettedAreaM2 > 0 {
            let areaShare = worst.wettedArea / r.geometry.wettedAreaM2
            if worst.shareOfTotalDrag > areaShare * 1.4 {
                out.append(Finding(
                    id: "drag.disproportionate_region",
                    severity: .warning,
                    title: "\(worst.label): more drag than the surface area justifies",
                    detail: String(format:
                        "It is %.0f%% of the wetted area but %.0f%% of total drag (%.2f N of %.2f N). "
                        + "Of that, %.2f N is pressure and %.2f N is friction.",
                        areaShare * 100, worst.shareOfTotalDrag * 100,
                        worst.dragNewtons, f.dragNewtons,
                        worst.pressureDragNewtons, worst.viscousDragNewtons),
                    evidence: ["dragShare": worst.shareOfTotalDrag, "areaShare": areaShare,
                               "dragNewtons": worst.dragNewtons,
                               "pressureDragNewtons": worst.pressureDragNewtons,
                               "viscousDragNewtons": worst.viscousDragNewtons],
                    recommendation: worst.pressureDragNewtons > worst.viscousDragNewtons
                        ? "Pressure driven — this part's shape is the problem, not its finish. Reprofile it."
                        : "Friction driven — smooth and seal this part before touching its shape.",
                    region: worst.region))
            }
        }

        if let base = f.byRegion.first(where: { $0.region == Region.base.rawValue }),
           base.shareOfTotalDrag > 0.25 {
            out.append(Finding(
                id: "drag.base_dominant",
                severity: .warning,
                title: String(format: "Base drag is %.0f%% of the total", base.shareOfTotalDrag * 100),
                detail: String(format:
                    "The flat aft face carries %.2f N of the %.2f N total, almost all of it pressure drag "
                    + "from the low-pressure wake behind it (mean base Cp %.3f). A blunt base is the single "
                    + "largest avoidable drag source on most model rockets.",
                    base.dragNewtons, f.dragNewtons, r.pressure.baseCpMean ?? 0),
                evidence: ["baseDragShare": base.shareOfTotalDrag,
                           "baseDragNewtons": base.dragNewtons,
                           "baseCpMean": r.pressure.baseCpMean ?? 0],
                recommendation: "A boat-tail or a tapered aft section that shrinks the base area is the fix. "
                    + "Even a short 10-15 degree taper recovers a useful fraction. Keep the motor mount clear.",
                region: base.region))
        }
        return out
    }

    // MARK: - friction

    private static func frictionFindings(_ r: AirflowReport) -> [Finding] {
        var out: [Finding] = []
        guard !r.friction.byRegion.isEmpty else { return out }

        if let top = r.friction.hotspots.first {
            out.append(Finding(
                id: "friction.peak",
                severity: .note,
                title: String(format: "Highest surface friction is on the %@, %.0f%% aft of the nose",
                              regionLabel(top.region).lowercased(), top.stationFraction * 100),
                detail: String(format:
                    "Wall shear reaches %.2f Pa there against a body-average of %.2f Pa — %.1f times the mean. "
                    + "High shear means the boundary layer is thin and fast-moving at that spot, which is also "
                    + "where paint, decals and surface roughness cost you the most.",
                    top.value, r.friction.shearMeanPa,
                    r.friction.shearMeanPa > 0 ? top.value / r.friction.shearMeanPa : 0),
                evidence: ["shearMaxPa": top.value, "shearMeanPa": r.friction.shearMeanPa,
                           "stationFraction": top.stationFraction],
                recommendation: "Put your best surface finish here first. Leave decals and step changes for "
                    + "the low-shear regions further aft.",
                region: top.region))
        }

        if let worst = r.friction.byRegion.first(where: { $0.region != Region.interior.rawValue }),
           r.friction.totalFrictionPowerWatts > 0 {
            let share = worst.frictionPowerWatts / r.friction.totalFrictionPowerWatts
            if share > 0.35 {
                out.append(Finding(
                    id: "friction.region_dominant",
                    severity: .note,
                    title: String(format: "%@ absorbs %.0f%% of the friction losses", worst.label, share * 100),
                    detail: String(format:
                        "%.2f W of the %.2f W total lost to skin friction at this speed, mean Cf %.4f.",
                        worst.frictionPowerWatts, r.friction.totalFrictionPowerWatts,
                        worst.skinFrictionMean),
                    evidence: ["frictionPowerWatts": worst.frictionPowerWatts,
                               "share": share, "skinFrictionMean": worst.skinFrictionMean],
                    recommendation: "Sanding and sealing this region gives the largest friction return per "
                        + "minute of work.",
                    region: worst.region))
            }
        }
        return out
    }

    // MARK: - pressure

    private static func pressureFindings(_ r: AirflowReport) -> [Finding] {
        var out: [Finding] = []

        // Strong suction is where thin walls deform, fins flutter and paint lifts.
        if let peak = r.pressure.suctionPeaks.first, peak.value < -0.5 {
            let pa = -peak.value * r.conditions.dynamicPressure
            out.append(Finding(
                id: "pressure.suction_peak",
                severity: peak.value < -1.2 ? .warning : .note,
                title: String(format: "Strong suction peak on the %@ (Cp %.2f)",
                              regionLabel(peak.region).lowercased(), peak.value),
                detail: String(format:
                    "The local pressure drops %.0f Pa below ambient at %.0f%% of body length. Suction pulls "
                    + "the skin outward: this is where a thin 3D-printed wall bulges, where a fin fillet "
                    + "starts to peel, and where a poorly bonded fin begins to flutter.",
                    pa, peak.stationFraction * 100),
                evidence: ["cp": peak.value, "gaugePressurePa": -pa,
                           "stationFraction": peak.stationFraction],
                recommendation: peak.region == Region.fins.rawValue
                    ? "Fin suction this strong makes the root bond the critical joint. Use a generous fillet "
                      + "and through-the-wall tabs rather than a surface butt joint."
                    : "Check the wall thickness at this station, and make sure any joint or seam there is "
                      + "bonded rather than friction-fitted.",
                region: peak.region))
        }

        if let stag = r.pressure.stagnation {
            let pa = stag.value * r.conditions.dynamicPressure
            out.append(Finding(
                id: "pressure.stagnation",
                severity: .note,
                title: String(format: "Stagnation pressure %.0f Pa above ambient at the nose", pa),
                detail: String(format:
                    "Peak Cp %.3f at %.1f%% of body length. Theory gives exactly 1.0 at the stagnation "
                    + "point for incompressible flow, so this doubles as a check that the solve's pressure "
                    + "reference is right.",
                    stag.value, stag.stationFraction * 100),
                evidence: ["cpMax": stag.value, "stagnationPressurePa": pa],
                recommendation: pa > 2000
                    ? "This is also the load a nose-mounted pitot or vent hole sees. Size any static port "
                      + "well aft of the nose, in the region where Cp is closest to zero."
                    : "Nothing to act on — recorded as a sanity check on the pressure field.",
                region: stag.region))
        }
        return out
    }

    // MARK: - separation

    private static func separationFindings(_ r: AirflowReport) -> [Finding] {
        var out: [Finding] = []
        let s = r.separation
        guard s.separatedAreaFraction > 0.02 else { return out }

        // Separation on the body or fins is a design fault; on the base it is physics.
        let bodySep = s.byRegion[Region.body.rawValue] ?? 0
        let finSep  = s.byRegion[Region.fins.rawValue] ?? 0

        if bodySep > 0.05 {
            out.append(Finding(
                id: "separation.body",
                severity: bodySep > 0.2 ? .warning : .note,
                title: String(format: "Flow separates over %.0f%% of the body tube", bodySep * 100),
                detail: s.detail,
                evidence: ["bodySeparatedFraction": bodySep,
                           "onsetStationFraction": s.onsetStationFraction ?? -1,
                           "onsetStationMetres": s.onsetStationMetres ?? -1],
                recommendation: "Separation on a cylindrical body almost always traces to a step change: a "
                    + "shoulder, a coupler lip, or a nose-to-tube diameter mismatch. Check the joint just "
                    + "upstream of the onset station and fair it in.",
                region: Region.body.rawValue))
        }

        if finSep > 0.15 {
            out.append(Finding(
                id: "separation.fins",
                severity: .warning,
                title: String(format: "Flow separates over %.0f%% of the fin area", finSep * 100),
                detail: String(format:
                    "Separated fin surface at zero angle of attack means the fin section itself is stalling "
                    + "the flow — usually a blunt leading edge or a section that is too thick for its chord. "
                    + "A fin that is separated at alpha = 0 produces much less restoring force when the "
                    + "rocket actually yaws, which is exactly when you need it.",
                    finSep * 100),
                evidence: ["finSeparatedFraction": finSep],
                recommendation: "Round or taper the fin leading edge and taper the trailing edge. This matters "
                    + "more for stability than for drag.",
                region: Region.fins.rawValue))
        }
        return out
    }

    // MARK: - thermal

    private static func thermalFindings(_ r: AirflowReport) -> [Finding] {
        var out: [Finding] = []
        let t = r.thermal

        out.append(Finding(
            id: "thermal.aeroheating",
            severity: t.stagnationTemperatureRiseK > 40 ? .warning : .good,
            title: String(format: "Aerodynamic heating: %.1f K above ambient",
                          t.recoveryTemperatureK - r.conditions.atmosphere.temperature),
            detail: t.verdict,
            evidence: ["adiabaticWallRiseK": t.recoveryTemperatureK - r.conditions.atmosphere.temperature,
                       "recoveryTemperatureK": t.recoveryTemperatureK,
                       "filmCoefficientMean": t.filmCoefficientMean,
                       "filmCoefficientMax": t.filmCoefficientMax,
                       "mach": r.mach],
            recommendation: t.stagnationTemperatureRiseK > 40
                ? "Rerun compressible with energy transport before choosing nose-tip material."
                : "No thermal protection needed for the airflow. The real heat source on this rocket is the "
                  + "motor casing, not the air — use the film coefficients below to judge how fast the "
                  + "airframe can carry that heat away.",
            region: nil))

        if let best = t.byRegion.first, t.filmCoefficientMean > 0,
           best.filmCoefficient > t.filmCoefficientMean * 1.3 {
            out.append(Finding(
                id: "thermal.best_cooling",
                severity: .note,
                title: "\(best.label) is the most effective heat sink on the airframe",
                detail: String(format:
                    "Film coefficient %.0f W/(m2.K) versus a body average of %.0f. Heat put into this surface "
                    + "leaves %.1f times faster than average.",
                    best.filmCoefficient, t.filmCoefficientMean,
                    best.filmCoefficient / t.filmCoefficientMean),
                evidence: ["filmCoefficient": best.filmCoefficient,
                           "filmCoefficientMean": t.filmCoefficientMean],
                recommendation: "If you need to sink heat from the motor mount or a battery, conduct it here "
                    + "rather than to an interior surface.",
                region: best.region))
        }
        return out
    }

    // MARK: - trust

    private static func trustFindings(_ r: AirflowReport) -> [Finding] {
        r.trust.checks.filter { !$0.passed && $0.severity != .note }.map { c in
            Finding(
                id: "trust." + c.id,
                severity: c.severity,
                title: "Solve quality: " + c.id.replacingOccurrences(of: "_", with: " "),
                detail: c.detail,
                evidence: c.value.map { [c.id: $0] } ?? [:],
                recommendation: recommendationFor(c.id),
                region: nil)
        }
    }

    private static func recommendationFor(_ id: String) -> String {
        switch id {
        case "force_convergence":
            return "Run more iterations, or tighten residualControl, until the drag coefficient stops drifting."
        case "incompressible_valid":
            return "Above Mach 0.3 switch to rhoSimpleFoam or a compressible solver — density variation is "
                 + "no longer negligible."
        case "stagnation_cp":
            return "Peak Cp should be 1.0. If it is not, the freestream pressure reference is off, and every "
                 + "Cp in this report is shifted by the same amount."
        case "wall_resolution":
            return "Adjust the boundary-layer mesh so y+ lands either below 5 (resolved) or above 30 "
                 + "(log layer), not in between. Change the first-layer thickness in snappyHexMeshDict."
        case "geometry_closed":
            return "Export a single closed shell from Fusion. This is the largest error source in the solve."
        case "integration_agreement":
            return "Airflow and OpenFOAM disagree on the forces. Check that the density and reference area "
                 + "given to Airflow match the forceCoeffs dictionary in controlDict."
        case "surface_resolution":
            return "Increase the surface refinement level in snappyHexMeshDict — there are too few faces on "
                 + "the body to resolve local features."
        default:
            return "See detail."
        }
    }

    private static func regionLabel(_ raw: String) -> String {
        Region(rawValue: raw)?.label ?? raw
    }
}
