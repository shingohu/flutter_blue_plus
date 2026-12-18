# Compact BLE messages on the existing data channel

This branch starts at `a1e9c694`. It excludes the optional FFI transport, native
pipes and build dependencies from the separate experiment at `6f3e7cc3`.
Application calls and per-operation completion contracts stay the same.

## Negotiation and scheduling

Dart calls `flutterRestart(4)` on Android, OHOS and Windows and
`flutterRestart(3)` on Darwin via the control MethodChannel, installs its handler
and probes `flutter_blue_plus/data.v1` with zero. The channel keeps the
[original frame definitions](ble-data-v1-2026-12-18.md) and FIFO ordering.
The restart argument prevents a new native plugin from sending compact
notifications to an older Dart client.

| Probe result | Operations available |
| --- | --- |
| null | Legacy methods |
| 1 | Single operations |
| 3 | Single operations and fixed batches |
| 7 | Adds live appends and grouped Android notifications |
| 15 | Adds compact requests and compact Android notifications |
| 31 | Adds correlated single-operation replies, raw read bytes and status-only write success |

Android, OHOS and Windows answer 31 for restart argument 4. All channel
backends answer 15 for restart argument 3, 7 for 2
and 3 for older clients. The previous streaming implementations can answer 3
when given the new argument. Dart then drains sessions in fixed batches.
Control calls and verbose single operations retain their existing paths.
Linux and Web retain their direct backends. All seven platforms share the
Dart cache for last values, which now uses typed keys and direct subscriptions
to successful read, notification and write events.

Each first request registers its full address in the same message. The 256
slots rotate in FIFO order. They identify a device, optional primary service,
service, characteristic and instance. They hold no OS object. Android checks
its most recent characteristic against the current GATT discovery index
before reuse. Reconnection, rediscovery and service changes invalidate that
native lookup. Dart discards a device's slots on connection events and service
reset, and discards all slots on engine detach or restart. A missing or
rejected transport reply invalidates the affected slot. No submitted write
is replayed on another channel.

| Message | StandardMessageCodec value |
| --- | --- |
| Register and execute | List `[9, slot, fullRequest]` |
| Read | Uint8List `[1, slot]` |
| Write | Uint8List `[2, slot, flags, ...value]` |
| Batch | List `[3, slot, packets, token, timeoutMs]` |
| First Android notification or group | Full event list with one trailing slot |
| Next Android notification | Uint8List `[5, slot, ...value]` |
| Next Android group | List `[7, slot, values]` |

The low flag bit selects write without response. Bit 1 permits a long write
with response. Dart encodes the single-operation byte array prefix and payload
in one buffer. The length field expands when the payload reaches 251 bytes.
Requests above 512 payload bytes retain the existing full-frame validation path.
Android allocates notification slots separately. Grouping preserves order and
Dart still publishes one event per value. Other native platforms retain their
existing inbound events.

A live session allows one append awaiting admission per batch. Packets arriving
during that round trip share the next append without a fill timer. The original
batch reply determines the acknowledged prefix. Only an unaccepted suffix
continues in the next batch after success. Ordinary writes stay independent.
The existing cap is 32 packets per batch. The mocked admission test submits
four consecutive additions in two append messages.

## Initial measurements on NE2211

The Flutter codec test uses a 17-character device address, null primary service,
two 128-bit UUIDs and instance 0. Sizes include codec headers. Registration adds
12 bytes to a full first request and requires no additional round trip.

| Repeated request | Full frame | Compact frame |
| --- | ---: | ---: |
| Read | 108 B | 4 B |
| Write with 20 B payload | 140 B | 25 B |

Two release runs used a device advertising the LK_U186 prefix. Each run used
one connection, five warm-up reads and six blocks of 50 reads of Device Name
(0x2A00) in native, full, compact, compact, full, native order. Full and
compact paths shared the Dart cache within each run. Full mode disabled the
Android characteristic shortcut. The second run includes the final Dart
cache key and notification identifier changes. No peripheral writes were made.

| Run | Path | Mean read ms | Median callback interval ms | Median callback to next submission ms |
| --- | --- | ---: | ---: | ---: |
| 1 | Android GATT | 59.963 | 59.739 | 0.013 |
| 1 | Full | 59.985 | 59.800 | 3.155 |
| 1 | Compact | 59.904 | 60.076 | 3.003 |
| 2 | Android GATT | 60.014 | 60.087 | 0.015 |
| 2 | Full | 60.276 | 59.924 | 2.950 |
| 2 | Compact | 59.913 | 59.989 | 2.901 |

