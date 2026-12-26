# AirFrameXR visionOS 2.1.1 video sampling

The streamer can reduce peripheral resolution before encoding. Both layouts use the same bi-planar filter and live CAS. When the stream enables ALVR foveated encoding, the shader first inverts the two axis curves. It measures derivatives in the resulting video coordinates, then limits taps to the active part of each eye. Hardware display foveation remains independent. The older measurements below cover unwarped video only.

Run `bash tools/qp-sampling/check-warp.sh` from the client root to check alignment against the streamer and the unwarped case. On a headset compare text, motion and edge shimmer at the same refresh rate and delivered bitrate. Check both eye seams, keyed borders and CAS off/on. Capture GPU timings before judging cost.

**Try Trade-off Sharp first.** With this example's field of view and 3424 × 3200 source pixels per eye, the saved Vision Pro rate map predicts almost one source texel per center sample horizontally and 0.876 vertically. The old filter applies bilinear interpolation on both axes. The experiment keeps that horizontal kernel and sharpens the vertical reconstruction. A CPU replay of compressed frames at approximately this scale improved luma PSNR by a median of **0.56 dB**. The GPU cost and visible effect on Vision Pro are still open.

## Peripheral chroma on 2.1.1

For unkeyed bi-planar 4:2:0, the chroma filter tapers each axis from cubic to bilinear over
0.55–0.70 chroma texels per output sample. Luma, keyed video and other subsampling layouts
retain their previous thresholds. The example centre footprints below retain the full chroma
kernel. The Swift model reads the PC rate map and prints a separate unkeyed result.

| Trade-off profile | Previous mean reads | New mean reads | New mean with CAS |
| --- | ---: | ---: | ---: |
| Balanced | 7.572 | 7.404 | 9.907 |
| Sharp | 5.372 | 5.106 | 6.636 |

These counts use the same unwarped profile model as the historical comparison below.
Check coloured text and peripheral edges on hardware. GPU savings remain unmeasured.

## Live CAS sharpening

The original 1.4 implementation was in commit `3201948` on a separate branch. The 2.1.0 base lacks that change. The PC still has the **Sharpen in headset** checkbox on the Vision Pro field-of-view card. Its setting is `video.client_sharpen` and the current PC default is on. The independent PC sharpening slider is `display.sharpening`.

With QP-map streaming, leave the PC sharpening slider at zero and alternate the checkbox in the same scene. Allow a second or two for a change. The PC checks for changes once a second. The client starts off, accepts a version 1 AirFrameXR message with a Boolean `sharpen`, and resets after disconnect. It ignores the optional view payload so this experiment preserves the 2.1.0 field-of-view behavior. Rebuild the client core and regenerate its header via the normal build workflow before compiling the app. The new patch in `patches/headset-sharpen.patch` supplies the getter.

The shader adapts the [AMD FidelityFX CAS cross filter](https://github.com/GPUOpen-Effects/FidelityFX-CAS/blob/master/ffx-cas/ffx_cas.h) to luma. The adaptive filter reconstructs the center first. Four adjacent bilinear luma samples supply contrast. The shader approximates linear light by squaring the luma values, uses CAS sharpness 0.5, clamps to the local range and mixes 25% of the corrected result into the original. This is a luma approximation to linear RGB processing. Sharpening fades out between 1 and 1.125 source texels per output sample on the larger axis. Both eyes share the same flag for each draw. Chroma and the passthrough opacity calculation use the unsharpened signal. The checkbox needs no pipeline rebuild or extra render pass.

### What the checkbox added in the still replay

These are changes relative to the adaptive reconstruction **with CAS off**, using the same 18 x265 still tests described below. The blend fraction is separate from the CAS sharpness parameter. The checkbox uses the first row.

| Blend | Improved | Median luma PSNR change | Worst case |
|---|---|---|---|
| 25% | 15 of 18 | +0.172 dB | −0.047 dB |
| 50% | 14 of 18 | +0.214 dB | −0.598 dB |
| 100% | 8 of 18 | −0.065 dB | −2.751 dB |

The 25% blend improved every game case and three of six UI cases. The three small losses were the Lanczos UI samples. The 50% blend gave slightly more detail on the game images but had a larger loss on fine UI. The same images informed the choice of blend, so these are tuning results. Moving text, grain and dark scenes still need a headset comparison.

| Mean modeled Y + UV reads per sample | Stock 2.1.0 | Adaptive only | Adaptive + CAS |
|---|---|---|---|
| Trade-off Balanced | 8.112 | 7.572 | 10.074 |
| Trade-off Sharp | 6.000 | 5.372 | 6.903 |

The extra reads are concentrated near the center, which rises from 8 to 12 in Sharp and from 10 to 14 in Balanced. There is no GPU timing estimate here. The active area depends on the actual projection and rate map. The example tangents below are modeling inputs.

The patch applied cleanly twice with the existing 2.1.0 core patches. The Rust unit test verified valid, repeated, malformed and unrelated messages. Swift loaded the getter through the generated C header and the Linux client library. Five Swift protocol scenarios passed for stream startup, reconfiguration, restarts and link loss. They use a simulated core and do not exercise Metal. A separate half-precision CPU check of the CAS helpers verified 13,000 eye boundaries and read counts and all 1,024 input luma levels.

## Full-frame reconstruction with CAS off

Use client `feb0d95` as the 2.1.0 filter baseline. In 2.1.1 both layouts share the adaptive filter on bi-planar streams.

- The PC still assigns QP deltas. There is no UV warp, QP lookup on the headset, extra pass, additional texture or change to the stream. The client samples the existing VideoToolbox planes. Apple's destination rasterization rate map, pose, timing and color conversion stay in place. Physical panel density is unchanged.
- The test data covers unwarped `YpCbCrBiPlanar` video. The wire layout does not distinguish ordinary full frames from QP-map frames here. The packed format retains bilinear filtering.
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

1. For CAS alone use a single adaptive build and toggle the headset checkbox live. To compare reconstruction alone, disable CAS and compare 2.1.0 and 2.1.1 with identical Xcode settings. Check a GPU capture for the bi-planar fragment function, disabled FFR, the expected plane dimensions and the footprint around the optical axis.
2. Hold the PC QP map, delivered bitrate, resolution, field of view, scene, refresh rate and frame generation fixed. Alternate baseline and candidate after warming up. Repeat with Balanced.
3. Inspect horizontal text strokes, tilted grids during head roll, peripheral color edges, stereo boundaries and the keyed desktop border. Watch for shimmer, halos and transitions between filter regions.
4. Compare median and p95 GPU duration for the video draw, whole-frame GPU duration, missed presentations and thermal behavior. Check actual deadline misses before adopting the candidate. Revert the switch if the added work at center costs frame pacing or if color or text quality regresses.
