#!/bin/bash
# Build a real, standalone SwiftPM client against the local Swiftal library.
set -euo pipefail
cd "$(dirname "$0")"
platform=${1:-ios}
case "$platform" in
  ios)      sdk=iphone; os=ios; version=26.0; families='1,2'; name=OrbitMobile ;;
  tvos)     sdk=appletv; os=tvos; version=26.0; families=3; name=OrbitTV ;;
  visionos) sdk=xr; os=xros; version=26.0; families=7; name=OrbitSpatial ;;
  *) echo "Usage: $0 ios|tvos|visionos [simulator|device]" >&2; exit 2 ;;
esac
case ${2:-simulator} in
  simulator) sdk="${sdk}simulator"; suffix=-simulator ;;
  device) sdk="${sdk}os"; suffix='' ;;
  *) echo 'Expected simulator or device' >&2; exit 2 ;;
esac
out="${EYEBUILD_DIR:-$PWD/.build}/$sdk"
args=(--scratch-path "$out/build" --triple "arm64-apple-${os}${version}${suffix}" --sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" --product Orbit)
swift build "${args[@]}" >&2
bin=$(swift build "${args[@]}" --show-bin-path)
app="$out/$name.app"
mkdir -p "$app"
cp "$bin/Orbit" "$app/Orbit"
ditto "$bin/Swiftal_SwiftalMetal.bundle" "$app/Swiftal_SwiftalMetal.bundle"
cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>$name</string>
<key>CFBundleDisplayName</key><string>Swiftal Orbit</string>
<key>CFBundleIdentifier</key><string>dev.swiftal.orbit.$platform</string>
<key>CFBundleExecutable</key><string>Orbit</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>$version</string>
<key>UIDeviceFamily</key><array>$(for family in ${families//,/ }; do echo "<integer>$family</integer>"; done)</array>
<key>UILaunchScreen</key><dict/>
<key>UIApplicationSceneManifest</key><dict>
<key>UIApplicationSupportsMultipleScenes</key><false/>
<key>UISceneConfigurations</key><dict/>
</dict>
</dict></plist>
PLIST
plutil -lint "$app/Info.plist" >&2
if [[ -n "$suffix" ]]; then codesign --force --sign - "$app" >&2; fi
echo "$app"
