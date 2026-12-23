# AirFrameXR visionOS 2.1.0

Native peers negotiate v1 picture metadata in ALVR capability and configuration JSON. The extended header stays 13 bytes. Its last byte carries IDR at bit zero and picture kind at bits one and two. Missing or unsupported offers use the original boolean. Rebuild client_core and its C header together using the patch script. The callback copies the kind before VideoToolbox takes ownership of the decode.

The default app keeps the existing two-picture FIFO, eight millisecond maximum poll and resubmission rule. An image from a retired decoder cannot enter the new queue. Stop also releases the previous image reference. The experimental variant retains both endpoints only if a third decoded picture forces eviction of a real, generated, real triple. All other triples use FIFO. Resends are separate from real endpoints. The experiment introduced first hitches in a subset of simulated sessions, so it needs paired device testing.

The Build workflow creates two unsigned apps. The experiment has Swift conditions `AIRFRAMEXR_ENDPOINT_TEST` and `AIRFRAMEXR_TELEMETRY`. The latter logs the number of real endpoints retained in each ten-second window. For a matched on-device comparison, enable telemetry on both sides of the A/B and vary only the endpoint condition. No App Store or TestFlight action is needed for a compile check.

From the repository root on Linux, the protocol harness exercises the production Swift queue.

```sh
cd tools/protocol-harness
bash build.sh
build/protocol_harness policy
bash run.sh
AIRFRAMEXR_ENDPOINT_TEST=1 bash build.sh
build/protocol_harness_endpoints policy
```
