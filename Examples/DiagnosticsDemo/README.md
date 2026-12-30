# Diagnostics Demo

A small iPhone/iPad simulator app using a real TCA Store and the diagnostics
package through public reducer APIs. It never connects to a network service
or uses personal data.

Open `DiagnosticsDemo.xcodeproj` in Xcode, choose an iOS 18+ simulator and run
the shared DiagnosticsDemo scheme (Debug). The app depends on the repository
root's local package; no package checkout copies are needed. Xcode resolves
the same public package dependencies as the root project.

For compile-only verification on a Mac:

```sh
xcodebuild -project Examples/DiagnosticsDemo/DiagnosticsDemo.xcodeproj \
  -scheme DiagnosticsDemo -configuration Debug \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

Reproduce the counterexample: send Search A, then Search B immediately.
B's response arrives first (250 ms) while A takes 2 seconds. The selected
query remains B but A overwrites its results; the UI visibly marks the stale
response. This is intentional, not a production search implementation.

## Record, export, and restore

1. Increment or decrement the counter and send the two search requests.
2. Watch events appear in the timeline: reducer actions/transitions, explicitly
   instrumented effects and dependency requests/results. The orange stale-state
   indicator illustrates why recording just actions cannot explain every race.
3. Tap Pause, then select Restore this state on a prior checkpoint/transition.
   Restoration cancels current wrapped effects and restores the typed state
   exactly. A restored pending count is historical and doesn't restart any
   canceled work; this is state restoration, not effect execution.
4. Resume to admit new app actions, or Export JSON to save the local archive
   for the inspector. The demo deliberately enables local-sensitive payload
   capture because every input/state is synthetic. No payloads leave the app
   unless you explicitly save the export via the system file exporter.

The app is intentionally an example rather than a production feature. The
Debug build enables restoration; Release does not.

## Optional live simulator control (Debug only)

The demo publishes a fresh, nonce-bound control marker in its simulator app
container under `Documents/ComposableDiagnosticsControl`. The inspector can
address the running demo Store via that local mailbox. Pause, restore, and
resume commands are routed through the actual diagnostic reducer. A restore
must decode as the demo's typed state and is acknowledged only after the Store
matches that state and is paused. No network listener or live dependency calls
are involved. The mailbox is not compiled into Release or physical-device builds.

For native CI, launch this **Debug simulator app** with the explicit argument
`-DiagnosticsDemoSmoke`. It uses the ordinary TCA Store to increment twice,
start query A and then B 100 ms later, and verifies the intentionally stale
result after 2.3 seconds. Only if the counter, selected query, returned query,
result values, and pending count all match does it atomically create
`Documents/diagnostics-smoke.json` containing the full synthetic session.
The old fixed smoke artifact is removed first, so a failed run cannot reuse
a stale proof file. The inspector can then restore a selected checkpoint
through the mailbox; the smoke argument itself never restores state.
