import Foundation

/// Preflight verification: the checks that catch the failures a CFD solve cannot
/// see. The recovery-chain and ejection-pressure checks exist because those are
/// exactly what went wrong on Hyper 1 and Hyper 2 — an unanchored nose cone, no
/// wadding, and a motor that had taken on water before launch.
public struct PreflightResult: Codable, Sendable {
    public var schemaVersion: String = airflowSchemaVersion
    public var rocketName: String
    public var verdict: String
    /// go, hold, or no-go.
    public var decision: String
    public var criticalCount: Int
    public var warningCount: Int
    public var findings: [Finding]
    public var performance: PerformanceEstimate
}

/// A first-order trajectory, good enough to check margins rather than to predict
/// altitude precisely. Constant thrust, constant Cd, no wind.
public struct PerformanceEstimate: Codable, Sendable {
    public var thrustToWeight: Double
    public var railExitVelocityMS: Double
    public var burnoutVelocityMS: Double
    public var maxVelocityMS: Double
    public var apogeeM: Double
    public var timeToApogeeS: Double
    public var optimalDelayS: Double
    public var descentVelocityMS: Double?
    public var stabilityCalibers: Double?
    public var finFlutterVelocityMS: Double?
    public var flutterMargin: Double?
    public var maxDynamicPressurePa: Double
    public var note: String
}

public enum Preflight {

    public static func check(_ s: RocketSpec, cfd: AirflowReport? = nil) -> PreflightResult {
        let perf = estimate(s)
        var f: [Finding] = []

        f += recoveryChain(s)
        f += ejectionPressure(s)
        f += propellant(s)
        f += stability(s, perf)
        f += structure(s, perf, cfd)
        f += launchConditions(s, perf)
        f += cfdCrossChecks(s, cfd)

        f.sort { $0.severity < $1.severity }
        let crit = f.filter { $0.severity == .critical }.count
        let warn = f.filter { $0.severity == .warning }.count

        let decision = crit > 0 ? "no-go" : (warn > 2 ? "hold" : "go")
        let verdict: String
        switch decision {
        case "no-go":
            verdict = "\(crit) critical problem\(crit == 1 ? "" : "s") found. Each one has caused a real "
                    + "model-rocket failure. Fix them before this rocket goes on a pad."
        case "hold":
            verdict = "No showstoppers, but \(warn) things are outside the range where flights usually go "
                    + "well. Worth an hour of work before launch day."
        default:
            verdict = "Nothing critical. The recovery chain, ejection path and stability margin all check out."
        }

        return PreflightResult(rocketName: s.name, verdict: verdict, decision: decision,
                               criticalCount: crit, warningCount: warn,
                               findings: f, performance: perf)
    }

    // MARK: - the recovery chain

