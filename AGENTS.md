# Working on Swiftal

Read [ROADMAP.md](ROADMAP.md) when planning features, changing public APIs or
evaluating release readiness. It defines the 1.0 goals and acceptance criteria.
Use the [API manual](Sources/Swiftal/Swiftal.docc/Swiftal.md) for current behavior.

- For public API changes, check the types exposed through `import Swiftal` and
  the individual library products. Document any migration a client needs.
- For rendering or input changes, use the relevant HUD, Notes or Orbit scenario
  in the roadmap. State which checks ran and which still need hardware.
- Keep app-specific effects in clients and follow the [reuse guidelines](README.md#reusable-effect-apis)
  and [release order](README.md#release-order).
- Use Swift Concurrency only: no locks, no Dispatch, no `Thread` or run loops. Confine state to an
  actor or the main actor. `LockLintTests` fails on a new use and only lets the existing counts fall.
  Two files are exceptions: `RenderThread.swift` (one thread for each view) and `GPUDataStream.swift` (atomics).
