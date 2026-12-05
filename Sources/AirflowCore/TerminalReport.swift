import Foundation

/// The report as terminal text. Vector-free, no emoji, aligned columns.
public enum TerminalReport {

    public static func render(_ r: AirflowReport) -> String {
        var o = ""
        func rule(_ t: String) {
            o += "\n" + t.uppercased() + "\n" + String(repeating: "-", count: max(t.count, 60)) + "\n"
        }

        o += "AIRFLOW  \(r.caseInfo.name)  time \(r.caseInfo.time)\n"
        o += String(format: "%@ cells, %@ body faces, patch '%@'\n",
                    group(r.caseInfo.cellCount), group(r.caseInfo.wallFaceCount), r.caseInfo.patch)

        rule("Conditions")
        o += String(format: "  Speed          %.1f m/s   (Mach %.3f)\n", r.conditions.speed, r.mach)
        o += String(format: "  Reynolds       %.2e   on %.0f mm body length\n",
                    r.reynoldsNumber, r.geometry.lengthM * 1000)
        o += String(format: "  Air            %.3f kg/m3, %.1f C, %.0f m altitude\n",
                    r.conditions.atmosphere.density,
                    r.conditions.atmosphere.temperature - 273.15, r.conditions.altitude)
        o += String(format: "  Dynamic press  %.0f Pa\n", r.conditions.dynamicPressure)

        rule("Geometry as measured")
        o += String(format: "  Length         %.1f mm\n", r.geometry.lengthM * 1000)
        o += String(format: "  Body diameter  %.1f mm   (max %.1f mm across fins)\n",
                    r.geometry.bodyDiameterM * 1000, r.geometry.maxDiameterM * 1000)
        o += String(format: "  Nose length    %.1f mm\n", r.geometry.noseLengthM * 1000)
        o += String(format: "  Fineness       %.1f\n", r.geometry.finenessRatio)
        o += String(format: "  Wetted area    %.1f cm2   frontal %.2f cm2\n",
                    r.geometry.wettedAreaM2 * 1e4, r.geometry.frontalAreaM2 * 1e4)

        rule("Forces")
        o += String(format: "  Cd             %.4f   (%.2f N)\n",
                    r.forces.dragCoefficient, r.forces.dragNewtons)
        if abs(r.forces.interiorDragContribution) > 0.001 {
            o += String(format: "  Cd external    %.4f   (interior mesh-leak faces removed: %+.4f)\n",
                        r.forces.dragCoefficientExternalOnly, r.forces.interiorDragContribution)
        }
        if let s = r.forces.solverReportedCd {
            o += String(format: "  OpenFOAM Cd    %.4f   (%.2f%% apart)\n",
                        s, (r.forces.integrationAgreement ?? 0) * 100)
        }
        o += String(format: "  Pressure drag  %5.1f%%   friction drag %5.1f%%\n",
                    r.forces.pressureDragShare * 100, r.forces.viscousDragShare * 100)
        o += String(format: "  Cl %.4f   Cs %.4f   CmPitch %.4f\n",
                    r.forces.liftCoefficient, r.forces.sideCoefficient,
                    r.forces.pitchingMomentCoefficient)
        o += "\n  " + pad("Region", 20) + rpad("Cd", 9) + rpad("Drag N", 9)
           + rpad("Press N", 9) + rpad("Visc N", 9) + rpad("share", 8) + "\n"
        for g in r.forces.byRegion {
            o += "  " + pad(g.label, 20)
               + rpad(String(format: "%.4f", g.dragCoefficient), 9)
               + rpad(String(format: "%.3f", g.dragNewtons), 9)
               + rpad(String(format: "%.3f", g.pressureDragNewtons), 9)
               + rpad(String(format: "%.3f", g.viscousDragNewtons), 9)
               + rpad(String(format: "%.0f%%", g.shareOfTotalDrag * 100), 8) + "\n"
        }

        if !r.friction.byRegion.isEmpty {
            rule("Friction")
            o += String(format: "  Mean wall shear %.3f Pa   peak %.2f Pa   mean Cf %.5f\n",
                        r.friction.shearMeanPa, r.friction.shearMaxPa, r.friction.skinFrictionMean)
            o += String(format: "  Power lost to skin friction: %.2f W\n",
                        r.friction.totalFrictionPowerWatts)
            o += "\n  " + pad("Region", 20) + rpad("mean Pa", 10) + rpad("p95 Pa", 10)
               + rpad("max Pa", 10) + rpad("Cf", 10) + rpad("Watts", 9) + "\n"
            for g in r.friction.byRegion {
                o += "  " + pad(g.label, 20)
                   + rpad(String(format: "%.3f", g.shearMeanPa), 10)
                   + rpad(String(format: "%.3f", g.shearP95Pa), 10)
                   + rpad(String(format: "%.2f", g.shearMaxPa), 10)
                   + rpad(String(format: "%.5f", g.skinFrictionMean), 10)
                   + rpad(String(format: "%.2f", g.frictionPowerWatts), 9) + "\n"
            }
            if !r.friction.hotspots.isEmpty {
                o += "\n  Friction hotspots:\n"
                for h in r.friction.hotspots.prefix(5) {
                    o += String(format: "    %d. %@\n", h.rank, h.detail)
                }
            }
        }

        rule("Pressure")
        o += String(format: "  Cp range       %.3f to %.3f\n", r.pressure.cpMin, r.pressure.cpMax)
        if let b = r.pressure.baseCpMean {
            o += String(format: "  Base Cp        %.3f", b)
            if let s = r.pressure.baseDragShare {
                o += String(format: "   (%.0f%% of total drag)", s * 100)
            }
            o += "\n"
        }
        for h in r.pressure.suctionPeaks.prefix(3) {
            o += String(format: "    %d. %@\n", h.rank, h.detail)
        }

        rule("Thermal")
        o += wrap(r.thermal.verdict, indent: "  ") + "\n"
        if !r.thermal.byRegion.isEmpty {
            o += "\n  " + pad("Region", 20) + rpad("h W/m2K", 10) + "\n"
            for g in r.thermal.byRegion {
                o += "  " + pad(g.label, 20) + rpad(String(format: "%.0f", g.filmCoefficient), 10) + "\n"
            }
        }

        rule("Separation")
        o += wrap(r.separation.detail, indent: "  ") + "\n"

        rule("Boundary layer")
        o += String(format: "  y+ %.2f / %.2f / %.2f  (min/mean/max)\n",
                    r.boundaryLayer.yPlusMin, r.boundaryLayer.yPlusMean, r.boundaryLayer.yPlusMax)
        o += String(format: "  resolved %.0f%%   buffer %.0f%%   log layer %.0f%%\n",
                    r.boundaryLayer.fractionResolved * 100,
                    r.boundaryLayer.fractionInBufferLayer * 100,
                    r.boundaryLayer.fractionLogLayer * 100)
        o += wrap(r.boundaryLayer.verdict, indent: "  ") + "\n"

        rule("Stability")
        if let cp = r.stability.centreOfPressureFromNoseM {
            o += String(format: "  CP %.1f mm from the nose tip (%.2f calibers)\n",
                        cp * 1000, r.stability.centreOfPressureCalibers ?? 0)
        }
        o += String(format: "  Cn %.4f at alpha %.1f deg\n",
                    r.stability.normalForceCoefficient, r.stability.angleOfAttackDeg)
        o += wrap(r.stability.note, indent: "  ") + "\n"

        rule("Trust: grade \(r.trust.grade)")
        o += wrap(r.trust.summary, indent: "  ") + "\n\n"
        for c in r.trust.checks {
            o += "  [" + (c.passed ? "pass" : c.severity.rawValue) + "] "
               + pad(c.id, 24) + "\n"
            o += wrap(c.detail, indent: "        ") + "\n"
        }

        rule("Findings (\(r.findings.count))")
        for f in r.findings {
            o += "\n  " + f.severity.rawValue.uppercased() + "  " + f.title + "\n"
            o += wrap(f.detail, indent: "      ") + "\n"
            o += wrap("-> " + f.recommendation, indent: "      ") + "\n"
        }
        return o
    }