    /// Every part that separates has to stay tied to the rest of the rocket, and
    /// the tie has to be anchored at both ends. This is the check that Hyper 2
    /// would have failed.
    private static func recoveryChain(_ s: RocketSpec) -> [Finding] {
        var out: [Finding] = []
        let r = s.recovery
        guard r.device != .none else {
            out.append(Finding(
                id: "recovery.none",
                severity: .warning,
                title: "No recovery device",
                detail: "This rocket comes down ballistic. That is a defensible choice only for a very light "
                      + "airframe on a large, empty field, and only if you have measured where it lands.",
                evidence: ["loadedMassKg": s.loadedMassKg],
                recommendation: "Add a streamer at minimum. A rocket this mass arriving nose-first carries "
                              + "enough energy to injure someone.",
                region: nil))
            return out
        }

        // The nose end.
        if r.noseAnchor == .none {
            out.append(Finding(
                id: "recovery.nose_unanchored",
                severity: .critical,
                title: "The nose cone has nothing holding it to the rocket",
                detail: "There is no anchor point for the shock cord at the nose end. At ejection the charge "
                      + "pushes the nose off and it becomes a free projectile with no drag device, falling "
                      + "from apogee under gravity. The parachute, still attached only to the body, has "
                      + "nothing pulling it out of the tube, so it usually stays packed and the body comes "
                      + "down ballistic too. This is the single most common way a model rocket destroys "
                      + "itself, and it is why the nose needs a real hard point.",
                evidence: ["shockCordLengthM": r.shockCordLengthM],
                recommendation: "Put an eyebolt through a plywood bulkhead epoxied into the nose shoulder, or "
                              + "tie a Kevlar loop around a hardwood dowel glued across the shoulder. Then "
                              + "the shock cord runs: nose eyebolt to parachute to body anchor.",
                region: nil))
        } else if r.noseAnchor == .glued {
            out.append(Finding(
                id: "recovery.nose_anchor_weak",
                severity: .warning,
                title: "The nose anchor is a glue joint, not a hard point",
                detail: "A cord glued to the inside of the nose shoulder peels under the shock load of "
                      + "ejection at speed. It usually survives the first flight and fails on a later one.",
                evidence: [:],
                recommendation: "Upgrade to an eyebolt through a bulkhead before the next flight.",
                region: nil))
        }

        // The body end.
        if r.bodyAnchor == .none {
            out.append(Finding(
                id: "recovery.body_unanchored",
                severity: .critical,
                title: "The shock cord has no anchor in the body",
                detail: "With nothing tying the harness to the airframe, ejection separates the rocket into "
                      + "loose pieces. Even if the parachute opens, it descends attached to only one of them.",
                evidence: [:],
                recommendation: "Anchor to the motor mount with a Kevlar loop, or to an eyebolt in a bulkhead. "
                              + "Anchoring to the motor mount is stronger and is the standard approach.",
                region: nil))
        }

        // The fin can.
        if r.finCanRetention.separates && r.finCanRetention != .shearPins {
            out.append(Finding(
                id: "recovery.fincan_separates",
                severity: .critical,
                title: "The fin can is not permanently attached",
                detail: "The fin can is held by \(r.finCanRetention.rawValue). This joint must never separate: "
                      + "if it does, the rocket loses all its fins in flight and immediately goes unstable. "
                      + "Only the nose (or a dedicated coupler) should be a separating joint.",
                evidence: [:],
                recommendation: "Epoxy the fin can to the body tube permanently.",
                region: nil))
        }

        // Cord length: too short and the ejection shock snaps it or the nose
        // recoils into the body.
        let minCord = s.lengthM * 3
        if r.shockCordLengthM > 0 && r.shockCordLengthM < minCord {
            out.append(Finding(
                id: "recovery.cord_short",
                severity: .warning,
                title: String(format: "Shock cord is short at %.0f cm", r.shockCordLengthM * 100),
                detail: String(format:
                    "The rule of thumb is at least three body lengths, so %.0f cm for a %.0f cm rocket. A "
                    + "short cord transfers the full ejection shock instead of absorbing it, and lets the nose "
                    + "swing back and hit the body tube.",
                    minCord * 100, s.lengthM * 100),
                evidence: ["shockCordLengthM": r.shockCordLengthM, "recommendedMinM": minCord],
                recommendation: "Use 3-4 body lengths of tubular Kevlar or nylon, with a short elastic section "
                              + "in the middle to soften the shock.",
                region: nil))
        }
        return out
    }

    // MARK: - ejection pressure

