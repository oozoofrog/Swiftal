#!/bin/sh
# Rebuild and commit the library whenever SwiftalShaders.metal changes.
set -eu
cd "$(dirname "$0")/Resources"
scratch=${1:?Pass a scratch directory for Metal intermediates}
mkdir -p "$scratch"
export TMPDIR="$scratch"
xcrun -sdk macosx metal -mmacosx-version-min=14.0 -c SwiftalShaders.metal -o "$scratch/SwiftalShaders.air"
xcrun -sdk macosx metallib "$scratch/SwiftalShaders.air" -o "$scratch/SwiftalShaders.metallib"
cp "$scratch/SwiftalShaders.metallib" .
