import Foundation

/// Compact views of a report.
///
/// The full report is a few hundred kilobytes of JSON. Handing that to a language
/// model burns the context window on numbers it did not ask for, so the MCP
/// surface is built from these instead and the full document stays available for
/// when it is actually wanted.
public struct ReportSummary: Codable, Sendable {
    public var caseName: String
    public var caseDir: String
    public var time: String
    public var cellCount: Int
    public var speedMS: Double
    public var mach: Double
    public var reynolds: Double
    public var lengthMM: Double
    public var bodyDiameterMM: Double
    public var dragCoefficient: Double
    public var dragCoefficientExternalOnly: Double
    public var dragNewtons: Double
    public var pressureDragPercent: Double
    public var frictionDragPercent: Double
    public var trustGrade: String
    public var dragUncertaintyPercent: Double
    public var trustSummary: String
    public var criticalFindings: Int
    public var warningFindings: Int
    /// One line per region, ordered by how much drag it costs.
    public var dragByRegion: [String]
    public var topFindings: [String]
    public var separationDetail: String
    public var thermalVerdict: String
    public var boundaryLayerVerdict: String
    public var stabilityNote: String

    public init(_ r: AirflowReport) {
        caseName = r.caseInfo.name
        caseDir = r.caseInfo.path
        time = r.caseInfo.time
        cellCount = r.caseInfo.cellCount
        speedMS = r.conditions.speed
        mach = r.mach
        reynolds = r.reynoldsNumber
        lengthMM = r.geometry.lengthM * 1000
        bodyDiameterMM = r.geometry.bodyDiameterM * 1000
        dragCoefficient = r.forces.dragCoefficient
        dragCoefficientExternalOnly = r.forces.dragCoefficientExternalOnly
        dragNewtons = r.forces.dragNewtons
        pressureDragPercent = r.forces.pressureDragShare * 100
        frictionDragPercent = r.forces.viscousDragShare * 100
        trustGrade = r.trust.grade
        dragUncertaintyPercent = r.trust.dragUncertainty * 100
        trustSummary = r.trust.summary
        criticalFindings = r.findings.filter { $0.severity == .critical }.count
        warningFindings = r.findings.filter { $0.severity == .warning }.count
        dragByRegion = r.forces.byRegion.map {
            String(format: "%@: Cd %.4f, %.2f N (%.0f%% of drag; %.0f%% pressure)",
                   $0.label, $0.dragCoefficient, $0.dragNewtons,
                   $0.shareOfTotalDrag * 100,
                   $0.dragNewtons != 0 ? $0.pressureDragNewtons / $0.dragNewtons * 100 : 0)
        }
        topFindings = r.findings.prefix(6).map {
            "[\($0.severity.rawValue)] \($0.title)"
        }
        separationDetail = r.separation.detail
        thermalVerdict = r.thermal.verdict
        boundaryLayerVerdict = r.boundaryLayer.verdict
        stabilityNote = r.stability.note
    }
}

/// Everything measured about one region, gathered from the four analyses that
/// each report it separately.
public struct RegionDetail: Codable, Sendable {
    public var region: String
    public var label: String
    public var faceCount: Int
    public var wettedAreaCM2: Double
    public var areaSharePercent: Double
    public var forces: RegionForces?
    public var friction: RegionFriction?
    public var pressure: RegionPressure?
    public var thermal: RegionThermal?
    public var separatedAreaPercent: Double
    public var hotspots: [Hotspot]
    public var findings: [Finding]

    public init?(_ r: AirflowReport, region: String) {
        guard let f = r.forces.byRegion.first(where: { $0.region == region }) else { return nil }
        self.region = region
        label = f.label
        faceCount = f.faceCount
        wettedAreaCM2 = f.wettedArea * 1e4
        areaSharePercent = r.geometry.wettedAreaM2 > 0
            ? f.wettedArea / r.geometry.wettedAreaM2 * 100 : 0
        forces = f
        friction = r.friction.byRegion.first { $0.region == region }
        pressure = r.pressure.byRegion.first { $0.region == region }
        thermal = r.thermal.byRegion.first { $0.region == region }
        separatedAreaPercent = (r.separation.byRegion[region] ?? 0) * 100
        hotspots = (r.friction.hotspots + r.pressure.suctionPeaks + r.thermal.hotspots)
            .filter { $0.region == region }
        findings = r.findings.filter { $0.region == region }
    }
}
