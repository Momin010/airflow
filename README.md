# Airflow

Rocket CFD from an STL to numbers you can act on. Airflow builds an OpenFOAM case from the STL, runs it, reads the results back and turns them into findings: drag, centre of pressure, surface pressure and friction, hotspots.

It also runs a preflight check for the things CFD can't see: stability margin, fin flutter, rail exit speed, recovery harness and ejection pressure.

Swift package:
- `FoamKit` reads OpenFOAM meshes and fields
- `AirflowCore` builds cases, drives the solver, analyses results and runs preflight
- `Airflow` is a Metal viewer for macOS
- `airflow-cli`, `airflow-mcp` and `foamprobe` are the command line, MCP server and a field probe

Checked on a real case: its own surface force integration matches OpenFOAM's `forceCoeffs` to 0.005%.

```
swift build -c release
```

Needs OpenFOAM installed for solving.