    /// Answers the question directly: does an unsecured nose cone release the
    /// ejection pressure? Yes — and it also lets the nose come off during boost.
    private static func ejectionPressure(_ s: RocketSpec) -> [Finding] {
        var out: [Finding] = []
        let r = s.recovery
        guard r.device != .none else { return out }

        switch r.noseRetention {
        case .loose:
            out.append(Finding(
                id: "ejection.nose_loose",
                severity: .critical,
                title: "A loose nose cone vents the ejection charge and can come off during boost",
                detail: "The ejection charge works by building gas pressure inside a closed volume until the "
                      + "pressure times the nose base area exceeds whatever holds the nose on. If the nose is "
                      + "only resting in place, the gas escapes past it as fast as it is produced, so the "
                      + "pressure never rises. The nose lifts off gently and the parachute is never pulled "
                      + "out of the tube. Worse, the same looseness means aerodynamic drag and motor "
                      + "vibration can pull the nose off during boost, at maximum speed, which shreds the "
                      + "parachute or tears the airframe. So the answer to whether a loose nose releases the "
                      + "pressure is yes — that is exactly what it does, and it is why the joint has to be "
                      + "both sealed and deliberately breakable.",
                evidence: ["shearPinCount": Double(r.shearPinCount)],
                recommendation: "Make the nose shoulder a snug sliding fit that seals the bore, then hold it "
                              + "with 2 nylon shear pins (2 mm nylon works for a 50 mm tube). Pins give a "
                              + "known, repeatable release pressure: sealed during boost, and gone the "
                              + "instant the charge fires.",
                region: nil))
        case .frictionFit:
            out.append(Finding(
                id: "ejection.nose_friction_only",
                severity: .warning,
                title: "Friction fit is the unpredictable middle ground",
                detail: "Friction fit can work, but the holding force changes with humidity, temperature, "
                      + "paint thickness and how many times you have assembled it. Too tight and the charge "
                      + "cannot break it free. Too loose and boost drag pulls the nose off early. You cannot "
                      + "tell which you have until the flight.",
                evidence: [:],
                recommendation: "Fit the shoulder for a light seal and add 2 nylon shear pins so the release "
                              + "pressure is set by the pins rather than by friction.",
                region: nil))
        case .glued:
            out.append(Finding(
                id: "ejection.nose_glued",
                severity: .critical,
                title: "The nose is glued on, so nothing can deploy",
                detail: "The ejection charge has no way out. Pressure builds against a sealed airframe until "
                      + "something gives — usually the body tube splits, or the motor's forward closure "
                      + "blows back through the rocket.",
                evidence: [:],
                recommendation: "This joint has to separate. Remove the glue and use shear pins.",
                region: nil))
        case .shearPins, .mechanical:
            if r.shearPinCount > 0 && r.shearPinCount < 2 {
                out.append(Finding(
                    id: "ejection.single_shear_pin",
                    severity: .warning,
                    title: "One shear pin releases unevenly",
                    detail: "A single pin makes the nose hinge around it rather than release cleanly, which "
                          + "can jam the shoulder in the tube.",
                    evidence: ["shearPinCount": Double(r.shearPinCount)],
                    recommendation: "Use 2 or 3 pins, evenly spaced around the joint.",
                    region: nil))
            }
        }

        // Wadding. Hyper 1 flew without it.
        if !r.waddingPresent && r.device == .parachute {
            out.append(Finding(
                id: "ejection.no_wadding",
                severity: .critical,
                title: "No wadding between the ejection charge and the parachute",
                detail: "The ejection charge is burning black powder: the gas leaves the motor at well over "
                      + "1000 C along with hot particles. With nothing in between, it melts holes straight "
                      + "through a nylon or mylar canopy, and the rocket comes down on a parachute full of "
                      + "holes. Wadding is a heat shield, not padding.",
                evidence: [:],
                recommendation: "Pack 3-4 loose sheets of flame-proof recovery wadding on top of the motor "
                              + "mount before the chute — enough to fill about one body diameter of length. "
                              + "A Nomex blanket or a piston is the reusable version. Never use ordinary "
                              + "paper or tissue.",
                region: nil))
        }

        // Vent holes: needed for a baro bay, harmful for a motor-ejection bay.
        if r.usesAltimeter && !r.ventHolePresent {
            out.append(Finding(
                id: "ejection.no_static_port",
                severity: .critical,
                title: "Altimeter bay has no static port",
                detail: "A sealed bay traps ground-level air, so the altimeter reads a pressure that never "
                      + "changes and either fires at the wrong time or not at all. The trapped air also "
                      + "expands as the rocket climbs and can push the nose off on its own.",
                evidence: [:],
                recommendation: "Drill 3 evenly spaced static ports around the bay. A common sizing is about "
                              + "1.5 mm total port area per litre of bay volume. Put them in a region where "
                              + "the surface pressure is close to ambient — well aft of the nose, away from "
                              + "any step or shoulder. The Airflow Cp map tells you where that is.",
                region: nil))
        }
        if !r.usesAltimeter && r.ventHolePresent {
            out.append(Finding(
                id: "ejection.vent_leaks_charge",
                severity: .warning,
                title: "A vent hole in a motor-ejection rocket leaks the charge",
                detail: "Static ports belong in a barometric altimeter bay. In a motor-ejection rocket the "
                      + "same hole bleeds off the pressure that is supposed to push the nose cone off.",
                evidence: [:],
                recommendation: "Seal the vent, or keep it if the bay is separated from the ejection volume "
                              + "by a bulkhead.",
                region: nil))
        }
        return out
    }

    // MARK: - propellant

