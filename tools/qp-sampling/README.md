# QP-map sampling experiment for AirFrameXR visionOS 2.1.0

**Try Trade-off Sharp first.** With this example's field of view and 3424 × 3200 source pixels per eye, the saved Vision Pro rate map predicts almost one source texel per center sample horizontally and 0.876 vertically. The old filter applies bilinear interpolation on both axes. The experiment keeps that horizontal kernel and sharpens the vertical reconstruction. A CPU replay of compressed frames at approximately this scale improved luma PSNR by a median of **0.56 dB**. The GPU cost and visible effect on Vision Pro are still open.

## What changes

The base is client `feb0d95`. The shader switch `ADAPTIVE_FULL_FRAME` in `ALVRClient/Shaders.metal` defaults to true on this experimental branch. Set it to false and rebuild for the 2.1.0 filter.

- The PC still assigns QP deltas. There is no UV warp, QP lookup on the headset, extra pass, additional texture or change to the stream. The client samples the existing VideoToolbox planes. Apple's destination rasterization rate map, pose, timing and color conversion stay in place. Physical panel density is unchanged.
- The shader applies to unwarped `YpCbCrBiPlanar` video, including ordinary full frames. The wire layout does not distinguish those from QP-map frames here. Warped FFR and `SecretYpCbCrFormats` keep their previous filters.
- Each plane uses its actual dimensions. The two row lengths of the UV Jacobian measure the source texels per output sample along X and Y. These lengths are invariant under a rotation of the sampling basis. The old luma decision uses the largest component of `fwidth`, which also varies with rotation.
- Each axis fades from cubic to linear over 0.85–0.95 texels per sample. A second fade at 1.0–1.125 on the larger axis suppresses cubic correction under strong minification. Each plane requests one, three or five bilinear samples. This remains a reconstruction filter with no extra antialiasing for strong minification.
- A limiter reuses the outer samples to suppress new halos. It fades in over 0.85–0.90 on the larger axis. Applying it everywhere increased error on smooth Balanced patterns, so full two-axis enlargement retains the existing five-tap kernel. The vertex identifies the eye even at the shared texture boundary. Each horizontal lookup stays inside that eye, including the chroma-key border.

## Results from Arch WSL

The Swift 6.4.2 model uses the `ratemap` field of the PC project's `profiles/apple-vision-pro.profile.json` at `fca9abe`. These are illustrative Trade-off cases with outer, inner, upper and lower tangents of 0.9215, 0.5775, 0.90 and 0.77. They do not identify anyone's current session settings.

| Per eye | Center footprint X × Y | Center Y + UV reads | Mean Y + UV reads | Change |
|---|---|---|---|---|
| Balanced 1920 × 2368 | 0.5606 × 0.6479 | 10 → 10 | 8.112 → 7.572 | −6.7% |
| Sharp 3424 × 3200 | 0.9997 × 0.8756 | 6 → 8 | 6.000 → 5.372 | −10.5% |

The mean is a 256 × 256 quadrature over the eye rectangle weighted by the saved destination rate. It assumes axis alignment, a stationary pose, 4:2:0 video and no visibility mask. Most savings come from reducing chroma reads where even chroma is no longer enlarged. The model counts requested bilinear samples. It cannot predict instruction scheduling, branch divergence, memory traffic or GPU time. Peripheral color detail may soften.

At Sharp center, the RMS error for horizontal sine bars at 0.25 cycles per source texel fell from 0.15088 to 0.07413. The raw candidate overshot a unit step by 6.29%. The final filter and baseline both gave 0% in the tested horizontal and 45° cases. The Balanced center retained its previous RMS error of 0.05418 and its existing step overshoots of 8.45% and 12.31%. These tests cover sampled phases of specific signals.

The Swift checks cover the polynomial reference before limiting, the limiter blend, constant and integer samples, both sides of the stereo seam, tap counts and rotations. An additional Clang CPU check of the shader helpers with half vectors and a software sampler passed 13,000 seam, constant and read-count cases. Its Sharp four-texel sine RMS was 0.07415. Apple Metal compilation and the hardware sampler remain unverified. Arch lacks `xcodebuild`.

### Compressed stills

The optional replay uses two local game captures and a UI capture from the PC project. Each 2560 × 1280 crop is vertically downsampled to 1120 rows using area or Lanczos filtering. The host's `harness/lib_artifacts.py` computes a full-frame HEVC map with −3 center, +6 edge and 0.25 transition. The example center sizes are (0.603, 0.522) and shifts (0.533, −0.123). Each 32 × 32 left-eye delta is replicated over four x265 16 × 16 quantization groups. A flat-map control at CRF 26 confirmed the expected direction of the center and edge quality changes. This control uses the same CRF and permits different bitrates.

FFmpeg decodes each x265 10-bit HEVC still once. Swift compares both filters on the same decoded Y plane against the original crop, excluding a narrow border. The simulated sampling footprint is fixed at 1 × 0.875 across the test image to isolate the Sharp center scale. The table gives PSNR differences for the entire crop at that scale.

| x265 CRF | Comparisons | Median luma gain | Range |
|---|---|---|---|
| 18 | 6 | +1.160 dB | +1.046 to +1.518 dB |
| 26 | 6 | +0.559 dB | +0.336 to +0.607 dB |
| 34 | 6 | +0.156 dB | +0.038 to +0.202 dB |

All 18 deltas were positive. The largest gains were on the least compressed inputs. This is a software HEVC proxy. The NVENC probe failed to load `libcuda.so.1` in WSL. The replay excludes motion, inter-frame compression, varying peripheral scale, chroma fidelity, hardware decode and presentation. The three captures come from the project's review materials. They are not Vision Pro captures.

## Reproduce locally

Run from the visionOS worktree. The standalone Swift checks require Foundation. The estimates also use the PC profile. Replace `swiftc-linux` with `swiftc` on a standard Swift installation. The two library paths below are specific to the Arch toolchain used for this run.

```sh
host="$HOME/openxr"
out="$(mktemp -d)"
swiftc-linux -O -warnings-as-errors tools/qp-sampling/main.swift -o "$out/check"
export LD_LIBRARY_PATH="$HOME/.local/share/swift-6.4.2/compat:$HOME/.local/share/swift-6.4.2/usr/lib/swift/linux"
"$out/check" "$host/profiles/apple-vision-pro.profile.json"
```

For the optional still replay, use Clang, libx265 with 10-bit support, FFmpeg, NumPy and the PC checkout containing `marketing/video/quest_review/screenshots/{1_panel,4_game_a,5_game_b}.png`. Temporary media stays local. The standalone filter checks work without these files.

```sh
python -B tools/qp-sampling/probe.py "$host" "$out/check"
```

## Headset comparison

1. Build the two versions with identical Xcode settings. Check a GPU capture for the bi-planar fragment function, disabled FFR, the expected plane dimensions and the footprint around the optical axis.
2. Hold the PC QP map, delivered bitrate, resolution, field of view, scene, refresh rate and frame generation fixed. Alternate baseline and candidate after warming up. Repeat with Balanced.
3. Inspect horizontal text strokes, tilted grids during head roll, peripheral color edges, stereo boundaries and the keyed desktop border. Watch for shimmer, halos and transitions between filter regions.
4. Compare median and p95 GPU duration for the video draw, whole-frame GPU duration, missed presentations and thermal behavior. Check actual deadline misses before adopting the candidate. Revert the switch if the added work at center costs frame pacing or if color or text quality regresses.
