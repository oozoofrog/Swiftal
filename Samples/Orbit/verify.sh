#!/bin/bash
# Use a booted simulator. Each launch gets a unique receipt to avoid stale passes.
set -euo pipefail
cd "$(dirname "$0")"
platform=${1:?Pass ios, tvos or visionos}
udid=${2:?Pass a booted simulator UDID}
app=$(./build.sh "$platform")
bundle="dev.swiftal.orbit.$platform"
xcrun simctl install "$udid" "$app"
id=$(uuidgen)
SIMCTL_CHILD_ORBIT_CHECK="$id" xcrun simctl launch --terminate-running-process "$udid" "$bundle"
receipt="$(xcrun simctl get_app_container "$udid" "$bundle" data)/tmp/$id"
for ((i=0; i<120; i++)); do
    if [[ -s "$receipt" ]]; then
        echo "$(<"$receipt")"
        grep -q '^PASS ' "$receipt"
        exit
    fi
    sleep 0.5
done
echo "Orbit did not report a result on $udid" >&2
exit 1
