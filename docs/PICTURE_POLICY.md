# AirFrameXR visionOS picture policy

The client makes two decisions at different times. When VideoToolbox finishes decoding a
picture, `enqueueDecoded` decides what to keep in the two-slot queue. When the compositor
requests a frame, `pollFrameForDisplay` decides what to draw. Both functions live in
[EventHandler.swift](../ALVRClient/EventHandler.swift).

## What the streamer sends

The streamer and client negotiate version 1 of picture metadata through ALVR capability and
configuration JSON. The header stays 13 bytes. The last byte holds the IDR flag in bit zero
and the picture kind in bits one and two. Without a matching offer and reply, the original
Boolean remains in use and the client treats the kind as unknown.

A real picture comes from the game. A generated picture comes from the PC's frame generator
and has its own timestamp. The 2.1.1 streamer skips resends when a game misses its slot.
The client still recognises a resend from another build. Locally reusing the previous image
keeps its timestamp and lets the headset update the projection with a new pose.

## Default behaviour in 2.1.1

| When | Action |
| --- | --- |
| A third picture arrives at a full queue | Evict the oldest, then append the new picture. |
| The previous picture has no submission yet and the queue holds fewer than two pictures | Resubmit the previous picture. |
| The queue has two pictures for 30 consecutive display ticks, the older kind is known and the newer one is real | Drop the older one, show the real picture and start a one-second cooldown. |
| Other ticks with a picture available | Show the oldest queued picture. |
| The queue is empty during a stream | Wait up to the [deadline-aware limit](ARCHITECTURE.md#choose-a-picture) of 8 ms. Reproject the last image if available. |

For example, after a sustained backlog, a generated picture followed by a real picture can
trigger catch-up. A real picture followed by a generated picture stays in order. The rule
also keeps the normal order when metadata is unavailable. A stream stop clears the queue and
last image. A new stream starts with fresh timing and catch-up state.

## Optional queue overflow experiment

The [Build workflow](../.github/workflows/build.yml) also builds an experimental variant.
`AIRFRAMEXR_ENDPOINT_TEST` changes only the first row above. When two pictures are queued
and a third arrives in real, generated, real order, the experiment evicts the generated
picture to keep both real ones. Other triples follow the default rule. Some simulated
sessions developed hitches with this policy, so the comparison still needs headset testing.

`AIRFRAMEXR_TELEMETRY` adds the `retained_real` count to a detailed report in that build.
The streamer must still enable [headset telemetry](ARCHITECTURE.md#headset-telemetry).
For a controlled comparison, use identical reporting settings and vary only
`AIRFRAMEXR_ENDPOINT_TEST`.

## Check both policies on Linux

From the repository root, run the [protocol harness](../tools/protocol-harness/README.md).

```sh
cd tools/protocol-harness
bash build.sh
build/protocol_harness policy
build/protocol_harness pacing
bash run.sh
AIRFRAMEXR_ENDPOINT_TEST=1 bash build.sh
build/protocol_harness_endpoints policy
build/protocol_harness_endpoints pacing
```
