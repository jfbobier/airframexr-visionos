#!/usr/bin/env bash
# Exercise the app's proximity logic with synthetic ARKit planes and controller positions.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$(mktemp -d)"
trap 'rm -f "$out/main.swift" "$out/check"; rmdir "$out"' EXIT
{
    cat "$here/ChaperoneCheck/main.swift"
    sed '/^import /d' "$here/../../ALVRClient/ChaperoneSystem.swift"
} > "$out/main.swift"
compiler="${SWIFTC:-$(command -v swiftc-linux || command -v swiftc)}"
"$compiler" -swift-version 5 -warnings-as-errors "$@" "$out/main.swift" -o "$out/check"
"$out/check"
