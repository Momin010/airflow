import Foundation

// How a rocket is described to the preflight checker. Deliberately close to what
// you already know from OpenRocket and the Fusion model, so nothing has to be
// looked up twice.

/// How a separating joint is held together. This is the single most important
/// field in the whole spec, because it decides whether the ejection charge can
/// build pressure and whether the nose stays on during boost.
public enum JointRetention: String, Codable, Sendable, CaseIterable {
    /// Nothing holds it — the parts are simply resting together.
    case loose
    /// Held by friction alone. Unpredictable: it either separates under boost
    /// loads or refuses to separate at ejection, and you cannot tell which.
    case frictionFit
    /// Nylon shear pins sized to break at a known pressure. The correct answer.
    case shearPins
    /// Permanently bonded. Correct only for joints that must never separate.
    case glued
    /// Threaded or latched.
    case mechanical

    public var separates: Bool {
        switch self {
        case .loose, .frictionFit, .shearPins: return true
        case .glued, .mechanical: return false
        }
    }
}

/// How the recovery harness is anchored at one end.
public enum HarnessAnchor: String, Codable, Sendable, CaseIterable {
    /// No anchor at all. The part becomes a free projectile at ejection.
    case none
    /// Cord glued to the inside of the tube or nose shoulder. Weak but real.
    case glued
    /// Eyebolt or U-bolt through a bulkhead. Strong.
    case eyebolt
    /// Kevlar loop anchored around the motor mount or through the airframe.
    case throughLoop
}

public enum RecoveryDevice: String, Codable, Sendable, CaseIterable {
    case none
    case parachute
    case streamer
    case tumble
}

public enum Weather: String, Codable, Sendable, CaseIterable {
    case dry
    case humid
    case drizzle
    case rain
}

public enum FinMaterial: String, Codable, Sendable, CaseIterable {
    case balsa, plywood3mm, plywood6mm, pla, petg, abs, fibreglass, carbonFibre, aluminium

    /// Shear modulus, Pa. Flutter speed scales with the square root of this.
    public var shearModulus: Double {
        switch self {
        case .balsa:        return 0.20e9
        case .plywood3mm:   return 0.55e9
        case .plywood6mm:   return 0.62e9
        case .pla:          return 1.29e9
        case .petg:         return 0.75e9
        case .abs:          return 0.80e9
        case .fibreglass:   return 3.50e9
        case .carbonFibre:  return 5.00e9
        case .aluminium:    return 26.0e9
        }
    }

    /// Temperature at which the material starts losing stiffness, degrees C.
    public var softeningTempC: Double? {
        switch self {
        case .pla:  return 55
        case .petg: return 75
        case .abs:  return 98
        default:    return nil
        }
    }
}

public struct FinSpec: Codable, Sendable {
    public var count: Int
    public var rootChordM: Double
    public var tipChordM: Double
    /// One fin's exposed span, root to tip. Metres.
    public var semiSpanM: Double
    public var thicknessM: Double
    public var material: FinMaterial
    /// Whether the fin passes through the body wall to the motor mount.
    public var throughTheWall: Bool
    public var filleted: Bool

    public init(count: Int, rootChordM: Double, tipChordM: Double, semiSpanM: Double,
                thicknessM: Double, material: FinMaterial,
                throughTheWall: Bool = false, filleted: Bool = false) {
        self.count = count; self.rootChordM = rootChordM; self.tipChordM = tipChordM
        self.semiSpanM = semiSpanM; self.thicknessM = thicknessM; self.material = material
        self.throughTheWall = throughTheWall; self.filleted = filleted
    }

    var meanChord: Double { (rootChordM + tipChordM) / 2 }
    var aspectRatio: Double { meanChord > 0 ? semiSpanM / meanChord : 0 }
    var taperRatio: Double { rootChordM > 0 ? tipChordM / rootChordM : 0 }
    var thicknessRatio: Double { meanChord > 0 ? thicknessM / meanChord : 0 }
}

public struct MotorSpec: Codable, Sendable {
    public var designation: String
    public var totalImpulseNs: Double
    public var averageThrustN: Double
    public var burnTimeS: Double
    public var propellantMassKg: Double
    public var totalMassKg: Double
    /// Ejection delay, seconds. Nil for a motor with no ejection charge.
    public var ejectionDelayS: Double?
    /// Has the motor been kept sealed and dry since purchase?
    public var storedSealed: Bool
    /// Has this motor been rained on, dropped in wet grass, or left out overnight?
    public var exposedToMoisture: Bool

    public init(designation: String, totalImpulseNs: Double, averageThrustN: Double,
                burnTimeS: Double, propellantMassKg: Double = 0, totalMassKg: Double = 0,
                ejectionDelayS: Double? = nil, storedSealed: Bool = true,
                exposedToMoisture: Bool = false) {
        self.designation = designation; self.totalImpulseNs = totalImpulseNs
        self.averageThrustN = averageThrustN; self.burnTimeS = burnTimeS
        self.propellantMassKg = propellantMassKg; self.totalMassKg = totalMassKg
        self.ejectionDelayS = ejectionDelayS; self.storedSealed = storedSealed
        self.exposedToMoisture = exposedToMoisture
    }
}

