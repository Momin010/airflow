import Foundation

/// A self-contained HTML report. No external fonts, scripts or images, so it
/// opens anywhere and can be handed to someone else as one file.
public enum ReportHTML {

    public static func render(_ r: AirflowReport) -> String {
        var h = ""
        h += head(r)
        h += "<main>"
        h += hero(r)
        h += findingsSection(r)
        h += forcesSection(r)
        h += frictionSection(r)
        h += pressureSection(r)
        h += thermalSection(r)
        h += qualitySection(r)
        h += "</main>"
        h += "<footer>Airflow schema \(r.schemaVersion) &middot; generated \(r.caseInfo.generatedAt)"
        h += " &middot; \(esc(r.caseInfo.solver))</footer></body></html>"
        return h
    }

    // MARK: - sections

    private static func hero(_ r: AirflowReport) -> String {
        var h = "<section class=\"hero\">"
        h += "<div class=\"grade g\(r.trust.grade)\"><span>\(r.trust.grade)</span><small>trust</small></div>"
        h += "<div class=\"heroText\"><h1>\(esc(r.caseInfo.name))</h1>"
        h += "<p class=\"sub\">\(fmt(r.conditions.speed, 0)) m/s &middot; Mach \(fmt(r.mach, 3))"
        h += " &middot; Re \(sci(r.reynoldsNumber)) &middot; \(group(r.caseInfo.cellCount)) cells</p>"
        h += "<p>\(esc(r.trust.summary))</p></div></section>"

        h += "<section class=\"kpis\">"
        h += kpi("Drag coefficient", fmt(r.forces.dragCoefficient, 3),
                 "&plusmn;\(fmt(r.trust.dragUncertainty * 100, 0))%")
        h += kpi("Drag force", fmt(r.forces.dragNewtons, 2) + " N",
                 "at \(fmt(r.conditions.speed, 0)) m/s")
        h += kpi("Pressure / friction",
                 "\(fmt(r.forces.pressureDragShare * 100, 0)) / \(fmt(r.forces.viscousDragShare * 100, 0))%",
                 "share of drag")
        h += kpi("Skin heating",
                 fmt(r.thermal.recoveryTemperatureK - r.conditions.atmosphere.temperature, 1) + " K",
                 "above ambient")
        h += kpi("Separated area", fmt(r.separation.separatedAreaFraction * 100, 1) + "%",
                 "of wetted surface")
        h += kpi("Mean y+", fmt(r.boundaryLayer.yPlusMean, 1),
                 "\(fmt(r.boundaryLayer.fractionInBufferLayer * 100, 0))% in buffer layer")
        h += "</section>"
        return h
    }

    private static func findingsSection(_ r: AirflowReport) -> String {
        guard !r.findings.isEmpty else { return "" }
        var h = section("Findings", "Ranked by severity. Every number here is measured, not estimated.")
        for f in r.findings {
            h += "<article class=\"finding s-\(f.severity.rawValue)\">"
            h += "<header><span class=\"tag\">\(f.severity.rawValue)</span><h3>\(esc(f.title))</h3></header>"
            h += "<p>\(esc(f.detail))</p>"
            h += "<p class=\"rec\">\(esc(f.recommendation))</p>"
            if !f.evidence.isEmpty {
                h += "<dl class=\"evidence\">"
                for k in f.evidence.keys.sorted() {
                    h += "<div><dt>\(esc(camel(k)))</dt><dd>\(smart(f.evidence[k]!))</dd></div>"
                }
                h += "</dl>"
            }
            h += "</article>"
        }
        return h + "</section>"
    }

    private static func forcesSection(_ r: AirflowReport) -> String {
        var h = section("Where the drag comes from",
                        "Drag split by airframe region. Compare each region's drag share with its area "
                        + "share: a region taking more drag than area is where a shape change pays.")
        h += "<table><thead><tr><th>Region</th><th>Cd</th><th>Drag</th><th>Pressure</th>"
        h += "<th>Friction</th><th>Drag share</th><th>Area share</th></tr></thead><tbody>"
        for g in r.forces.byRegion {
            let areaShare = r.geometry.wettedAreaM2 > 0 ? g.wettedArea / r.geometry.wettedAreaM2 : 0
            h += "<tr><td>\(esc(g.label))</td>"
            h += "<td class=\"n\">\(fmt(g.dragCoefficient, 4))</td>"
            h += "<td class=\"n\">\(fmt(g.dragNewtons, 3)) N</td>"
            h += "<td class=\"n\">\(fmt(g.pressureDragNewtons, 3)) N</td>"
            h += "<td class=\"n\">\(fmt(g.viscousDragNewtons, 3)) N</td>"
            h += "<td>\(bar(g.shareOfTotalDrag))</td>"
            h += "<td>\(bar(areaShare, muted: true))</td></tr>"
        }
        h += "</tbody></table>"
        if let s = r.forces.solverReportedCd {
            h += "<p class=\"note\">OpenFOAM's own forceCoeffs reports Cd \(fmt(s, 4)); Airflow's independent "
            h += "surface integration gives \(fmt(r.forces.dragCoefficient, 4)), "
            h += "\(fmt((r.forces.integrationAgreement ?? 0) * 100, 2))% apart.</p>"
        }
        return h + "</section>"
    }