    /// The Hyper 2 CATO. Black powder is hygroscopic: once water reaches the
    /// grain it burns unevenly, the pressure spikes past what the casing can
    /// hold, and the motor ruptures instead of thrusting.
    private static func propellant(_ s: RocketSpec) -> [Finding] {
        var out: [Finding] = []
        let m = s.motor

        if m.exposedToMoisture {
            out.append(Finding(
                id: "propellant.wet",
                severity: .critical,
                title: "This motor has been exposed to moisture — do not fly it",
                detail: "Black powder and composite propellants are hygroscopic: they pull water out of the "
                      + "air and hold it. Wet propellant does not simply fail to light. It burns unevenly, "
                      + "because the damp regions ignite late and then all at once, and the pressure spike "
                      + "goes past what the casing was designed for. The result is a CATO: the motor bursts "
                      + "instead of thrusting, inside your airframe, at the pad. This is what destroyed "
                      + "Hyper 2.",
                evidence: [:],
                recommendation: "Retire this motor. Do not try to dry it out — you cannot tell whether the "
                              + "core is dry, and the delay grain and ejection charge absorb water too. "
                              + "Store spares in a sealed box with silica gel.",
                region: nil))
        }
        if !m.storedSealed {
            out.append(Finding(
                id: "propellant.storage",
                severity: .warning,
                title: "Motors have not been stored sealed",
                detail: "Even without visible rain, weeks in humid air is enough to raise the moisture "
                      + "content of a black-powder grain measurably.",
                evidence: [:],
                recommendation: "Keep motors in a sealed container with a desiccant pack, at room temperature.",
                region: nil))
        }

        if s.launch.weather == .rain || s.launch.weather == .drizzle {
            out.append(Finding(
                id: "propellant.launch_weather",
                severity: .critical,
                title: "Do not launch in rain",
                detail: "Rain is the fastest way to get water into a motor. It reaches the nozzle throat and "
                      + "the exposed ejection charge within minutes on the pad, and the igniter leads wick "
                      + "water up into the core. A rocket that sits in drizzle for ten minutes while you "
                      + "sort out the launch controller is a rocket with a wet motor. Beyond the motor, wet "
                      + "cardboard tubes lose a large fraction of their strength, and wet recovery wadding "
                      + "stops working as a heat shield.",
                evidence: [:],
                recommendation: "Postpone. If you are already at the pad, take the motor out, bag it, and "
                              + "treat it as suspect. Keep motors and igniters in a sealed bag until the "
                              + "moment you load them.",
                region: nil))
        } else if s.launch.weather == .humid {
            out.append(Finding(
                id: "propellant.humidity",
                severity: .note,
                title: "Humid conditions — load motors last",
                detail: "Not a stop, but keep exposure short.",
                evidence: [:],
                recommendation: "Load the motor and igniter at the pad rather than at the prep table.",
                region: nil))
        }

        if let delay = m.ejectionDelayS {
            let optimal = optimalDelay(s)
            let err = delay - optimal
            if abs(err) > 1.5 {
                out.append(Finding(
                    id: "propellant.delay_mismatch",
                    severity: abs(err) > 3 ? .warning : .note,
                    title: String(format: "Ejection delay is %.1f s but apogee is at about %.1f s after burnout",
                                  delay, optimal),
                    detail: err > 0
                        ? String(format:
                            "The charge fires %.1f s late, so the rocket has started coming down and is "
                            + "already moving at speed when the chute opens. That is what zippers a body "
                            + "tube — the shock cord saws down through the wall.", err)
                        : String(format:
                            "The charge fires %.1f s early, while the rocket is still climbing fast. The "
                            + "parachute opens into high-speed air and usually tears.", -err),
                    evidence: ["delayS": delay, "optimalDelayS": optimal],
                    recommendation: err > 0
                        ? "Use a shorter delay, or drill the delay grain down if the motor type allows it."
                        : "Use a longer delay.",
                    region: nil))
            }
        }
        return out
    }

    // MARK: - stability

