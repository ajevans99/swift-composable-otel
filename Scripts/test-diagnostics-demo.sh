#!/usr/bin/env bash
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repository_root"
artifacts="${DIAGNOSTICS_SMOKE_OUTPUT:-$(mktemp -d)}"
derived="${DIAGNOSTICS_SMOKE_DERIVED_DATA:-$(mktemp -d)}"
mkdir -p "$artifacts"

bundle="us.atlasapps.DiagnosticsDemo"
device="$(xcrun simctl list devices available --json | /usr/bin/python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
for runtime in sorted(devices, reverse=True):
    for device in devices[runtime]:
        if device.get("isAvailable") and device["name"].startswith("iPhone"):
            print(device["udid"])
            raise SystemExit(0)
raise SystemExit("No available iPhone simulator")
')"

# Xcode can offer arm64 and x86_64 destinations for the same simulator UUID.
# Select the native simulator destination explicitly, but do not override
# SDKROOT or ARCHS for the entire build. Swift package macro executables
# run on macOS, not inside the simulator, and must retain their host SDK.
architecture="$(uname -m)"
case "$architecture" in
  arm64|x86_64) ;;
  *) echo "Unsupported simulator host architecture: $architecture" >&2; exit 1 ;;
esac

xcodebuild -skipMacroValidation \
  -project Examples/DiagnosticsDemo/DiagnosticsDemo.xcodeproj \
  -scheme DiagnosticsDemo \
  -destination "platform=iOS Simulator,id=$device,arch=$architecture" \
  -derivedDataPath "$derived" \
  -configuration Debug CODE_SIGNING_ALLOWED=NO build

app="$derived/Build/Products/Debug-iphonesimulator/DiagnosticsDemo.app"
test -d "$app"
# An already booted simulator can return a nonzero status from boot.
xcrun simctl boot "$device" 2>/dev/null || true
xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$app"
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
test -d "$container"
documents="$container/Documents"
source_archive="$documents/diagnostics-smoke.json"
# Repeated smoke runs must not accept a previous synthetic archive.
xcrun simctl terminate "$device" "$bundle" 2>/dev/null || true
rm -f "$source_archive"
xcrun simctl launch --terminate-running-process "$device" "$bundle" -DiagnosticsDemoSmoke

# The actual debug app writes this session only after verifying the synthetic
# race through the real Store. No fixture or screenshot is fabricated.
for _ in $(seq 1 120); do
  [[ -s "$source_archive" ]] && break
  sleep 0.5
done
test -s "$source_archive"
cp "$source_archive" "$artifacts/recorded-session.json"
xcrun simctl io "$device" screenshot "$artifacts/before-restore.png"

# Use only the selected simulator's app data container and its active marker.
# Replay the real recorded checkpoint through the same mailbox as the inspector.
python3 - "$container" "$artifacts" "$bundle" <<'PY'
import base64, json, os, pathlib, sys, time, uuid

container, artifacts, expected_bundle = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
mailbox = container / "Documents" / "ComposableDiagnosticsControl"
assert not (container / "Documents").is_symlink() and not mailbox.is_symlink()
marker = json.loads((mailbox / "marker.json").read_text())
assert marker["version"] == 1 and marker["storeID"] == "demo" and marker["bundleID"] == expected_bundle
session = json.loads((artifacts / "recorded-session.json").read_text())
assert session["formatVersion"] == 1 and session["capturePolicy"] == "localSensitivePayloads"
events = session["events"]
assert not any(event["kind"] == "gap" for event in events)
assert any(event["kind"] == "effectStarted" for event in events)
assert any(event["kind"] == "effectOutput" for event in events)
assert sum(event["kind"] == "dependencyResult" for event in events) == 2
checkpoint = next(e for e in events if e["kind"] == "checkpoint" and e["storeID"] == marker["storeID"])
snapshot = checkpoint["payloads"]["state"]
assert snapshot["privacy"] == "sensitive"
initial_state = json.loads(base64.b64decode(snapshot["data"]))
assert initial_state == {"count": 0, "query": "", "resultQuery": "", "results": [], "pending": 0}
final_state = next(e["payloads"]["after"] for e in reversed(events)
                   if e["kind"] == "stateTransition" and e["storeID"] == marker["storeID"])
assert json.loads(base64.b64decode(final_state["data"])) == {
    "count": 2, "query": "B", "resultQuery": "A", "results": ["A — item 1", "A — item 2"], "pending": 0,
}
command_id = str(uuid.uuid4()).upper()
command = {"version": marker["version"], "id": command_id, "nonce": marker["nonce"],
           "storeID": marker["storeID"], "kind": "restore", "snapshot": snapshot}
temporary = mailbox / (".ci-" + command_id + ".tmp")
try:
    temporary.write_text(json.dumps(command, sort_keys=True))
    os.link(temporary, mailbox / "command.json")   # atomically publish without overwriting
finally:
    temporary.unlink(missing_ok=True)
receipt_path = mailbox / "receipt.json"
for _ in range(120):
    try:
        receipt = json.loads(receipt_path.read_text())
        if receipt["commandID"].lower() == command_id.lower() and receipt["nonce"] == marker["nonce"]:
            if receipt["status"] != "applied":
                raise SystemExit("Debug Store rejected recorded checkpoint")
            (artifacts / "restore-receipt.json").write_text(json.dumps(receipt, indent=2))
            print("Actual debug Store acknowledged restored checkpoint")
            break
    except FileNotFoundError:
        pass
    time.sleep(0.25)
else:
    raise SystemExit("Timed out waiting for matching debug Store receipt")
PY
xcrun simctl io "$device" screenshot "$artifacts/after-restore.png"
test -s "$artifacts/before-restore.png"
test -s "$artifacts/after-restore.png"
echo "Verified synthetic race and checkpoint restore. Proof: $artifacts"