Native reads measure GATT submission through callback entry. Plugin reads
measure the public Dart call through completion. Callback intervals and gaps
use the same native clock across paths and exclude each block's first read.
The BLE cycle remained around 60 ms. The gap to the next request still
differs by roughly 3 ms from a native loop inside the callback. In run 2,
process CPU time over 100 reads was 103 ms native, 391 ms full and 412 ms
compact. These short runs establish no CPU saving.

After each read trial a test harness injected four blocks of 500 synthetic
20-byte callbacks at 5 ms intervals. All 4,000 values arrived in order.
The two clocks were aligned using the shortest of 40 round trips. Calibration
and scheduling noise limit sub-millisecond comparisons.

| Run | Full p50 µs | Compact p50 µs | Full p95 µs | Compact p95 µs |
| --- | --- | --- | --- | --- |
| 1 | 577, 571 | 481, 531 | 1127, 709 | 818, 633 |
| 2 | 467, 585 | 529, 568 | 803, 941 | 657, 999 |

A separate release harness intercepted writes to a simulated device before
GATT submission. For 400 single writes per block after warm-up, full-frame
medians were 146 and 80 µs, compact medians 89 and 144 µs. With simulated
2 ms acknowledgments, each 256-packet run verified the full sequence.
Fixed groups of four used 64 batches. The live session used eight batches
and 56 appends, also 64 outbound requests at that producer rate. Real write
latency and sustained radio throughput remain unmeasured. The repeatable
gain here is the reduced encoded size. Latency results vary by run.

## Validation scope

- Nine package libraries passed Dart analysis. 143 Flutter tests passed,
  including codec boundaries, slot rollover, lost replies, service resets,
  pending appends and duplicate characteristic instances.
- Android JVM probes and instrumented release APKs passed. Darwin native
  tests and an iOS arm64 syntax check passed.
- OHOS passed 38 mocked integration and regression tests and a debug HAR build.
- Windows message handling passed a host C++ syntax check and isolated execution
  of the production decoder with Flutter client wrapper types. A full Windows
  SDK build and Windows BLE hardware remain untested.
- The Web release example built. Linux ran its regression tests. Only Android
  used a physical BLE peripheral.


## Short replies and operation scheduling

The probe result 31 guarantees that a single read or write completes through
the message reply. Dart uses that result directly under the existing operation
lock and deadline. It publishes one stream event and avoids a second listener
and wait on that stream. Older protocols, verbose logging and Darwin retain
the event-based path. All platforms now observe raw connection transitions
after checking the initial state, avoiding a replay controller per operation.

On success, a read returns Uint8List and a write returns integer zero after
the native callback or OS operation completes. Dart takes the written bytes
from the original encoded request or its first-registration snapshot.
A caller modifying the input during the operation cannot change that event.
Failures retain the previous status and error details. A stale reply cannot
publish after disconnect and a malformed reply never triggers a retry.
The number of native calls per ordinary operation remains one. Batch and live
queue scheduling keep their prior ordering and backpressure rules.

For 20 bytes and the Android success string, the codec test measures
48 bytes for the old success reply, 22 for a read and 5 for a write with
the new protocol. The size includes the StandardMessageCodec header.

### Paired measurements

On NE2211 a release harness toggled between capabilities 15 and 31 in the
same build. Both paths shared the connection listener change. It read 0x2A00
on an LK_U186 device in blocks of 50. Two connections used opposite orders
(15, 31, 31, 15 and 31, 15, 15, 31). Each path produced 200 reads and
196 within-block intervals. Times below are microseconds.

| Metric | 15 p50 | 31 p50 | 15 p95 | 31 p95 | 15 p99 | 31 p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GATT callback to next submission | 2902 | 2783 | 3582 | 3531 | 3868 | 4183 |
| Dart channel reply to next send | 387 | 355 | 558 | 567 | 764 | 708 |
| Public read end to end | 59944 | 60191 | 65661 | 66184 | 74400 | 91226 |

The median scheduling interval fell 119 µs. The end-to-end median and the
slowest reads were higher in this sample. These results do not establish
an improvement in radio latency. No writes were sent to the peripheral.

A separate release build intercepted 20-byte writes on a simulated Android
device before GATT submission. After warm-up it alternated four 400-write
blocks per mode. Median times per block were 90, 83, 82 and 87 µs with
full replies and 73, 80, 79 and 77 µs with short replies. Each write checked
the cached first byte. Four additional 256-packet runs verified sequence
order for both fixed batches and live appends. Real write latency remains
unmeasured.

The follow-up regression suite covers 148 Flutter tests and 39 OHOS tests.
Windows validation covers Dart transport tests and host syntax checks of
the message dispatcher. The WinRT async GATT code still requires a Windows
build and hardware validation.
