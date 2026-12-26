# AirFrameXR on visionOS

The PC runs the OpenXR application and encodes both eyes into one side-by-side video stream.
On Apple Vision Pro, AirFrameXR sends poses and input to the PC, decodes the stream, and places
the latest usable picture in an immersive space. The headset draws the room wireframe and proximity
warnings locally.

Two clocks drive the client. A decoded picture arrives when the network and decoder have finished
with it. A display frame begins when Compositor Services offers the app a chance to draw. A short
queue connects the two. Keeping them separate lets the headset update the pose and draw a local
warning even when it has to reuse a picture.

```mermaid
flowchart TB
    PC["PC · OpenXR runtime and NVENC"]
    subgraph Headset["AirFrameXR on Apple Vision Pro"]
        UI["SwiftUI · Entry window"] -->|opens MetalClient| Layer["Compositor Services · LayerRenderer"]
        UI -->|starts client| Events["EventHandler · event loop"]
        Core["ALVR client_core · Rust"] -->|events| Events
        Events -->|stream settings and decoder config| Decode["VideoHandler · VideoToolbox"]
        Core -->|encoded video callback| Decode
        Decode -->|pixel buffers| Queue["EventHandler · two-picture queue"]
        Queue -->|pick a picture| Render["Renderer · Metal"]
        Layer -->|timing and drawables| Render
        Render -->|colour, depth and device anchor| Layer
        Tracking["WorldTracker · ARKit and Game Controller"] -->|poses and input| Core
        Tracking -->|head pose and room geometry| Render
        Render -->|frame statistics| Core
    end
    PC -->|ALVR v20 stream| Core
    Core -->|tracking, input and feedback| PC
```