    private static func frictionSection(_ r: AirflowReport) -> String {
        guard !r.friction.byRegion.isEmpty else { return "" }
        var h = section("Friction",
                        "Wall shear stress is the force per area the air drags along the skin. High shear is "
                        + "where surface finish matters; it is also where the boundary layer is thinnest.")
        h += "<table><thead><tr><th>Region</th><th>Mean</th><th>95th pct</th><th>Peak</th>"
        h += "<th>Mean Cf</th><th>Power lost</th></tr></thead><tbody>"
        for g in r.friction.byRegion {
            h += "<tr><td>\(esc(g.label))</td>"
            h += "<td class=\"n\">\(fmt(g.shearMeanPa, 3)) Pa</td>"
            h += "<td class=\"n\">\(fmt(g.shearP95Pa, 3)) Pa</td>"
            h += "<td class=\"n\">\(fmt(g.shearMaxPa, 2)) Pa</td>"
            h += "<td class=\"n\">\(fmt(g.skinFrictionMean, 5))</td>"
            h += "<td class=\"n\">\(fmt(g.frictionPowerWatts, 2)) W</td></tr>"
        }
        h += "</tbody></table>"
        h += hotspotList(r.friction.hotspots, title: "Friction hotspots")
        return h + "</section>"
    }

    private static func pressureSection(_ r: AirflowReport) -> String {
        var h = section("Pressure",
                        "Cp is pressure relative to dynamic pressure: 1.0 is full stagnation at the nose, "
                        + "0 is ambient, negative means suction pulling the skin outward.")
        h += "<table><thead><tr><th>Region</th><th>Mean Cp</th><th>Min Cp</th><th>Max Cp</th>"
        h += "<th>Suction peak</th></tr></thead><tbody>"
        for g in r.pressure.byRegion {
            h += "<tr><td>\(esc(g.label))</td>"
            h += "<td class=\"n\">\(fmt(g.cpMean, 3))</td>"
            h += "<td class=\"n\">\(fmt(g.cpMin, 3))</td>"
            h += "<td class=\"n\">\(fmt(g.cpMax, 3))</td>"
            h += "<td class=\"n\">\(fmt(g.gaugePressureMinPa, 0)) Pa</td></tr>"
        }
        h += "</tbody></table>"
        h += hotspotList(r.pressure.suctionPeaks, title: "Suction peaks")
        h += "<h4>Separation</h4><p>\(esc(r.separation.detail))</p>"
        return h + "</section>"
    }

    private static func thermalSection(_ r: AirflowReport) -> String {
        var h = section("Thermal", "")
        h += "<p>\(esc(r.thermal.verdict))</p>"
        if !r.thermal.byRegion.isEmpty {
            h += "<table><thead><tr><th>Region</th><th>Film coefficient</th><th>Reading</th></tr></thead><tbody>"
            for g in r.thermal.byRegion {
                h += "<tr><td>\(esc(g.label))</td>"
                h += "<td class=\"n\">\(fmt(g.filmCoefficient, 0)) W/(m&sup2;&middot;K)</td>"
                h += "<td>\(esc(g.note))</td></tr>"
            }
            h += "</tbody></table>"
        }
        return h + "</section>"
    }

    private static func qualitySection(_ r: AirflowReport) -> String {
        var h = section("Can you trust this?",
                        "Each check is a way the solve could be wrong. Read the grade before quoting a number.")
        h += "<ul class=\"checks\">"
        for c in r.trust.checks {
            h += "<li class=\"\(c.passed ? "ok" : "bad")\"><strong>\(esc(camel(c.id)))</strong>"
            h += "<span>\(esc(c.detail))</span></li>"
        }
        h += "</ul>"
        h += "<h4>Boundary layer</h4><p>\(esc(r.boundaryLayer.verdict))</p>"
        h += "<h4>Stability</h4><p>\(esc(r.stability.note))</p>"
        return h + "</section>"
    }