    // MARK: - geometry check

    public static func renderSTL(_ d: STLDiagnosis) -> String {
        var o = "GEOMETRY  \((d.path as NSString).lastPathComponent)\n"
        o += String(repeating: "-", count: 60) + "\n"
        o += String(format: "  Triangles      %d\n", d.triangleCount)
        o += String(format: "  Units          %@ (scale %g)\n", d.unitsGuess, d.unitScale)
        o += String(format: "  Length         %.1f mm along %@, nose at %@\n",
                    d.lengthM * 1000, ["X", "Y", "Z"][d.longAxis], d.noseAtMax ? "max" : "min")
        o += String(format: "  Max diameter   %.1f mm\n", d.maxDiameterM * 1000)
        o += String(format: "  Watertight     %@\n", d.isWatertight ? "yes" : "NO")
        o += String(format: "  Open edges     %d   non-manifold %d   shells %d\n",
                    d.openEdgeCount, d.nonManifoldEdgeCount, d.shellCount)
        for f in d.findings {
            o += "\n  [" + f.severity.rawValue.uppercased() + "] " + f.title + "\n"
            o += wrap(f.detail, indent: "      ") + "\n"
            o += wrap("-> " + f.recommendation, indent: "      ") + "\n"
        }
        return o
    }

    // MARK: - preflight