To trace a change, start with [stream ownership](#who-owns-the-stream),
[frame selection](#choose-a-picture), [Metal rendering](#how-the-metal-pass-works) or
[room tracking and input](#room-tracking-input-and-proximity). For a stutter report, see
[performance diagnostics](#recovery-and-performance-diagnostics).

## From the Entry window to an immersive space

1. The [`Entry` window](../ALVRClient/Entry/Entry.swift) in [ALVRClientApp.swift](../ALVRClient/ALVRClientApp.swift) initializes
   the ALVR core, starts ARKit if needed, and starts the event loop. The client can connect while
   the window is still open. It sends initial view parameters before immersive rendering begins.
2. [EntryControls](../ALVRClient/Entry/EntryControls.swift) opens the `MetalClient` immersive
   space on **Enter**. **Auto-connect** responds to a new connection or to enabling the switch
   while connected. This lets the wearer leave the space deliberately without immediately re-entering.
3. SwiftUI hosts a `CompositorLayer` in mixed or full immersion. `ContentStageConfiguration` requests `rgba16Float` colour,
   `depth32Float` depth and display foveation when available. It prefers the layered layout and
   falls back to dedicated textures. Both layouts use the same Metal renderer.
4. [MetalClientSystem](../ALVRClient/MetalClientSystem.swift) starts a render thread, waits for
   the layer to run and calls `Renderer.renderFrame()` in an autorelease pool. With foveation on
   visionOS 26 or later, it requests the configured [maximum render quality](https://developer.apple.com/documentation/compositorservices/defining-layer-renderer-quality)
   of 1.0 at startup. The render loop can adjust this request as GPU load changes.

The layer can pause while the connection remains active. The render thread waits for the layer
to resume. Normal invalidation resets the playspace and pauses the core. A long connection loss
has a separate exit path that keeps listening for the PC. The `InputDebug` window and
`InputDebugSpace` also let developers inspect input without a live game.

## Who owns the stream

The [bridging header](../ALVRClient/ALVRClient-Bridging-Header.h) exposes the Rust core's C API
to Swift and imports the shared Metal types. [EventHandler](../ALVRClient/EventHandler.swift)
connects that API to the rest of the app. The event loop and video callback run independently.

| Execution context | Responsibility |
| --- | --- |
| SwiftUI and the main queue | Edit local preferences, open or dismiss spaces, apply display preferences and show connection state. |
| Event thread | Poll `alvr_poll_event`, publish stream settings, handle decoder configuration, haptics and disconnects. |
| Core video thread and decoder callbacks | Feed compressed video through `handleNals`, check the decoder session and enqueue decoded pictures. |
| Render thread | Pick a picture, sample tracking, prepare video textures and encode each drawable. |
| Outgoing worker | Send the tracking packet prepared by `WorldTracker.sendTracking` to the core. |
| Pipeline rebuild queue | Compile the video and border pipelines together and publish a complete set if still wanted. |
| Metal completion handler | Keep video resources alive through GPU use, collect timings and report submission. |

### Settings and reconnects

**Local preferences** live in [GlobalSettingsStore](../ALVRClient/GlobalSettings.swift).
SwiftUI edits the published settings and the app persists them in `globalsettings.data`.
Worker threads use `snapshot()`, which copies the value under a lock. A render tick can use
one consistent set of values for both eyes.

**Negotiated settings** live in [StreamSettings](../ALVRClient/Settings.swift). On
`ALVR_EVENT_STREAMING_STARTED` the event thread reads the server JSON before polling again. The C getter
first returns a byte count, then copies into a caller-owned buffer without a size argument.
Another poll could replace the JSON between those calls. A single poller keeps both calls on the
same data. The object holds the start event, decoded settings and effective stream rate.

`EventHandler.frameQueueLock` protects publication of the active stream, the decoder session,
format and configuration bytes, the queue, the last selected picture and the last submission
timestamp. Keep decoding, pipeline compilation and network calls outside this critical section.

A reconnect creates a **new object even when every setting is identical**. Readers capture
`currentStream` and pass it to `videoFormatForDisplay`, `pollFrameForDisplay`,
`publishShownFrame` and `markSubmitted`. Each operation checks object identity under the lock.
For example, if an old command buffer finishes after reconnect, its completion cannot mark
a picture from the new stream as submitted. The main queue checks the same identity before
applying a delayed refresh-rate request.

## From a packet to a display frame

### Receive and decode

[VideoHandler](../ALVRClient/VideoHandler.swift) builds a VideoToolbox decompression session
from H.264, HEVC or [AV1](../ALVRClient/AV1Parser.swift) configuration. Repeated parameter sets accompanying a keyframe can reuse
the session. AV1 can start with a placeholder format and build the real session from the
bitstream. The output callback checks the session before accepting a pixel buffer, so an old
decoder cannot repopulate a replacement decoder's queue.

Each queued picture retains its pixel buffer, timestamp and picture kind. The default FIFO holds
two pictures and evicts the oldest on overflow. PC frame generation happens upstream. A generated
picture has its own timestamp and can be a fresh pick. Reusing a picture locally keeps its original
timestamp. [Picture policy](PICTURE_POLICY.md) describes the optional eviction experiment.

### Choose a picture

[Renderer.renderFrame](../ALVRClient/Renderer.swift) asks the layer for a frame and its
[predicted timing](https://developer.apple.com/documentation/compositorservices/layerrenderer/frame/timing),
finishes the update phase, waits for `optimalInputTime` and starts submission.
[FramePacing.swift](../ALVRClient/FramePacing.swift) bounds the wait by the predicted rendering
deadline minus a reserve for CPU encoding, GPU queueing and rendering. The reserve starts at
2 ms. Each successful video completion measures the time from picture selection to GPU finish,
adds 0.4 ms and limits the result to 1–8 ms. The estimate moves 25% toward a larger sample and
2.5% toward a smaller one. The wait never exceeds 8 ms. Even at zero budget the queue gets one
immediate check. With no active stream the renderer skips polling.

`pollFrameForDisplay` makes the following decisions in order for the captured stream.

| Condition | Result in `va_ticks` | What the renderer gets |
| --- | --- | --- |
| The previous timestamp has no submission yet and fewer than two pictures are queued | `resubmit` | The previous picture, leaving the queue intact |
| The queue has been full for 30 consecutive ticks, both kinds are known and the newer picture is real | `fresh` | The newer picture, dropping one old picture, at most once a second |
| A picture is available | `fresh` | The oldest queued picture |
| The queue stays empty for the available poll budget and a previous picture exists | `reprojected` | The previous picture, drawn with the updated pose |
| No picture is available after the wait | `none` | No video for this tick |

A stream change cancels the pick. The next stream starts a new window. The catch-up rule gives
the PC phase lock time to settle and never discards a real picture in favour of a generated one.
A late game can leave the headset with nothing new to decode because the 2.1.1 PC skips resends.

### Track, draw and submit

1. The renderer gets the drawables for this frame. The primary drawable supplies presentation
   timing. For a picture without cached view parameters, `alvr_report_compositor_start` retrieves
   the views associated with its timestamp.
2. `WorldTracker` prepares tracking for the PC. The renderer queries ARKit for a device anchor
   at presentation time and associates it with the drawable. During startup it waits for usable
   eye geometry, tracking warm-up, a decoder format and matching pipelines before showing video.
   The room wireframe can fade in while waiting or after prolonged reprojection.
3. `prepareVideo` caches the bindings of one pixel buffer. A repeat with the same buffer,
   stream and format reuses the planes. The renderer still selects the current pipeline, reads
   the live sharpening flag and evaluates proximity and haptics once per frame. A failed import
   presents the room, logs once per failure streak and retries on a subsequent picture.
4. The renderer encodes each drawable and its presentation, commits the command buffer and ends
   submission. The completion handler retains the `CVMetalTexture` wrappers until the GPU finishes.
   `markSubmitted` suppresses duplicate reports for a reused timestamp. `alvr_report_submit` gets
   zero remaining queue time if completion is already past presentation.

## How the Metal pass works

`renderDrawable` chooses the views that share a render target. `renderTarget` opens **one render
encoder per target**, clears colour and depth, draws the picture and any local geometry, then
stores both attachments for the compositor. Count passes per drawable because a single display
frame can supply more than one drawable.

| Stereo layout | Destination | How each eye gets the right image | Passes per stereo drawable |
| --- | --- | --- | --- |
| [Layered](https://developer.apple.com/documentation/compositorservices/layerrenderer/layout/layered) | One colour array and one depth array | Vertex amplification maps each view to its viewport and `sliceIndex`. | 1 |
| [Dedicated](https://developer.apple.com/documentation/compositorservices/layerrenderer/layout/dedicated) | Separate colour and depth textures | Each view selects its pair with `textureIndex`, sets its own viewport and uses the corresponding rate map when present. | 2 |

Keep **eye index** and **texture index** separate. The [view's texture map](https://developer.apple.com/documentation/compositorservices/layerrenderer/drawable/view/texturemap-swift.struct)
tells Metal where to write. The eye index selects the view transform and the half of the decoded
picture to read. [ShaderTypes.h](../ALVRClient/ShaderTypes.h) and [Shaders.metal](../ALVRClient/Shaders.metal)
share `UniformsArray.firstView`. The vertex shaders add the amplification ID to that base.
For a dedicated right eye the calculation is `1 + 0`, even if that eye happens to use texture 0.
`setVertexBytes` copies the uniforms for each pass so the second eye cannot overwrite the first.

### What reaches the compositor

The host sends a stereo picture. The client supplies **the depth of a projected video quad**,
with no per-object game depth. `makeViewUniforms` removes head translation from the relative
frame pose so head rotation can update the picture. The shader projects the quad at 500 m.
Local room geometry uses the full tracked transform.

| Content | Colour | Reverse-Z depth |
| --- | --- | --- |
| Ordinary video | Clear to opaque black, then draw the picture. | Clear to `1e-9` and write the quad depth in the same draw. |
| [Chroma key](../ALVRClient/ChromaKey.swift) enabled | Clear to transparent. Keyed pixels write premultiplied zero. A ring extends the edge mask around the picture. | Keyed pixels still write quad depth. The border has depth writes disabled. |
| Wireframe, debug geometry or a proximity warning | Blend visible geometry over the picture. | Each group clears depth to zero on its first draw and uses a greater-depth test. After the last group, reset the whole viewport and redraw just the quad depth. |
| Waiting for video | Clear to transparent and draw any visible local geometry. | Supply quad depth even when there is no picture to sample. |

The whole-viewport reset matters when a warning extends beyond the picture. The reset and quad
draw both run inside the open encoder with colour writes disabled. On an ordinary video frame
with no visible overlays, neither draw runs. This avoids a second render pass and a redundant quad draw. The compositor
still receives stored depth. Measure GPU time on hardware to assess the gain.

### Adaptive render quality

With display foveation on visionOS 26 or later, the renderer starts each stream at quality 1.0.
[FramePacing](../ALVRClient/FramePacing.swift) measures the period between successive presentation
timestamps. It accepts intervals from 6 to 16 ms and evaluates groups of 120 valid intervals.
A finish counts toward lowering quality only if it is past the rendering deadline and GPU work
took at least half the period.

| Observations | Next quality request |
| --- | --- |
| At least six qualifying misses in a group | Lower by 0.05, down to 0.85 |
| Four consecutive groups with zero qualifying misses | Raise by 0.05, up to 1.0 |
| One to five qualifying misses in a group | Hold quality and restart the recovery count |

The Metal completion handler updates the estimate. The render thread applies a changed request
before asking for the next frame. The feedback loop runs with telemetry off. Its 120-interval
groups and the ten-second reporting windows have different boundaries. The thresholds are
initial tuning values that still need device validation.

### Projection, encoding and display foveation

* **Projection.** [Drawable.swift](../ALVRClient/Extensions/Drawable.swift) extracts tangents in
  `left, right, top, bottom` order. [FovScale.swift](../ALVRClient/FovScale.swift) scales them per
  axis before converting to the angles declared to the PC. The video quad uses the declared view,
  while the projection into the actual display uses the drawable's view. Wearer calibration lives
  on the PC. Use an asymmetric test chart to catch a swap between top and bottom.
* **Encoded image.** A full-frame QP map changes compression quality without moving pixels.
  For warped foveated encoding, [FFR.swift](../ALVRClient/FFR.swift) reconstructs the packing
  parameters so the shader can map each eye's coordinates into the compressed layout.
* **Sampling.** The bi-planar path reconstructs luma and chroma and can apply a light
  contrast-adaptive sharpening filter to luma. The streamer can toggle it live. The opacity mask
  always uses the unsharpened signal. For unkeyed 4:2:0 the outer chroma taps fade out earlier
  in the periphery. Keyed streams retain the original filter. The packed fallback uses bilinear
  sampling. See the [filter model](../tools/qp-sampling/README.md).
* **Display.** The compositor's rasterization rate map controls how densely Metal draws into
  the destination. It is independent of the host's choice of video encoding.

`videoPipelinesForDisplay` keys the pipeline set by stream identity, format identity and chroma-key
parameters. A live key change can keep using the previous complete set while the new one compiles.
A different stream or format must wait for a match. This keeps the picture, border and clear
colour consistent even if the user changes the key again during compilation.

## Room tracking, input and proximity

[WorldTracker](../ALVRClient/WorldTracker.swift) maintains ARKit device, plane and accessory
data. It combines poses with Game Controller input and applies the playspace transform and
height offset for the game. Keep these corrections out of room-space distance calculations.

**Proximity chaperone** defaults to off. When enabled during video playback,
[ChaperoneSystem](../ALVRClient/ChaperoneSystem.swift) measures distances to bounded rectangles
using each detected plane's extent and transform. The result drives a cyan highlight that fades
as the wearer moves away.

| Sample in physical room coordinates | Warning distance | Source |
| --- | --- | --- |
| Estimated torso | 30 cm | A point 85 cm below the tracked headset |
| Left or right grip | 20 cm | A tracked accessory's grip, or an observed and held Steam Controller grip |

A nearby grip can also request a short pulse on that side. [ControllerPoseFuser](../ALVRClient/Input/ControllerPoseFuser.swift)
uses hand observations to locate the Steam Controller. An unobserved position or an unheld grip
cannot trigger a new warning through that path. The game receives controller input. Raw hands,
hand skeletons and pinch gestures stay out of gameplay.

The check excludes windows, floors, ceilings and very small planes. After ten seconds in the
seated region it suppresses the occupied seat while retaining nearby tables. Turning the switch
off resets the warning state and stops new pulses. Room tracking continues for the wireframe.
Warnings depend on World Sensing and current tracking. Missing or misclassified surfaces can
leave gaps.

## Recovery and performance diagnostics

* **Video packets arrive but decoding fails.** A run of about one second of failures can schedule
  a rebuild from cached parameter sets for H.264 or HEVC. The next video callback performs the
  rebuild outside the failed decoder's output handler. After 30 seconds without decoded output
  while packets are still arriving, the event loop can request a reconnect.
* **The stream stops.** The client clears the active stream, decoder and queued pictures.
  It stays in the space for up to 60 seconds to allow a restart. After that it returns to
  `Entry` and leaves the core listening. A subsequent connection starts with fresh settings.
* **The display cadence differs from the stream.** The effective stream rate uses the local
  override, then the negotiated hint, then the device default. For a 90 Hz stream the client
  requests 100 Hz from visionOS. Stream thresholds still use 90 Hz. The display request is a
  preference and the actual period can differ.
* **The picture stutters.** Start with the ten-second `va_ticks` window. Compare `fresh`,
  `resubmit`, `reprojected` and `none` with queue `drops`. For a timing breakdown, enable
  headset telemetry and reconnect.

### Headset telemetry

The client always sends a basic ten-second `va_ticks` summary. The PC uses it to count repeated
display periods. Optional telemetry adds aggregate timing and queue data to the same message.
It does not add a per-frame log or send images, poses or controller values in the report.

#### Capture a report

1. Use a compatible [AirFrameXR streamer](https://github.com/jfbobier/AirFrameXR/tree/2.1.1).
   In the footer, check **HMD** under **Debug logging**. Leave **PC** off to collect only
   headset timings. Both checkboxes default to off and the streamer saves them independently.
2. Connect the headset. If you changed **HMD** during a session, reconnect the headset to
   apply the change. The **PC** checkbox takes effect immediately.
3. Start a game and let it run through a complete ten-second window. Open the current game's
   `logs/games/<exe>/<yyyymmdd-hhmmss>.log` and search for `headset ticks (visionos)`.
   The [streamer log writer](https://github.com/jfbobier/AirFrameXR/blob/2.1.1/tools/host/src/logs.rs)
   writes this line only during a game run.

| PC | HMD | Local PC debug files | Next compatible headset report |
| --- | --- | --- | --- |
| Off | Off | Off | Basic |
| On | Off | On | Basic |
| Off | On | Off | Detailed |
| On | On | On | Detailed |

For automated runs, launch the streamer with `AIRFRAMEXR_HEADSET_TELEMETRY=1` to start with
**HMD** checked or `0` to start with it unchecked. Otherwise the window uses the saved preference.
The launch override leaves the saved value alone. You can still change **HMD** in the footer.

The client offers `airframexr_visionos_telemetry` as a JSON Boolean in its capabilities.
The [streamer](https://github.com/jfbobier/AirFrameXR/blob/2.1.1/alvr/packets/src/visionos.rs)
replies with `true` only when both sides support the feature and the PC requests it. The
[client core patch](../patches/visionos-telemetry.patch) copies this decision into the
`StreamingStarted` event. Missing or malformed values leave extra reporting off. An older peer
can continue streaming without the extension. The video packet header stays unchanged.

#### Read a report

The [PC log formatter](https://github.com/jfbobier/AirFrameXR/blob/2.1.1/tools/host/src/client_stats.rs)
converts microseconds to milliseconds and appends the details to the basic line. An illustrative
suffix using the formatter's test values looks like this.

```text
wait avg 0.50 ms, GPU p95 1.3 ms, past deadline 3/990, past presentation 1, full 32, catch-up 1, reuse 20, quality 95%
```

| Log field | Wire field in `perf` | Interpretation |
| --- | --- | --- |
| `wait avg` | `wait_us` | Average time in frame selection, including waiting for a picture |
| `GPU p95` | `gpu95_us` | 95th percentile of GPU duration, rounded up to 0.1 ms and capped at 20 ms |
| `past deadline` | `miss` / `samples` | GPU finishes after the rendering deadline divided by the number of valid samples |
| `past presentation` | `late` | GPU finishes after presentation time. These may also count toward `miss`. |
| `full` / `catch-up` | `full` / `catchup` | Picks that found both slots occupied and deliberate drops to drain the queue |
| `reuse` | `reuse` | Times the renderer reused the previous picture's Metal texture bindings |
| `quality` | `q` | Requested quality at the end of the window, in percent. Zero means unavailable and the PC omits the label. |

In the example, three of 990 GPU samples missed the rendering deadline. One also finished past
presentation. The counts overlap. They cannot establish how many frames the wearer saw drop.
The single catch-up drop is already part of the basic queue drop count.

For a stutter report, compare multiple windows from the same scene at a fixed stream resolution,
refresh rate and sharpening setting. Check the sample count before interpreting p95. If waits
rise while GPU time stays low, check picture arrival and decoding. If GPU time and deadline
misses rise together, check whether the requested quality changes. If the line stops after
the queue drop count, check the connection settings and both builds.

## Building and checking changes

The repository pins the Rust source as an [ALVR submodule](../.gitmodules). [apply_core_patches.sh](../scripts/apply_core_patches.sh)
applies the [local patches](../patches/) for statistics, live sharpening, picture metadata and optional headset telemetry.
[build_and_repack.sh](../build_and_repack.sh) builds the core and packages the framework used
by Xcode. Use a disposable build checkout for that script. It removes the submodule's build
directories and `ALVR/alvr/server`. Rebuild the generated C header and framework together
after a change to the interface.

The [Linux harness](../tools/protocol-harness/README.md) runs the real Swift event and
frame-selection code against a scripted core and simulated display. Run the checks from the
repository root. Set `SWIFTC` to your Swift compiler if it is unavailable as `swiftc`.

```sh
tools/protocol-harness/build.sh
tools/protocol-harness/run.sh
tools/protocol-harness/build/protocol_harness settings
tools/protocol-harness/build/protocol_harness policy
tools/protocol-harness/build/protocol_harness pacing
tools/protocol-harness/chaperone_check.sh
tools/protocol-harness/fov_check.sh
bash tools/qp-sampling/check-warp.sh
```

Keep [DisplaySim.swift](../tools/protocol-harness/Harness/DisplaySim.swift) in step with the
renderer when changing the pick or submission rules. The harness models Apple frameworks.
Use Xcode with the visionOS SDK and the built core to compile the app and Metal shaders.

```sh
xcodebuild -project ALVRClient.xcodeproj -scheme ALVRClient -configuration Debug \
  -destination 'generic/platform=visionOS' build
```

For a headset check, capture an ordinary frame and one with the wireframe or chaperone visible.
Inspect each eye's viewport, colour, depth and rate map. Check keyed edges with sharpening on
and off. Compare timing windows at the same stream resolution, rate and render quality. Then
test tracking loss, a streamer restart and leaving the space. Distribution instructions live in
[TestFlight](TESTFLIGHT.md) and [App Store](APPSTORE.md).
