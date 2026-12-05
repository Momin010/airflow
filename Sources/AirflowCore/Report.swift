import Foundation

// The versioned wire format. Everything the MCP server hands to Claude, the CLI
// prints, and the HTML report renders comes from these structs — one schema, so
// a field only ever means one thing.

public let airflowSchemaVersion = "1.0"

public struct Vec3: Codable, Sendable {
    public var x, y, z: Double
    public init(_ x: Double, _ y: Double, _ z: Double) { self.x = x; self.y = y; self.z = z }
}

public enum Severity: String, Codable, Sendable, Comparable {
    case critical, warning, note, good

    var rank: Int {
        switch self {
        case .critical: return 0
        case .warning:  return 1
        case .note:     return 2
        case .good:     return 3
        }
    }
    public static func < (a: Severity, b: Severity) -> Bool { a.rank < b.rank }
}

/// One actionable thing the analysis found. The whole point of the pipeline:
/// not a colour picture, a list of things to change.
public struct Finding: Codable, Sendable {
    public var id: String
    public var severity: Severity
    public var title: String
    /// What the data says.
    public var detail: String
    /// The numbers it says it with, so the claim can be checked.
    public var evidence: [String: Double]
    /// What to do about it.
    public var recommendation: String
    public var region: String?
}

public struct RegionForces: Codable, Sendable {
    public var region: String
    public var label: String
    public var faceCount: Int
    public var wettedArea: Double          // m^2
    public var dragNewtons: Double
    public var dragCoefficient: Double     // referenced to the body frontal area
    public var pressureDragNewtons: Double
    public var viscousDragNewtons: Double
    public var shareOfTotalDrag: Double    // 0..1
}

public struct RegionFriction: Codable, Sendable {
    public var region: String
    public var label: String
    public var shearMeanPa: Double
    public var shearP95Pa: Double
    public var shearMaxPa: Double
    public var skinFrictionMean: Double    // Cf
    /// Rate the flow does work against this region, W. Where the energy goes.
    public var frictionPowerWatts: Double
}

public struct RegionPressure: Codable, Sendable {
    public var region: String
    public var label: String
    public var cpMean: Double
    public var cpMin: Double
    public var cpMax: Double
    public var gaugePressureMinPa: Double
    public var gaugePressureMaxPa: Double
}

public struct RegionThermal: Codable, Sendable {
    public var region: String
    public var label: String
    /// Convective film coefficient, W/(m^2.K), from the Chilton-Colburn analogy.
    public var filmCoefficient: Double
    /// Aerodynamic heating of the skin above ambient, K. Tiny at these speeds.
    public var adiabaticWallRiseK: Double
    public var note: String
}

public struct Hotspot: Codable, Sendable {
    public var rank: Int
    public var region: String
    public var position: Vec3
    /// Fraction of body length aft of the nose tip, 0..1.
    public var stationFraction: Double
    public var stationMetres: Double
    public var value: Double
    public var unit: String
    public var detail: String
}

public struct TrustCheck: Codable, Sendable {
    public var id: String
    public var passed: Bool
    public var severity: Severity
    public var detail: String
    public var value: Double?
}

public struct Trust: Codable, Sendable {
    /// A..D. A is "quote this number", D is "the shape of the answer only".
    public var grade: String
    public var score: Double               // 0..1
    /// Honest error bar on the drag coefficient, fractional.
    public var dragUncertainty: Double
    public var checks: [TrustCheck]
    public var summary: String
}

public struct ForceSummary: Codable, Sendable {
    public var dragCoefficient: Double
    public var dragNewtons: Double
    /// Drag with interior (mesh-leak) faces removed. When the STL is not closed
    /// this is the more physical number, because a real rocket has no airflow
    /// inside it pushing on its inner walls.
    public var dragCoefficientExternalOnly: Double
    public var interiorDragContribution: Double
    public var pressureDragShare: Double   // 0..1
    public var viscousDragShare: Double
    public var liftCoefficient: Double
    public var sideCoefficient: Double
    public var pitchingMomentCoefficient: Double
    public var momentReferencePoint: Vec3
    public var byRegion: [RegionForces]
    /// Coefficients the solver itself reported, when a forceCoeffs log exists.
    public var solverReportedCd: Double?
    public var solverReportedCl: Double?
    public var integrationAgreement: Double?   // |ours - solver| / solver
}

public struct FrictionSummary: Codable, Sendable {
    public var shearMeanPa: Double
    public var shearMaxPa: Double
    public var skinFrictionMean: Double
    public var totalFrictionPowerWatts: Double
    public var byRegion: [RegionFriction]
    public var hotspots: [Hotspot]
}

public struct PressureSummary: Codable, Sendable {
    public var cpMin: Double
    public var cpMax: Double
    public var stagnation: Hotspot?
    public var suctionPeaks: [Hotspot]
    public var baseCpMean: Double?
    public var baseDragShare: Double?
    public var byRegion: [RegionPressure]
}

public struct ThermalSummary: Codable, Sendable {
    public var stagnationTemperatureRiseK: Double
    public var recoveryTemperatureK: Double
    public var filmCoefficientMean: Double
    public var filmCoefficientMax: Double
    public var byRegion: [RegionThermal]
    public var hotspots: [Hotspot]
    public var verdict: String
}

public struct SeparationSummary: Codable, Sendable {
    public var separatedAreaFraction: Double
    public var onsetStationFraction: Double?
    public var onsetStationMetres: Double?
    public var reattaches: Bool
    public var byRegion: [String: Double]   // region -> separated area fraction
    public var detail: String
}

public struct BoundaryLayerSummary: Codable, Sendable {
    public var yPlusMin: Double
    public var yPlusMean: Double
    public var yPlusMax: Double
    public var fractionInBufferLayer: Double   // 5 < y+ < 30, where wall functions are worst
    public var fractionResolved: Double        // y+ < 5
    public var fractionLogLayer: Double        // 30 <= y+ <= 300
    public var verdict: String
}

public struct StabilitySummary: Codable, Sendable {
    public var angleOfAttackDeg: Double
    public var normalForceCoefficient: Double
    public var centreOfPressureFromNoseM: Double?
    public var centreOfPressureCalibers: Double?
    public var note: String
}

public struct GeometrySummary: Codable, Sendable {
    public var lengthM: Double
    public var maxDiameterM: Double
    public var bodyDiameterM: Double
    public var noseLengthM: Double
    public var finSpanStartM: Double
    public var finSpanEndM: Double
    public var finenessRatio: Double
    public var wettedAreaM2: Double
    public var frontalAreaM2: Double
    public var regionAreaFractions: [String: Double]
}

public struct CaseInfo: Codable, Sendable {
    public var name: String
    public var path: String
    public var time: String
    public var cellCount: Int
    public var wallFaceCount: Int
    public var patch: String
    public var solver: String
    public var generatedAt: String
}

/// The whole analysis, one object.
public struct AirflowReport: Codable, Sendable {
    public var schemaVersion: String = airflowSchemaVersion
    public var caseInfo: CaseInfo
    public var conditions: FlowConditions
    public var reynoldsNumber: Double
    public var mach: Double
    public var geometry: GeometrySummary
    public var forces: ForceSummary
    public var friction: FrictionSummary
    public var pressure: PressureSummary
    public var thermal: ThermalSummary
    public var separation: SeparationSummary
    public var boundaryLayer: BoundaryLayerSummary
    public var stability: StabilitySummary
    public var trust: Trust
    /// Ranked most severe first.
    public var findings: [Finding]

    public func json(pretty: Bool = true) throws -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return String(decoding: try enc.encode(self), as: UTF8.self)
    }
}