    private static func stability(_ s: RocketSpec, _ p: PerformanceEstimate) -> [Finding] {
        var out: [Finding] = []
        guard let cal = p.stabilityCalibers else {
            out.append(Finding(
                id: "stability.unknown",
                severity: .warning,
                title: "Stability margin is unknown",
                detail: "No centre of pressure was supplied, so the margin cannot be checked. A rocket with "
                      + "the CP ahead of the CG tumbles off the rail.",
                evidence: ["centreOfGravityM": s.centreOfGravityM],
                recommendation: "Take the CP from OpenRocket, or run an Airflow solve at 3-5 degrees angle of "
                              + "attack and read it from the integrated normal force.",
                region: nil))
            return out
        }

        if cal < 0 {
            out.append(Finding(
                id: "stability.unstable",
                severity: .critical,
                title: String(format: "Unstable: the centre of pressure is %.2f calibers ahead of the CG",
                              -cal),
                detail: "The aerodynamic force acts ahead of the centre of gravity, so any disturbance is "
                      + "amplified rather than corrected. The rocket will leave the rail and immediately "
                      + "turn broadside, then fly wherever it happens to be pointing. This is the failure "
                      + "mode that puts a rocket into a crowd.",
                evidence: ["stabilityCalibers": cal],
                recommendation: "Move mass forward (nose ballast) or move the aerodynamic force aft (bigger "
                              + "fins, or fins further back). Aim for 1.0 to 2.0 calibers.",
                region: nil))
        } else if cal < 1.0 {
            out.append(Finding(
                id: "stability.marginal",
                severity: .critical,
                title: String(format: "Stability margin is only %.2f calibers", cal),
                detail: "Below one caliber the rocket is stable in still air but has almost no authority "
                      + "against a gust. In any real wind it flies a curved, unpredictable path. One caliber "
                      + "is the accepted minimum for a reason.",
                evidence: ["stabilityCalibers": cal],
                recommendation: "Add nose ballast or increase fin area until the margin is at least 1.0, "
                              + "ideally 1.5.",
                region: nil))
        } else if cal > 3.0 {
            out.append(Finding(
                id: "stability.overstable",
                severity: .warning,
                title: String(format: "Overstable at %.2f calibers", cal),
                detail: String(format:
                    "A very large margin makes the rocket weathercock: it turns hard into the wind as soon as "
                    + "it leaves the rail and then climbs along that tilted path, losing altitude and landing "
                    + "far upwind. With %.0f m/s of wind that drift is significant.",
                    s.launch.windSpeedMS),
                evidence: ["stabilityCalibers": cal, "windSpeedMS": s.launch.windSpeedMS],
                recommendation: "Reduce fin area or move mass aft to bring the margin toward 1.5-2.0.",
                region: nil))
        } else {
            out.append(Finding(
                id: "stability.good",
                severity: .good,
                title: String(format: "Stability margin %.2f calibers", cal),
                detail: "In the 1.0 to 3.0 range where model rockets fly straight without weathercocking.",
                evidence: ["stabilityCalibers": cal],
                recommendation: "Nothing to change. Recheck if you change the motor, since a heavier motor "
                              + "moves the CG aft and shrinks this margin.",
                region: nil))
        }
        return out
    }

    // MARK: - structure

    private static func structure(_ s: RocketSpec, _ p: PerformanceEstimate,
                                  _ cfd: AirflowReport?) -> [Finding] {
        var out: [Finding] = []

        if let vf = p.finFlutterVelocityMS, let margin = p.flutterMargin {
            if margin < 1.0 {
                out.append(Finding(
                    id: "structure.flutter",
                    severity: .critical,
                    title: String(format: "Fins flutter below max speed: %.0f m/s flutter, %.0f m/s flight",
                                  vf, p.maxVelocityMS),
                    detail: String(format:
                        "Flutter is a resonance between the fin's bending stiffness and the air loads on it. "
                        + "Past the flutter speed the oscillation grows with every cycle and the fin fails in "
                        + "well under a second — usually it simply departs the rocket. %@ fins %.1f mm thick "
                        + "with a %.0f mm mean chord give an aspect ratio of %.2f and a thickness ratio of "
                        + "%.3f, which is what sets the limit here.",
                        s.fins.material.rawValue, s.fins.thicknessM * 1000,
                        s.fins.meanChord * 1000, s.fins.aspectRatio, s.fins.thicknessRatio),
                    evidence: ["flutterVelocityMS": vf, "maxVelocityMS": p.maxVelocityMS,
                               "margin": margin, "thicknessRatio": s.fins.thicknessRatio,
                               "aspectRatio": s.fins.aspectRatio],
                    recommendation: "Thickness helps most — flutter speed goes with the 1.5 power of the "
                                  + "thickness ratio, so going from 3 mm to 4 mm buys about 30%. Otherwise "
                                  + "use a stiffer material, or shorten the span.",
                    region: nil))
            } else if margin < 1.5 {
                out.append(Finding(
                    id: "structure.flutter_margin",
                    severity: .warning,
                    title: String(format: "Only %.0f%% flutter margin", (margin - 1) * 100),
                    detail: String(format: "Flutter speed %.0f m/s against a peak flight speed of %.0f m/s. "
                                   + "The flutter estimate itself is good to maybe 20%%, so this is inside "
                                   + "the error bar.", vf, p.maxVelocityMS),
                    evidence: ["flutterVelocityMS": vf, "maxVelocityMS": p.maxVelocityMS, "margin": margin],
                    recommendation: "Add 1 mm of fin thickness, or accept the risk knowingly on a test flight.",
                    region: nil))
            }
        }

        if !s.fins.throughTheWall && !s.fins.filleted {
            out.append(Finding(
                id: "structure.fin_joint",
                severity: .warning,
                title: "Fins are surface-mounted with no fillets",
                detail: "A butt joint between a flat fin root and a curved tube touches along a line, not an "
                      + "area. The whole aerodynamic load on the fin, plus the landing impact, goes through "
                      + "that line. Fillets spread the load and roughly double the joint strength for a few "
                      + "grams of epoxy.",
                evidence: [:],
                recommendation: "Add epoxy fillets along both sides of every fin root. Through-the-wall tabs "
                              + "into the motor mount are stronger still and worth it on anything you plan "
                              + "to fly repeatedly.",
                region: nil))
        }

        if let soft = s.fins.material.softeningTempC {
            out.append(Finding(
                id: "structure.printed_fins_heat",
                severity: .note,
                title: String(format: "%@ fins soften around %.0f C",
                              s.fins.material.rawValue.uppercased(), soft),
                detail: String(format:
                    "Aerodynamic heating is not the problem — at %.0f m/s the air only warms the skin by about "
                    + "a degree. The real risk is a black rocket sitting in the sun on the pad, or heat "
                    + "conducting from the motor casing into the fin can.",
                    p.maxVelocityMS),
                evidence: ["softeningTempC": soft],
                recommendation: "Keep it shaded before launch, and make sure the motor mount does not touch "
                              + "printed structure directly.",
                region: nil))
        }

        let q = p.maxDynamicPressurePa
        if q > 3000 {
            out.append(Finding(
                id: "structure.dynamic_pressure",
                severity: .note,
                title: String(format: "Peak dynamic pressure %.0f Pa", q),
                detail: String(format:
                    "At %.0f m/s the air puts about %.0f Pa on any forward-facing surface. Across the %.0f mm "
                    + "nose that is roughly %.1f N of steady load, which the nose shoulder joint has to carry.",
                    p.maxVelocityMS, q, s.bodyDiameterM * 1000, q * s.frontalAreaM2),
                evidence: ["maxDynamicPressurePa": q, "noseLoadN": q * s.frontalAreaM2],
                recommendation: "No action if the shoulder is a good fit; worth remembering if the nose is "
                              + "printed thin.",
                region: nil))
        }
        return out
    }