    // MARK: - fragments

    private static func section(_ title: String, _ sub: String) -> String {
        var h = "<section><h2>\(esc(title))</h2>"
        if !sub.isEmpty { h += "<p class=\"sectionSub\">\(esc(sub))</p>" }
        return h
    }

    private static func kpi(_ label: String, _ value: String, _ sub: String) -> String {
        "<div class=\"kpi\"><small>\(label)</small><strong>\(value)</strong><em>\(sub)</em></div>"
    }

    private static func bar(_ frac: Double, muted: Bool = false) -> String {
        let pct = max(0, min(1, frac)) * 100
        return "<div class=\"bar\(muted ? " muted" : "")\"><i style=\"width:\(fmt(pct, 0))%\"></i>"
             + "<span>\(fmt(pct, 0))%</span></div>"
    }

    private static func hotspotList(_ hs: [Hotspot], title: String) -> String {
        guard !hs.isEmpty else { return "" }
        var h = "<h4>\(esc(title))</h4><ol class=\"spots\">"
        for s in hs.prefix(6) {
            h += "<li><span class=\"station\">\(fmt(s.stationFraction * 100, 0))%</span>"
            h += "\(esc(s.detail))</li>"
        }
        return h + "</ol>"
    }

    // MARK: - formatting

    private static func fmt(_ v: Double, _ dp: Int) -> String { String(format: "%.\(dp)f", v) }
    private static func sci(_ v: Double) -> String { String(format: "%.2e", v) }
    private static func smart(_ v: Double) -> String {
        let a = abs(v)
        if a == 0 { return "0" }
        if a < 0.001 || a >= 1e6 { return sci(v) }
        if a < 1 { return fmt(v, 4) }
        if a < 100 { return fmt(v, 3) }
        return fmt(v, 1)
    }
    private static func group(_ n: Int) -> String {
        let f = NumberFormatter(); f.numberStyle = .decimal; f.groupingSeparator = " "
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }
    /// camelCaseKey -> "Camel case key"
    private static func camel(_ s: String) -> String {
        var out = ""
        for (i, c) in s.replacingOccurrences(of: "_", with: " ").enumerated() {
            if c.isUppercase && i > 0 { out += " " + c.lowercased() } else { out.append(c) }
        }
        return out.prefix(1).uppercased() + out.dropFirst()
    }
    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: - shell

