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
   of 1.0. The drawable size in the log shows what the system supplied.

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
`pollFrameForDisplay` makes the following decisions in order for the captured stream.

| Condition | Result in `va_ticks` | What the renderer gets |
| --- | --- | --- |
| The previous timestamp has no submission yet and fewer than two pictures are queued | `resubmit` | The previous picture, leaving the queue intact |
| A picture is available | `fresh` | The oldest queued picture |
| The queue stays empty for the 8 ms poll budget and a previous picture exists | `reprojected` | The previous picture, drawn with the updated pose |
| No picture is available after the wait, or the stream has changed | `none` | No video for this tick |

### Track, draw and submit

1. The renderer gets the drawables for this frame. The primary drawable supplies presentation
   timing. For a picture without cached view parameters, `alvr_report_compositor_start` retrieves
   the views associated with its timestamp.
2. `WorldTracker` prepares tracking for the PC. The renderer queries ARKit for a device anchor
   at presentation time and associates it with the drawable. During startup it waits for usable
   eye geometry, tracking warm-up, a decoder format and matching pipelines before showing video.
   The room wireframe can fade in while waiting or after prolonged reprojection.
3. `prepareVideo` maps the pixel buffer through the Core Video Metal texture cache once for the
   frame. The renderer also reads the live sharpening flag and evaluates proximity and haptics
   once. Multiple drawables and both eyes share these results.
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
  always uses the unsharpened signal. The packed fallback uses bilinear sampling.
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
  `resubmit`, `reprojected` and `none` with queue `drops`. Check `gpu_samples` before interpreting
  `gpu_mean_ms` and `gpu_max_ms`. `gpu_past_deadline` counts GPU finishes after the rendering
  deadline and `late` counts finishes after presentation time. A frame may count in both.
  Neither count establishes how many frames the wearer saw drop. With valid samples the streamer log also
  prints `headset render` in the third window and during overruns.

## Building and checking changes

The repository pins the Rust source as an [ALVR submodule](../.gitmodules). [apply_core_patches.sh](../scripts/apply_core_patches.sh)
applies the [local patches](../patches/) for statistics, live sharpening and picture metadata.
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