    // MARK: - launch conditions

    private static func launchConditions(_ s: RocketSpec, _ p: PerformanceEstimate) -> [Finding] {
        var out: [Finding] = []

        if p.thrustToWeight < 5 {
            out.append(Finding(
                id: "launch.thrust_to_weight",
                severity: p.thrustToWeight < 3 ? .critical : .warning,
                title: String(format: "Thrust-to-weight is only %.1f:1", p.thrustToWeight),
                detail: String(format:
                    "%.1f N of average thrust lifting %.0f g. Below about 5:1 the rocket leaves the rail slowly, "
                    + "and a slow rocket has almost no aerodynamic authority — the fins need airspeed to work. "
                    + "Below 3:1 it can tip over on the rail.",
                    s.motor.averageThrustN, s.loadedMassKg * 1000),
                evidence: ["thrustToWeight": p.thrustToWeight, "averageThrustN": s.motor.averageThrustN,
                           "loadedMassKg": s.loadedMassKg],
                recommendation: "Use a motor with more average thrust, or take mass out. 5:1 is the usual "
                              + "minimum and 10:1 is comfortable.",
                region: nil))
        }

        let needed = max(15.0, s.launch.windSpeedMS * 4)
        if p.railExitVelocityMS < needed {
            out.append(Finding(
                id: "launch.rail_exit",
                severity: p.railExitVelocityMS < needed * 0.7 ? .critical : .warning,
                title: String(format: "Rail exit speed %.1f m/s is too low", p.railExitVelocityMS),
                detail: String(format:
                    "Off a %.1f m rail the rocket is doing %.1f m/s. With %.0f m/s of wind it needs at least "
                    + "%.0f m/s — about four times the wind speed — for the fins to hold it straight. Below "
                    + "that the wind sets the initial direction, not the rail.",
                    s.launch.railLengthM, p.railExitVelocityMS, s.launch.windSpeedMS, needed),
                evidence: ["railExitVelocityMS": p.railExitVelocityMS, "requiredMS": needed,
                           "railLengthM": s.launch.railLengthM, "windSpeedMS": s.launch.windSpeedMS],
                recommendation: "Use a longer rail, a punchier motor, or wait for calmer air.",
                region: nil))
        }

        if let vd = p.descentVelocityMS {
            if vd > 7 {
                out.append(Finding(
                    id: "launch.descent_fast",
                    severity: vd > 10 ? .warning : .note,
                    title: String(format: "Descent at %.1f m/s is hard on the airframe", vd),
                    detail: String(format:
                        "A %.0f cm canopy under %.0f g comes down at %.1f m/s. Above about 7 m/s landings "
                        + "start breaking fins and cracking printed parts.",
                        s.recovery.canopyDiameterM * 100, s.loadedMassKg * 1000, vd),
                    evidence: ["descentVelocityMS": vd, "canopyDiameterM": s.recovery.canopyDiameterM],
                    recommendation: "A larger canopy. Descent speed scales with the inverse of canopy "
                                  + "diameter, so going from 30 cm to 45 cm cuts it by a third.",
                    region: nil))
            } else if vd < 2.5 {
                out.append(Finding(
                    id: "launch.descent_slow",
                    severity: .note,
                    title: String(format: "Descent at %.1f m/s will drift a long way", vd),
                    detail: String(format: "Gentle on the rocket, but at %.0f m/s of wind it drifts roughly "
                                   + "%.0f m for every 100 m of altitude.",
                                   s.launch.windSpeedMS, s.launch.windSpeedMS / vd * 100),
                    evidence: ["descentVelocityMS": vd],
                    recommendation: "Fine on a big field. Consider a smaller canopy or dual deploy if you "
                                  + "keep losing rockets downwind.",
                    region: nil))
            }
        }

        // Range safety, scaled to how far the thing can actually go.
        let reach = p.apogeeM
        if s.launch.rangeClearanceM < reach * 0.5 {
            out.append(Finding(
                id: "launch.clearance",
                severity: .warning,
                title: String(format: "Only %.0f m of clearance for a rocket that reaches %.0f m",
                              s.launch.rangeClearanceM, reach),
                detail: "An unstable flight or an early ejection can put the rocket anywhere within roughly "
                      + "its own apogee distance of the pad. The usual rule is clearance of at least "
                      + "half the expected altitude, more in wind.",
                evidence: ["rangeClearanceM": s.launch.rangeClearanceM, "apogeeM": reach],
                recommendation: "Move the pad, or point it away from everything and everyone — which is what "
                              + "saved Hyper 1.",
                region: nil))
        }
        return out
    }