    private static func head(_ r: AirflowReport) -> String {
        """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Airflow — \(esc(r.caseInfo.name))</title><style>
        :root{--bg:#0b0c0f;--card:#14161b;--line:#23262e;--fg:#eef0f4;--dim:#9aa1ad;
        --accent:#4d8dff;--crit:#ff5c5c;--warn:#ffb340;--ok:#3ddc84;}
        *{box-sizing:border-box}
        body{margin:0;background:var(--bg);color:var(--fg);
        font:15px/1.55 -apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif;
        -webkit-font-smoothing:antialiased}
        main{max-width:1000px;margin:0 auto;padding:40px 24px 8px}
        h1{font-size:30px;letter-spacing:-.02em;margin:0 0 4px}
        h2{font-size:13px;text-transform:uppercase;letter-spacing:.08em;color:var(--dim);
        margin:44px 0 6px;font-weight:600}
        h3{font-size:16px;margin:0;letter-spacing:-.01em}
        h4{font-size:12px;text-transform:uppercase;letter-spacing:.07em;color:var(--dim);
        margin:24px 0 8px}
        p{margin:8px 0}
        .sub{color:var(--dim);font-variant-numeric:tabular-nums}
        .sectionSub{color:var(--dim);font-size:13px;margin:0 0 14px;max-width:70ch}
        .note{color:var(--dim);font-size:13px}
        .hero{display:flex;gap:22px;align-items:flex-start;
        background:var(--card);border:1px solid var(--line);border-radius:18px;padding:24px}
        .heroText{flex:1}.heroText p:last-child{color:var(--dim);max-width:68ch;margin-bottom:0}
        .grade{width:82px;height:82px;border-radius:20px;display:flex;flex-direction:column;
        align-items:center;justify-content:center;flex:none}
        .grade span{font-size:36px;font-weight:700;line-height:1}
        .grade small{font-size:9px;text-transform:uppercase;letter-spacing:.1em;opacity:.75}
        .gA{background:rgba(61,220,132,.14);color:var(--ok);border:1px solid rgba(61,220,132,.3)}
        .gB{background:rgba(77,141,255,.14);color:var(--accent);border:1px solid rgba(77,141,255,.3)}
        .gC{background:rgba(255,179,64,.14);color:var(--warn);border:1px solid rgba(255,179,64,.3)}
        .gD{background:rgba(255,92,92,.14);color:var(--crit);border:1px solid rgba(255,92,92,.3)}
        .kpis{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:10px;margin-top:10px}
        .kpi{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:12px 14px}
        .kpi small{display:block;font-size:10px;text-transform:uppercase;letter-spacing:.07em;color:var(--dim)}
        .kpi strong{display:block;font-size:21px;margin:3px 0 1px;font-variant-numeric:tabular-nums;
        letter-spacing:-.01em}
        .kpi em{font-style:normal;font-size:11px;color:var(--dim)}
        table{width:100%;border-collapse:collapse;font-size:13px;font-variant-numeric:tabular-nums}
        th{text-align:left;font-size:10px;text-transform:uppercase;letter-spacing:.07em;color:var(--dim);
        padding:6px 10px 6px 0;border-bottom:1px solid var(--line);font-weight:600}
        td{padding:8px 10px 8px 0;border-bottom:1px solid var(--line)}
        td.n{text-align:right;padding-right:16px}
        .bar{position:relative;height:16px;background:#1c1f26;border-radius:5px;min-width:96px}
        .bar i{position:absolute;inset:0 auto 0 0;background:var(--accent);border-radius:5px;display:block}
        .bar.muted i{background:#3a4150}
        .bar span{position:absolute;right:6px;top:0;font-size:10px;line-height:16px;color:var(--fg)}
        .finding{background:var(--card);border:1px solid var(--line);border-left-width:3px;
        border-radius:12px;padding:14px 16px;margin:10px 0}
        .finding header{display:flex;gap:10px;align-items:baseline;margin-bottom:4px}
        .finding p{font-size:13.5px;color:#c9cfd9;max-width:80ch}
        .finding .rec{color:var(--fg)}
        .finding .rec:before{content:"\\2192  ";color:var(--accent)}
        .s-critical{border-left-color:var(--crit)}.s-warning{border-left-color:var(--warn)}
        .s-note{border-left-color:var(--accent)}.s-good{border-left-color:var(--ok)}
        .tag{font-size:9px;text-transform:uppercase;letter-spacing:.09em;padding:2px 7px;
        border-radius:20px;background:#22262f;color:var(--dim);flex:none}
        .s-critical .tag{background:rgba(255,92,92,.16);color:var(--crit)}
        .s-warning .tag{background:rgba(255,179,64,.16);color:var(--warn)}
        .s-good .tag{background:rgba(61,220,132,.16);color:var(--ok)}
        .evidence{display:flex;flex-wrap:wrap;gap:6px;margin:10px 0 0}
        .evidence div{background:#1b1e25;border-radius:7px;padding:5px 9px}
        .evidence dt{font-size:9px;text-transform:uppercase;letter-spacing:.06em;color:var(--dim)}
        .evidence dd{margin:1px 0 0;font-size:12px;font-variant-numeric:tabular-nums}
        .spots{margin:0;padding-left:0;list-style:none;counter-reset:s}
        .spots li{font-size:13px;color:#c9cfd9;padding:7px 0;border-bottom:1px solid var(--line)}
        .station{display:inline-block;min-width:44px;font-variant-numeric:tabular-nums;
        color:var(--accent);font-size:11px}
        .checks{list-style:none;padding:0;margin:0}
        .checks li{display:flex;gap:12px;align-items:baseline;padding:9px 0;
        border-bottom:1px solid var(--line);font-size:13px}
        .checks strong{flex:none;width:190px;font-weight:600}
        .checks span{color:#c9cfd9}
        .checks li:before{content:"";width:7px;height:7px;border-radius:50%;flex:none;margin-top:6px}
        .checks .ok:before{background:var(--ok)}.checks .bad:before{background:var(--warn)}
        footer{max-width:1000px;margin:0 auto;padding:30px 24px 50px;color:#5c6472;font-size:11px}
        @media (prefers-color-scheme:light){
        :root{--bg:#f6f7f9;--card:#fff;--line:#e3e6eb;--fg:#12141a;--dim:#666e7d}
        .bar{background:#eceef2}.bar.muted i{background:#c3c9d4}
        .finding p{color:#3d4450}.evidence div{background:#f2f4f7}
        .spots li,.checks span{color:#3d4450}.tag{background:#eef0f4}}
        </style></head><body>
        """
    }
}
