# Composable Diagnostics: experimental developer toolkit

The developer-toolkit direction is a structured action/effect/dependency journal with independent consumers:
local inspection, replay, and eventual policy-selected OpenTelemetry output. The new products are intentionally
not API-stable. Existing ComposableOTel products remain the established production integration; there is not
yet an automatic OpenTelemetry bridge for the new journal.

| Product | Role |
| --- | --- |
| `ComposableDiagnostics` | Bounded, compiler-checked local journal, typed JSON payloads, explicit redaction, session archive, simulator mailbox protocol |
| `ComposableReplay` | Offline state history, action playback, reducer verification and strict typed dependency transcripts |
| `ComposableDiagnosticsTCA` | Root reducer recording, explicit effect and dependency wrappers, DEBUG-only restore control, replay dependency adapter |
| `ComposableInspector` | macOS executable for session import, timeline and details, gap-aware state selection, simulator screenshot preview, explicit verified local restore |

## Integrate a development store

Use a deliberately local recorder and provide explicit value-type snapshots. A metadata-only recorder does not
serialize state or action payloads. The following example is intended for a synthetic debug environment.

```swift
import ComposableArchitecture
import ComposableDiagnostics
import ComposableDiagnosticsTCA

let recorder = DiagnosticRecorder(
  configuration: .init(capturePolicy: .localSensitivePayloads)
)
let controller = DiagnosticStoreController(
  recorder: recorder, storeID: "example", allowsRestore: true
)

let store = Store(initialState: AppFeature.State()) {
  AppFeature().diagnostics(
    controller,
    actionName: { $0.diagnosticName },
    state: { $0 },
    action: { $0 },
    control: { action in
      if case let .debug(command) = action { command } else { nil }
    },
    restore: { state, restored in state = restored }
  )
}
```

State and action projections must be Codable and Sendable. The example assumes an app-owned
`diagnosticName` and `.debug(DiagnosticControl)` action; they are not inferred from arbitrary state.
For a production-sensitive app, use metadata-only or reviewed explicit projections, not an entire account's state.

```swift
return .diagnosticRun(name: "search", input: query) { send in
  let rows: [String] = try await DiagnosticDependency.call(name: "search", input: query) {
    try await searchClient.search(query)
  }
  await send(.response(rows))
}
```

The public TCA Send wrapper records actions it emits, effects have terminal status, and dependency calls record
typed inputs and results in explicitly local sensitive mode. Arbitrary custom effects cannot be universally
intercepted. Task-local causality is attached when the public reducer/Send boundary preserves context; a captured
effect emission remains in the journal even if a subsequent reducer runs in unrelated context. Raw error details
are local-sensitive only. The archive redacts sensitive values by default.

## Inspect and restore

Run `swift run ComposableInspector` on macOS 15 or newer, with Xcode selected for optional simulator controls.
Open a JSON session. Select a captured state on the timeline, inspect its values/diffs or use the simulator tab.
The inspector selects specific installed simulator UUIDs and uses documented `simctl` commands for device control
and screenshot preview. The actual simulator remains separate; the preview is not a private embedded interactive
device view. Use the Simulator app for touch interaction.

The demo's DEBUG simulator build creates a marker in its own Documents directory. The inspector verifies the
selected bundle and store, sends a typed checkpoint using the current marker nonce, and waits for a matching
receipt. A copied session or production/physical app cannot create a command target. The application must opt in
and decode the exact recorded type. No listener or network channel is installed in the demo's Release or
physical-device builds. This is a local developer tool, not a production remote-control feature.

Restore pauses the root store, invalidates the previous generation and cancels effects returned through the
instrumented root. It does **not** undo work already performed by external systems, automatically restore
`@Shared` storage or filesystem state, or guarantee cancellation of detached developer code. Only use it in
a deliberately isolated debug app with synthetic/mock dependencies. The demo provides exactly that environment.
Restore accepts only full, sensitive typed snapshots, not reduced projections. Resume starts a new generation;
recorded historical pending counts are state, not promises that the old effects are still running.

## Replay

- A timeline reconstructs captured full state snapshots without executing app code; gaps or omitted payloads
  limit what is inspectable.
- Pure reducer re-execution validates exact recorded state and action data and reports a first divergence.
- Dependency transcripts pair explicit invocation IDs and terminal events, reject missing/reordered/mismatched
  requests, and distinguish recorded failure from cancellation. The adapter admits an explicit
  `DiagnosticTranscriptProvider` and `DiagnosticDependency.withReplay` invocation: a replay failure never
  falls back to the live closure. Call `finish()` to reject unconsumed fixtures.
- Full deterministic execution of arbitrary async effect schedules, virtual clocks and streams is a follow-up.
  A recorded snapshot is not equivalent to an executable replay, and a Swift reflected type name is not a
  cross-version schema guarantee.

## Demonstration and verification

Open [DiagnosticsDemo](Examples/DiagnosticsDemo/README.md) for the counter and stale-search-response example.
The existing latest-platform CI job builds and runs the synthetic scenario, exports the actual journal, and
sends an actual restore command to the live debug store. Evidence consists of the exported synthetic session,
matching receipt and before/after simulator screenshots, only from a successful native run.

The portable core/replay/mailbox/inspector logic can be exercised without an Apple SDK. Native SwiftUI and TCA
runtime verification requires the Apple-platform job; a Linux portable test is not equivalent to a simulator
test. No production deployment or release is performed by this development work.

## Next milestones

1. Unified OTel adapter with host-reviewed payload projection, stable metadata and bounded cardinality, without
   converting local sensitive archives into network telemetry.
2. Instant event streaming as well as explicit session-file import, comparison of initial and fixed-build replay,
   controlled dependency stream/timing/cancellation fixtures, and deterministic effect scheduling.
3. Checkpoint plus patch compaction, performance/overhead budgets, stable manifest/build schema identifiers,
   and replay-to-TestStore regression test export.