    // MARK: - CFD cross-checks

    private static func cfdCrossChecks(_ s: RocketSpec, _ cfd: AirflowReport?) -> [Finding] {
        guard let c = cfd else { return [] }
        var out: [Finding] = []

        // Does the trajectory assume a drag coefficient the solve disagrees with?
        let assumed = s.dragCoefficient ?? 0.6
        let solved = c.forces.dragCoefficientExternalOnly
        if abs(assumed - solved) / max(solved, 1e-6) > 0.25 {
            out.append(Finding(
                id: "cfd.cd_mismatch",
                severity: .warning,
                title: String(format: "Trajectory assumes Cd %.2f but the solve gives %.2f", assumed, solved),
                detail: String(format:
                    "Altitude scales roughly with the inverse of Cd, so a %.0f%% error in drag is a similar "
                    + "error in apogee — and apogee timing is what sets the ejection delay. Getting this "
                    + "wrong is how you end up firing the charge on the way down.",
                    abs(assumed - solved) / solved * 100),
                evidence: ["assumedCd": assumed, "solvedCd": solved],
                recommendation: "Put the solved Cd into the trajectory and recheck the optimal delay.",
                region: nil))
        }

        // Fin suction found by the solve is a direct argument about the fin bond.
        if let peak = c.pressure.suctionPeaks.first(where: { $0.region == Region.fins.rawValue }),
           peak.value < -1.0, !s.fins.filleted {
            let pa = -peak.value * c.conditions.dynamicPressure
            out.append(Finding(
                id: "cfd.fin_suction_unfilleted",
                severity: .warning,
                title: "The solve found strong fin suction and these fins have no fillets",
                detail: String(format:
                    "Cp %.2f on the fins means %.0f Pa pulling the fin surface outward at %.0f m/s. That load "
                    + "peels an unfilleted root joint from the outside in.",
                    peak.value, pa, c.conditions.speed),
                evidence: ["finCp": peak.value, "suctionPa": pa],
                recommendation: "Fillet both sides of every fin root before flying this design.",
                region: Region.fins.rawValue))
        }

        // Body separation means a static port placed there would read nonsense.
        if s.recovery.usesAltimeter,
           let onset = c.separation.onsetStationFraction,
           (c.separation.byRegion[Region.body.rawValue] ?? 0) > 0.05 {
            out.append(Finding(
                id: "cfd.static_port_placement",
                severity: .note,
                title: "Keep the altimeter static ports out of the separated region",
                detail: String(format:
                    "The solve shows the flow separating from about %.0f%% of body length aft. Pressure inside "
                    + "a separated region is unsteady and does not track ambient, so an altimeter reading it "
                    + "sees noise instead of altitude.",
                    onset * 100),
                evidence: ["separationOnsetFraction": onset],
                recommendation: String(format: "Put the ports forward of %.0f%% of body length, in attached "
                                       + "flow where the surface Cp is closest to zero.", onset * 100),
                region: Region.body.rawValue))
        }
        return out
    }

