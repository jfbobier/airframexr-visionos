# Vision Pro rendering and pixel density

## Recommendation

Keep the current amplified stereo draw. It already samples the decoded planes directly into the immersive Metal drawable. The distant quad implements a projective mapping from a streamed eye to the latest view. Its four vertices cost very little. A fullscreen triangle with the equivalent inverse projection and pose delta has the same available samples. A second full-resolution image would add traffic and another potential filter.

The useful controls are the density of the source rays, the quality requested from Compositor Services, and how the client reconstructs those rays. Apple exposes [per-eye drawables](https://developer.apple.com/documentation/compositorservices/layerrenderer/drawable) and a [logical-to-render-target map](https://developer.apple.com/documentation/metal/mtlrasterizationratemap). The public APIs reviewed here expose no interface for selecting physical microdisplay pixels, supplying the final optical calibration, or scheduling raw scanout. The system can still [adjust the image at display time](https://developer.apple.com/documentation/compositorservices/layerrenderer/drawable/deviceanchor).

Reviewed [AirFrameXR for visionOS at 41c1379](https://github.com/jfbobier/airframexr-visionos/blob/41c1379823413bc832adb2f81904da8a3b98ae32/ALVRClient/Renderer.swift#L1020-L1054), [PC pipeline at fca9abe](https://github.com/jfbobier/AirFrameXR/blob/fca9abe2bdf30c9d3c341fc05e63f945ecf064d8/tools/gui/PipelineModel.cs#L554-L567), and [Klepton at 365d21e](https://github.com/shinyquagsire23/Klepton/blob/365d21efe781bc2c5e4a95c1b85ed97d4f9ebfdf/visionos/Sources/KleptonCompositor.swift#L16-L40). These are source findings and CPU calculations. No Xcode build, Metal execution or headset measurements were performed.

## 1. Measure the current layer before changing quality

The [layer configuration](https://github.com/jfbobier/airframexr-visionos/blob/41c1379823413bc832adb2f81904da8a3b98ae32/ALVRClient/ALVRClientApp.swift#L15-L38) enables foveation if supported and sets the quality ceiling to 1 on the visionOS 26 path. The [runtime setter](https://github.com/jfbobier/airframexr-visionos/blob/41c1379823413bc832adb2f81904da8a3b98ae32/ALVRClient/Renderer.swift#L181-L187) is commented out. Both release xcconfigs define `XCODE_BETA_26`. Apple's [maximum](https://developer.apple.com/documentation/compositorservices/layerrenderer/configuration-swift.struct/maxrenderquality) controls allocation. Its [runtime request](https://developer.apple.com/documentation/compositorservices/defining-layer-renderer-quality) controls the desired rendering quality and ramps over time. Neither specifies a density in pixels per degree (PPD).

For the A/B, log `capabilities.defaultRenderQuality` in the configuration callback. Put this experiment after the first `waitUntilRunning()` in [MetalClientSystem](https://github.com/jfbobier/airframexr-visionos/blob/41c1379823413bc832adb2f81904da8a3b98ae32/ALVRClient/MetalClientSystem.swift#L56-L65), once per layer. Set the local switch to true for B. Use the existing release conditions.

```swift
#if XCODE_BETA_26
if #available(visionOS 26.0, *), layerRenderer.configuration.isFoveationEnabled {
    let requestMaximum = false
    let before = layerRenderer.renderQuality
    let ceiling = layerRenderer.configuration.maxRenderQuality
    if requestMaximum {
        layerRenderer.renderQuality = ceiling
    }
    print("[quality] before \(before) ceiling \(ceiling) requestMax \(requestMaximum)")
}
#endif
```

Read back the value and inspect stable drawables later. [Klepton sets both values](https://github.com/shinyquagsire23/Klepton/blob/365d21efe781bc2c5e4a95c1b85ed97d4f9ebfdf/visionos/Sources/KleptonCompositor.swift#L3892-L3919). AirFrameXR's [earlier measurements](https://github.com/jfbobier/AirFrameXR/blob/fca9abe2bdf30c9d3c341fc05e63f945ecf064d8/docs/FOV_CONTRACT_PLAN.md#L219-L226) were already consistent with high quality. If A and B produce the same density curves and viewport, stop here. If B expands the high-quality region, measure its cost before adopting it. The [two historical texture sizes](https://github.com/jfbobier/airframexr-visionos/blob/41c1379823413bc832adb2f81904da8a3b98ae32/ALVRClient/Renderer.swift#L754-L768) imply about 79% more allocated texels per eye at the larger size. These historical examples cannot predict the change between A and B on a particular headset.

### Recover density in the coordinate system that matters

For the display drawable, use each view's texture index, slice, viewport, transform, and `computeProjection(viewIndex:)`. Account for the chosen layout. The existing renderer assumes the first texture and rate map on the layered path. A dedicated layout needs separate texture selection. Keep a capture drawable out of this measurement.

1. Select two unit ray directions separated by 0.5° around a desired angle, for example −0.25° and +0.25° around straight ahead. Sample horizontal and vertical separately. Use the same physical rays for the source and destination. For headset-forward rays, rotate them into each canted eye using the inverse view rotation. For a moving frame, also apply the stream's actual pose delta on the source side.
2. Project the destination rays with the current projection matrix and divide clip x and y by w. Map NDC to the current Metal viewport including its origin and the y inversion. For a foveated layer, call `physicalCoordinates(screenCoordinates:layer:)` at each endpoint. Use the layer corresponding to that view. With no map, use viewport coordinates directly.
3. Divide the distance between the resulting two points by 0.5. This estimates local drawable samples per degree. Do this on a small grid at startup and after quality changes. Check a second spacing to spot rate-zone boundaries. Refresh the rendering map each frame. Keep these diagnostic measurements off the normal frame path.
4. For the same rays, compute the UVs your shader reads after the inverse ALVR warp. Multiply the UV differences by the actual luma plane dimensions, including side-by-side packing, before dividing by the angle. Compare the two slopes. A game that renders below the stream resolution introduces another limit.

The [profile](https://github.com/jfbobier/AirFrameXR/blob/fca9abe2bdf30c9d3c341fc05e63f945ecf064d8/profiles/apple-vision-pro.profile.json#L47-L54) records 6261 × 5023 logical units over tangent spans 2.732 × 2.192. That gives about 40 samples/° on axis **at a rate of one**. Interpolating the profile's stored rates at 0° gives about 39.9 × 38.2. Those values describe an app render target. The optical result also depends on filtering, codec loss, lens alignment, pose correction, and the wearer's fit.

**Check vertical orientation before changing a profile.** [AirFrameXR](https://github.com/jfbobier/airframexr-visionos/blob/41c1379823413bc832adb2f81904da8a3b98ae32/ALVRClient/Extensions/Drawable.swift#L9-L25) returns the magnitudes in left, right, bottom, top order. Its [caller](https://github.com/jfbobier/airframexr-visionos/blob/41c1379823413bc832adb2f81904da8a3b98ae32/ALVRClient/Renderer.swift#L839-L852) consumes z as up. [Klepton](https://github.com/shinyquagsire23/Klepton/blob/365d21efe781bc2c5e4a95c1b85ed97d4f9ebfdf/runtime/gfx/kl_reproject.c#L996-L1012) returns top before bottom. The PC [defaults to an unflipped table](https://github.com/jfbobier/AirFrameXR/blob/fca9abe2bdf30c9d3c341fc05e63f945ecf064d8/tools/gui/PipelineModel.cs#L219-L252). Project a labeled asymmetric top and bottom chart through the whole path and check the unclamped frustum as well as the settled box. A later clip or the server's explicit box can hide an ordering mismatch. Avoid a blind swap.

## 2. Redistribute a fixed pixel budget

For a rectilinear source with a full-rate center, horizontal center density is `width × π / (180 × (leftTan + rightTan))`. Use height and the vertical tangents for y. Dividing pixel width by total angular width gives a misleading average.

The [Trade-off profile](https://github.com/jfbobier/AirFrameXR/blob/fca9abe2bdf30c9d3c341fc05e63f945ecf064d8/profiles/apple-vision-pro.tradeoff-fov.profile.json) spans 1.499 × 1.670 tangent units. Its shape makes a nearly square image allocate more samples per degree horizontally. For equal density, start with width / height equal to the ratio of those spans, hold the pixel product close to the original, and test nearby 32-pixel multiples.

| Trade-off FOV | Sharp example | Proposed A/B |
|---|---:|---:|
| Source per eye | 3424 × 3200 | 3136 × 3488 |
| Horizontal samples/° at center | 39.87 | 36.51 |
| Vertical samples/° at center | 33.44 | 36.45 |
| Packed luma per eye | 2912 × 2432 | 2656 × 2656 |
| Encoded stereo megapixels | 14.164 | 14.109 |

B trades 8.4% of horizontal density for 9.0% more vertical density. The game pixel count falls 0.17% if the game honors those sizes. Packed pixels fall 0.39%. A taller image can change NVENC splitting, GPU occupancy and decoder behavior. Keep A if horizontal readability suffers or timing worsens. This is a test for this specific FOV and source budget. On the [Quality profile](https://github.com/jfbobier/AirFrameXR/blob/fca9abe2bdf30c9d3c341fc05e63f945ecf064d8/profiles/apple-vision-pro.quality-fov.profile.json) the weaker axis is horizontal.

**Model inputs.** The baseline uses 3648 × 3200 as the PC reference, the profile's density cap, Sharp sizing and the [automatic Milder geometry](https://github.com/jfbobier/AirFrameXR/blob/fca9abe2bdf30c9d3c341fc05e63f945ecf064d8/tools/gui/PipelineModel.cs#L354-L451), with the client declaring the same box as the game. The model reproduces the host's contour search and uses the six session settings rounded to three decimals for the final band alignment. The comparison assumes warped video. QP-map-only encoding uses the full unwarped frame. The sampling estimates assume stationary aligned axes with the profile's vertical convention, ignore eye cant and user masks, and compare geometric sampling rates before optical and codec losses. Actual negotiated sizes and angles in the session log take precedence.

### How the profile changes the limiting axis

| FOV profile | Stream preset | Source per eye | Center samples/° (x × y) | Packed stereo MP |
|---|---|---:|---:|---:|
| Quality | Balanced | 2624 × 2368 | 22.6 × 24.7 | 6.771 |
| Quality | Sharp | 3648 × 3200 | 31.4 × 33.4 | 12.607 |
| Trade-off | Balanced | 1920 × 2368 | 22.4 × 24.7 | 5.954 |
| Trade-off | Sharp | 3424 × 3200 | 39.9 × 33.4 | 14.164 |
| Performance | Balanced | 2176 × 1856 | 22.6 × 24.5 | 5.431 |
| Performance | Sharp | 3648 × 3008 | 37.9 × 39.8 | 14.959 |

To estimate density away from the center, multiply the on-axis full-rate density by `1 + tan(angle)²` and the local sampling rate for that axis. For the drawable, interpolate the stored rate map. For the warped video, the local rate is one in the central band. Outside the band it is `1 / sqrt(1 + 4 × r × (r − 1) × u)`, where `r` is the aligned edge ratio and `u` is the fraction of the distance from the band boundary to the corresponding frame edge. The inverse warp below has this slope. Use the ray method in section 1 for canted eyes or moving frames.

## 3. Reduce client work within the existing video pass

### Make depth unambiguous first

[The final depth pass](https://github.com/jfbobier/airframexr-visionos/blob/41c1379823413bc832adb2f81904da8a3b98ae32/ALVRClient/Renderer.swift#L1178-L1225) loads the presented color texture and ends with `.dontCare`. Its [fragment function](https://github.com/jfbobier/airframexr-visionos/blob/41c1379823413bc832adb2f81904da8a3b98ae32/ALVRClient/Shaders.metal#L529-L531) returns zero. Apple [allows arbitrary contents after this store action](https://developer.apple.com/documentation/metal/mtlstoreaction/dontcare). This is a correctness risk even when it appears to work. Changing only the store to `.store` risks saving the zero output.

First isolate a true depth-only pass with no color attachment, no color format and no color fragment output. Keep the same depth texture, reverse-Z clear, geometry, view mappings, rate map, and depth writes. Check both eyes, opaque and keyed edges, overlays and chaperone. Next, for ordinary frames without overlays, test attaching depth to the video pass and writing the same depth there, skipping the redraw. A border ring must not write video depth outside the image. The primary pipeline currently lacks a depth format, so both the descriptor and the pipeline have to change.

### Try a cheaper exact inverse before tessellating

[Klepton's mesh](https://github.com/shinyquagsire23/Klepton/blob/365d21efe781bc2c5e4a95c1b85ed97d4f9ebfdf/visionos/Sources/KleptonCompositor.swift#L3515-L3545) resolves the **source** rate map at its piecewise-linear breakpoints. Apple still supplies the destination map. The [ALVR inverse](https://github.com/jfbobier/airframexr-visionos/blob/41c1379823413bc832adb2f81904da8a3b98ae32/ALVRClient/Shaders.metal#L141-L184) has curved sides, so a sparse linear mesh is an approximation. The present strict comparisons also select no region at exact equality with either band boundary. Check whether those exact boundary values produce a visible line on the device.

A scalar alternative follows from solving the [PC quadratic](https://github.com/jfbobier/AirFrameXR/blob/fca9abe2bdf30c9d3c341fc05e63f945ecf064d8/tools/gui/PipelineModel.cs#L254-L265) for distance from the full-rate band. One square root per axis covers both edges. Preserve `TextureToEyeUV`, right-eye mirroring, padding, and `EyeToTextureUV`. This sketch uses the already aligned constants in [FFR.swift](https://github.com/jfbobier/airframexr-visionos/blob/41c1379823413bc832adb2f81904da8a3b98ae32/ALVRClient/FFR.swift#L70-L139).

```metal
// Input is normalized within one eye. Output is normalized within its padded image.
inline float packedAxis(float s, float c, float shift, float r, float eyeSizeRatio) {
    float lo = (1.f - c) * (1.f + shift) * 0.5f;
    float hi = lo + c;
    float t = clamp(s, lo, hi);
    float d = s - t;
    float edge = max(d < 0.f ? lo : 1.f - hi, 1e-7f);
    float root = sqrt(1.f + 4.f * r * (r - 1.f) * abs(d) / edge);
    float u = t - lo + lo / r + 2.f * d / (1.f + root);
    return u * (eyeSizeRatio / (c + (1.f - c) / r));
}
```

Assumes valid aligned settings, `0 ≤ s ≤ 1`, `0 ≤ c ≤ 1` and `r ≥ 1`. Keep the existing bypass for unwarped frames. Use an explicit eye index for seam tests and clamp each filter's taps to the correct eye and active region. A new unwarp does not recover missing detail. Its value is correctness and possible GPU headroom. The compiler may already simplify much of the old expression.

From the repository root, run [the sampling check](check_airframe_sampling.py) with `python3 docs/check_airframe_sampling.py` using Python 3.10 or newer. It checks 65,537 samples per axis across ten modeled cases, plus the band boundaries, against the forward equation. The maximum double-precision round-trip error in the reference run was 1.16 × 10⁻¹² luma texels. The script uses fixed geometry inputs and omits Metal fast math, half precision, texture filtering, the launcher search and codec behavior. Validate the compiled shader separately with an asymmetric image, a single-pixel edge sweep and a UV difference view.

### Watch the filter threshold

The [existing luma selector](https://github.com/jfbobier/airframexr-visionos/blob/41c1379823413bc832adb2f81904da8a3b98ae32/ALVRClient/Shaders.metal#L461-L480) requires both coordinates' footprint to fall below 0.9 for CAS or bicubic. A near-1:1 horizontal mapping can suppress the filter even when the vertical axis is enlarged. Rotation also changes `fwidth`. In a debug build, color pixels by the branch actually taken and repeat with a small head roll. Consider a smooth blend or a directional filter only where the measured benefit justifies the taps.

## 4. Decide on device

1. Use a headset-generated analytic line-pair chart and an equivalent PC-streamed chart at 0°, ±15° and ±30° where visible. Include horizontal and vertical bars at several spatial frequencies and phases. Start with sharpening off, steady head and fixed brightness. Repeat under a slow yaw. A locally sharp chart with a softer stream points upstream. If both change with layer quality, the client raster matters.
2. Change one factor per run. Compare the current runtime request with explicit maximum, then test source sizes at a fixed layer quality, then test shader variants at fixed input. Keep bitrate, codec, refresh, frame generation, head path and the [8 ms frame pick](https://github.com/jfbobier/airframexr-visionos/blob/41c1379823413bc832adb2f81904da8a3b98ae32/ALVRClient/Renderer.swift#L707-L735) unchanged. Alternate A/B/A and warm the device before comparing.
3. Record GPU p50/p95/p99 from completed command buffers and use [Metal System Trace](https://developer.apple.com/documentation/visionos/understanding-the-visionos-render-pipeline) for actual submissions and deadline misses. Separately track unique decoded timestamps, reprojected ticks, pose age, game time, encode and decode latency, and sustained thermal state. At 100 Hz the period is 10 ms. The available render time after frame selection can be much shorter. Inspect the [drawable timing](https://developer.apple.com/documentation/compositorservices/layerrenderer/frame/timing).
4. Accept only a repeatable gain in resolved bars or legibility with comparable frame delivery, latency and thermal behavior within baseline run-to-run variation. More pixels alone fail that test.

## Other architectures

[StrandXR's picture controls](https://strandxr.com/wiki/picture-settings.html) describe game resolution and a separate encoding scale. Its [foveation documentation](https://strandxr.com/wiki/foveation.html) describes four streams, with a fixed central inset and a lower-resolution periphery for each eye. This can preserve center pixels without a uniform full-resolution encode. The documents do not establish direct panel access. Test a copy-preserving center in AirFrameXR's existing packed layout before taking on four independent decoder queues.

For genuine gaze-adaptive transport, [Apple's Foveated Streaming framework](https://developer.apple.com/videos/play/wwdc2026/286/) supports an integrated CloudXR route from visionOS 26.4. Apple's [provider entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.foveated-streaming-provider) requires approval for a custom provider. That is a separate transport and runtime investigation. No gaze feed is assumed in the rendering changes above.
