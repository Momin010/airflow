// swift-tools-version: 6.0
import PackageDescription

// Swift 5 language mode: this is a graphics/IO app with shared mutable render state,
// strict concurrency buys nothing here and costs a lot of ceremony.
let mode: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "Airflow",
    platforms: [.macOS(.v14)],
    targets: [
        // Reads OpenFOAM cases: mesh, fields, streamlines.
        .target(name: "FoamKit", swiftSettings: mode),
        // Turns a solved case into structured engineering findings, and drives
        // OpenFOAM to produce one from an STL.
        .target(name: "AirflowCore", dependencies: ["FoamKit"], swiftSettings: mode),
        // Parser validation.
        .executableTarget(name: "foamprobe", dependencies: ["FoamKit"], swiftSettings: mode),
        // The whole pipeline from a terminal.
        .executableTarget(name: "airflow-cli", dependencies: ["AirflowCore"], swiftSettings: mode),
        // The same pipeline exposed to Claude Code over MCP.
        .executableTarget(name: "airflow-mcp", dependencies: ["AirflowCore"], swiftSettings: mode),
        // The Metal viewer.
        .executableTarget(name: "Airflow", dependencies: ["FoamKit", "AirflowCore"], swiftSettings: mode),
    ]
)