    // MARK: - first-order trajectory

    /// Constant thrust, constant Cd, no wind. Good to maybe 15% on apogee, which
    /// is plenty for checking margins — and margins are all this is used for.
    public static func estimate(_ s: RocketSpec) -> PerformanceEstimate {
        let atmo = Atmosphere(altitude: s.launch.siteAltitudeM)
        let g = 9.80665
        let m = s.loadedMassKg
        let cd = s.dragCoefficient ?? 0.6
        let A = s.frontalAreaM2
        let k = 0.5 * atmo.density * cd * A          // drag = k v^2
        let T = s.motor.averageThrustN
        let tw = T / (m * g)

        // Rail exit: integrate thrust minus weight minus drag over the rail.
        var v = 0.0, x = 0.0
        let dt = 0.0005
        var railExit = 0.0
        var t = 0.0
        var mass = m
        let mdot = s.motor.burnTimeS > 0 ? s.motor.propellantMassKg / s.motor.burnTimeS : 0
        while t < s.motor.burnTimeS {
            let drag = k * v * v
            let a = (T - drag) / max(mass, 1e-6) - g
            v += a * dt; x += v * dt; t += dt
            mass = max(m - mdot * t, m - s.motor.propellantMassKg)
            if railExit == 0 && x >= s.launch.railLengthM { railExit = v }
        }
        let burnout = v
        if railExit == 0 { railExit = v }         // rail longer than the burn

        // Coast to apogee.
        var maxV = burnout
        var alt = x
        var coast = 0.0
        while v > 0 && coast < 60 {
            let drag = k * v * v
            let a = -drag / max(mass, 1e-6) - g
            v += a * dt; alt += v * dt; coast += dt
            maxV = max(maxV, v)
        }

        // Fin flutter, the standard NACA-derived model used in amateur rocketry.
        var flutter: Double? = nil
        let f = s.fins
        if f.thicknessRatio > 0 && f.aspectRatio > 0 {
            let G = f.material.shearModulus
            let P = atmo.pressure
            let AR = f.aspectRatio
            let lambda = f.taperRatio
            let tc = f.thicknessRatio
            let denom = (1.337 * pow(AR, 3) * P * (lambda + 1))
                      / (2 * (AR + 2) * pow(tc, 3))
            if denom > 0 { flutter = atmo.soundSpeed * (G / denom).squareRoot() }
        }

        // Descent under the canopy: Cd about 1.5 for a round chute.
        var descent: Double? = nil
        if s.recovery.device == .parachute && s.recovery.canopyDiameterM > 0 {
            let Ac = .pi * pow(s.recovery.canopyDiameterM, 2) / 4
            descent = (2 * s.dryMassKg * g / (atmo.density * 1.5 * Ac)).squareRoot()
        } else if s.recovery.device == .streamer {
            descent = 12.0     // streamers are only a partial brake
        }

        var calibers: Double? = nil
        if let cp = s.centreOfPressureM, s.bodyDiameterM > 0 {
            calibers = (cp - s.centreOfGravityM) / s.bodyDiameterM
        }

        return PerformanceEstimate(
            thrustToWeight: tw,
            railExitVelocityMS: railExit,
            burnoutVelocityMS: burnout,
            maxVelocityMS: maxV,
            apogeeM: alt,
            timeToApogeeS: s.motor.burnTimeS + coast,
            optimalDelayS: coast,
            descentVelocityMS: descent,
            stabilityCalibers: calibers,
            finFlutterVelocityMS: flutter,
            flutterMargin: flutter.map { $0 / max(maxV, 1e-6) },
            maxDynamicPressurePa: 0.5 * atmo.density * maxV * maxV,
            note: "Constant average thrust, constant Cd \(String(format: "%.2f", cd)), no wind. "
                + "Apogee is good to roughly 15%; the margins it feeds are what matter.")
    }

    private static func optimalDelay(_ s: RocketSpec) -> Double {
        estimate(s).optimalDelayS
    }
}
