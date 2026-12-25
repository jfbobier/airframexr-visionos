#!/usr/bin/env bash
# Compile the actual stream geometry without Metal. The C event supplies these two fields.
set -eu
out=$(mktemp -d)
trap 'rm -f "$out/main.swift" "$out/check"; rmdir "$out"' EXIT
{
    echo 'struct StreamingStarted_Body { let view_width, view_height: UInt32 }'
    sed '/^import Metal/d; /^extension MTLFunctionConstantValues/,$d' ALVRClient/FFR.swift
    cat <<'SWIFT'
func check(_ w: UInt32, _ h: UInt32, _ g: [Float], _ packed: SIMD2<Float>, _ phase: SIMD2<Float>) {
    let event = StreamingStarted_Body(view_width: w, view_height: h)
    precondition(Warp(event, nil) == nil)
    let s = FoveationSettings(centerSizeX: g[0], centerSizeY: g[1], centerShiftX: g[2],
                              centerShiftY: g[3], edgeRatioX: g[4], edgeRatioY: g[5])
    let a = Warp(event, s)!
    let n = SIMD2(Float(w), Float(h))
    let offset = (n * (1 - a.center) * (1 + a.shift)) * 0.5 * (1 - 1 / a.edgeRatio)
    let length = n * (a.center + (1 - a.center) / a.edgeRatio)
    precondition((length / a.eyeRatio).rounded(.toNearestOrEven) == packed)
    if phase.x >= 0 {
        precondition(abs(offset.x - phase.x) < 0.001 && abs(offset.y - phase.y) < 0.001)
    }
    print(w, h, "packed", packed, "offset", offset)
}
check(1920, 2368, [0.599, 0.547, 0.532, -0.129, 1.600, 2.048], [1632, 1824], [222, 239.992])
check(3424, 3200, [0.603, 0.523, 0.529, -0.124, 1.604, 2.015], [2912, 2432], [391.996, 337.995])
// Rounding ties where Float-only arithmetic changes the 32-pixel padding.
check(2528, 2144, [0.459, 0.588, -0.286, 0.759, 4.328, 4.712], [1472, 1472], [-1, -1])
check(2720, 2400, [0.645, 0.419, 0.165, -0.1, 7.282, 4.98], [1888, 1280], [-1, -1])
check(1920, 1920, [1, 1, 0, 0, 1, 1], [1920, 1920], [0, 0])
SWIFT
} > "$out/main.swift"
"${SWIFTC:-swiftc}" -O "$out/main.swift" -o "$out/check"
"$out/check"