/// The recovery system, described joint by joint. Every field here maps to
/// something that has actually destroyed a model rocket.
public struct RecoverySpec: Codable, Sendable {
    public var device: RecoveryDevice
    /// Flat diameter of the canopy, metres.
    public var canopyDiameterM: Double
    /// How the nose cone is held to the body before ejection.
    public var noseRetention: JointRetention
    /// How the fin can / motor mount section is held to the body.
    public var finCanRetention: JointRetention
    /// Where the shock cord anchors at the nose end.
    public var noseAnchor: HarnessAnchor
    /// Where the shock cord anchors at the body end.
    public var bodyAnchor: HarnessAnchor
    public var shockCordLengthM: Double
    /// Fireproof wadding or a piston between the ejection charge and the canopy.
    public var waddingPresent: Bool
    /// A vent hole is required for a barometric altimeter bay and harmful for a
    /// motor-ejection bay, so which one this is matters.
    public var ventHolePresent: Bool
    public var usesAltimeter: Bool
    public var shearPinCount: Int

    public init(device: RecoveryDevice, canopyDiameterM: Double = 0,
                noseRetention: JointRetention = .frictionFit,
                finCanRetention: JointRetention = .glued,
                noseAnchor: HarnessAnchor = .none, bodyAnchor: HarnessAnchor = .none,
                shockCordLengthM: Double = 0, waddingPresent: Bool = false,
                ventHolePresent: Bool = false, usesAltimeter: Bool = false,
                shearPinCount: Int = 0) {
        self.device = device; self.canopyDiameterM = canopyDiameterM
        self.noseRetention = noseRetention; self.finCanRetention = finCanRetention
        self.noseAnchor = noseAnchor; self.bodyAnchor = bodyAnchor
        self.shockCordLengthM = shockCordLengthM; self.waddingPresent = waddingPresent
        self.ventHolePresent = ventHolePresent; self.usesAltimeter = usesAltimeter
        self.shearPinCount = shearPinCount
    }
}

public struct LaunchSpec: Codable, Sendable {
    public var railLengthM: Double
    public var windSpeedMS: Double
    public var weather: Weather
    public var siteAltitudeM: Double
    /// Distance from the pad to the nearest person or property, metres.
    public var rangeClearanceM: Double

    public init(railLengthM: Double = 1.0, windSpeedMS: Double = 3,
                weather: Weather = .dry, siteAltitudeM: Double = 0,
                rangeClearanceM: Double = 30) {
        self.railLengthM = railLengthM; self.windSpeedMS = windSpeedMS
        self.weather = weather; self.siteAltitudeM = siteAltitudeM
        self.rangeClearanceM = rangeClearanceM
    }
}

/// The whole rocket, as far as preflight is concerned.
public struct RocketSpec: Codable, Sendable {
    public var name: String
    public var lengthM: Double
    public var bodyDiameterM: Double
    /// Mass without the motor, kg.
    public var dryMassKg: Double
    /// Centre of gravity aft of the nose tip, metres. Loaded, with the motor in.
    public var centreOfGravityM: Double
    /// Centre of pressure aft of the nose tip, metres. From OpenRocket's
    /// Barrowman calculation or from an Airflow solve at non-zero alpha.
    public var centreOfPressureM: Double?
    public var fins: FinSpec
    public var motor: MotorSpec
    public var recovery: RecoverySpec
    public var launch: LaunchSpec
    /// Drag coefficient to use for the trajectory estimate. Nil uses 0.6.
    public var dragCoefficient: Double?

    public var loadedMassKg: Double { dryMassKg + motor.totalMassKg }
    public var frontalAreaM2: Double { .pi * bodyDiameterM * bodyDiameterM / 4 }

    public init(name: String, lengthM: Double, bodyDiameterM: Double, dryMassKg: Double,
                centreOfGravityM: Double, centreOfPressureM: Double? = nil,
                fins: FinSpec, motor: MotorSpec, recovery: RecoverySpec,
                launch: LaunchSpec = LaunchSpec(), dragCoefficient: Double? = nil) {
        self.name = name; self.lengthM = lengthM; self.bodyDiameterM = bodyDiameterM
        self.dryMassKg = dryMassKg; self.centreOfGravityM = centreOfGravityM
        self.centreOfPressureM = centreOfPressureM; self.fins = fins; self.motor = motor
        self.recovery = recovery; self.launch = launch; self.dragCoefficient = dragCoefficient
    }

    /// A worked example with every field set to something sensible. Lives here so
    /// the CLI and the MCP server cannot drift apart on what a spec looks like.
    public static var template: RocketSpec {
        RocketSpec(
            name: "Hyper 3", lengthM: 0.50, bodyDiameterM: 0.050, dryMassKg: 0.120,
            centreOfGravityM: 0.28, centreOfPressureM: 0.36,
            fins: FinSpec(count: 3, rootChordM: 0.06, tipChordM: 0.03, semiSpanM: 0.05,
                          thicknessM: 0.003, material: .plywood3mm,
                          throughTheWall: false, filleted: true),
            motor: MotorSpec(designation: "C6-5", totalImpulseNs: 8.8, averageThrustN: 4.7,
                             burnTimeS: 1.85, propellantMassKg: 0.0108, totalMassKg: 0.0258,
                             ejectionDelayS: 5, storedSealed: true, exposedToMoisture: false),
            recovery: RecoverySpec(device: .parachute, canopyDiameterM: 0.35,
                                   noseRetention: .shearPins, finCanRetention: .glued,
                                   noseAnchor: .eyebolt, bodyAnchor: .throughLoop,
                                   shockCordLengthM: 1.5, waddingPresent: true,
                                   ventHolePresent: false, usesAltimeter: false,
                                   shearPinCount: 2),
            launch: LaunchSpec(railLengthM: 1.0, windSpeedMS: 3, weather: .dry,
                               siteAltitudeM: 0, rangeClearanceM: 100),
            dragCoefficient: 0.62)
    }
}