    public static func renderPreflight(_ r: PreflightResult) -> String {
        var o = ""
        let p = r.performance
        o += "PREFLIGHT  \(r.rocketName)\n"
        o += "DECISION: \(r.decision.uppercased())"
        o += "   \(r.criticalCount) critical, \(r.warningCount) warning\n"
        o += String(repeating: "=", count: 72) + "\n"
        o += wrap(r.verdict, indent: "") + "\n"

        o += "\nPREDICTED FLIGHT\n" + String(repeating: "-", count: 60) + "\n"
        o += String(format: "  Thrust/weight      %.1f : 1\n", p.thrustToWeight)
        o += String(format: "  Rail exit          %.1f m/s\n", p.railExitVelocityMS)
        o += String(format: "  Burnout            %.1f m/s   (peak %.1f m/s)\n",
                    p.burnoutVelocityMS, p.maxVelocityMS)
        o += String(format: "  Apogee             %.0f m at %.1f s\n", p.apogeeM, p.timeToApogeeS)
        o += String(format: "  Optimal delay      %.1f s after burnout\n", p.optimalDelayS)
        if let d = p.descentVelocityMS { o += String(format: "  Descent            %.1f m/s\n", d) }
        if let c = p.stabilityCalibers { o += String(format: "  Stability          %.2f calibers\n", c) }
        if let vf = p.finFlutterVelocityMS {
            o += String(format: "  Fin flutter        %.0f m/s   (margin %.2fx)\n",
                        vf, p.flutterMargin ?? 0)
        }
        o += String(format: "  Peak dynamic press %.0f Pa\n", p.maxDynamicPressurePa)
        o += wrap(p.note, indent: "  ") + "\n"

        o += "\nCHECKS (\(r.findings.count))\n" + String(repeating: "-", count: 60) + "\n"
        for f in r.findings {
            o += "\n[" + f.severity.rawValue.uppercased() + "] " + f.title + "\n"
            o += wrap(f.detail, indent: "    ") + "\n"
            o += wrap("-> " + f.recommendation, indent: "    ") + "\n"
        }
        return o
    }

    // MARK: - text helpers

    private static func pad(_ s: String, _ n: Int) -> String {
        s.count >= n ? String(s.prefix(n - 1)) + " " : s + String(repeating: " ", count: n - s.count)
    }
    private static func rpad(_ s: String, _ n: Int) -> String {
        s.count >= n ? s + " " : String(repeating: " ", count: n - s.count) + s
    }
    private static func group(_ n: Int) -> String {
        let f = NumberFormatter(); f.numberStyle = .decimal; f.groupingSeparator = " "
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }
    static func wrap(_ text: String, indent: String, width: Int = 92) -> String {
        var lines: [String] = [], line = indent
        for word in text.split(separator: " ") {
            if line.count + word.count + 1 > width {
                lines.append(line); line = indent
            }
            line += (line == indent ? "" : " ") + word
        }
        if line != indent { lines.append(line) }
        return lines.joined(separator: "\n")
    }
}
