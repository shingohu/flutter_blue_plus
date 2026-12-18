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

## Lifecycle and native queue follow-up

Connected operations reuse the adapter and connection subscriptions that
maintain the Dart caches when both streams match. A device has at most one
active operation under its lock. Every invocation still owns its deadline,
completion and cancellation state. A different stream source keeps dedicated
listeners. An uncontended mutex no longer allocates a waiter queue.

The lifecycle test counts subscriptions across 200 queued reads. The shared
path creates zero additional adapter or connection subscriptions, saving two
per request. It verifies that one disconnect leaves the other device active
and adapter shutdown fails both. Dart changes apply to all seven platforms.

### Android queue experiment

A temporary NE2211 release harness compared Android's default data-channel
handler with a serial background task queue. It intercepted writes to a
simulated device before GATT submission. Each block measured 1,000 writes
after 50 warm-ups. A main-thread workload ran for 8 ms, then posted its next
run with an 8 ms delay. In default, background, background, default order the
loaded p99 times were 8303, 8460, 8447 and 8364 µs. Idle background p99
also exceeded the default in both paired trials. Production keeps the
default handler.

A separate synthetic comparison toggled lifecycle sharing. Loaded p99 was
8383–8423 µs with dedicated subscriptions and 8353–8424 µs with sharing.
Loaded p95 varied substantially and was higher in three shared blocks.
The justification for sharing is the measured reduction in listener churn.
There is no reliable improvement in tail latency under that workload.

On a single LK_U186 connection the same release harness alternated
dedicated, shared, shared and dedicated listeners in 50-read blocks. Each
mode completed 100 reads. The public read p50 was 60.266 ms dedicated and
60.084 ms shared. The p95 was 66.370 and 66.840 ms respectively. Within
blocks the median callback-to-next-request interval was 2.604 and 2.586 ms.
All 200 results reached the matching characteristic. A separate 150-read
smoke test also passed. Radio timing remained the dominant cost.

### Live write admission

On Android and OHOS with protocol 31, an accepted append to a batch with
more than four outstanding packets can keep its admission reply pending.
The native queue continues submitting writes. Once four packets remain,
Dart can send the accumulated suffix in one message. A full 32-packet batch
needs no refill. Cancellation, errors and session teardown release pending
admission. Only the original batch completion count acknowledges bytes.
No timer delays the first packet. Ordinary writes, fixed batches and the
32-packet fairness boundary retain their existing behavior.

Darwin drains on CoreBluetooth readiness. Windows retains its existing
asynchronous write loop. Linux and Web keep their direct paths. These
platforms keep their prior packet scheduling.

The NE2211 harness simulated a 5 ms native completion delay and a producer
requesting a 1 ms interval. Each run verified the order of 256 packets.
Four interleaved runs per mode counted all requests, including attempted
appends. Each run used eight initial batches, with no rejected appends.

| Admission | Requests per run | Elapsed ms per run |
| --- | --- | --- |
| Immediate | 256, 256, 256, 256 | 1295, 1361, 1371, 1374 |
| At four remaining | 91, 89, 91, 89 | 1327, 1361, 1340, 1335 |

This workload used 64.8% fewer outbound messages. Elapsed time remained
similar. With a 2 ms simulated completion delay and the same producer,
the queue often stayed shallow and both modes needed 256 accepted requests.
These measurements describe channel traffic, not peripheral throughput.

Regression validation covered nine Dart libraries, 148 Flutter tests, 40
OHOS tests, an OHOS debug HAR, Android JVM callback tests, Darwin native
tests, iOS syntax, host C++ dispatcher syntax and a Web release build.
The test APK was removed after each run. Only Android used a physical
peripheral, limited to service discovery and Device Name reads.

## Interrupted single operations

Android sends `[-1, "gattInterrupted", reason, 0]` when a lifecycle change
interrupts an accepted single read or write. The reply can precede the
connection event on the main thread. The public operation keeps its original
deadline and lock until the connection or adapter event settles it, or the
deadline expires. A service change alone does not imply disconnection.
Android consumes a late callback for the interrupted target without emitting
a second result. Engine shutdown, rejected submissions, actual GATT failures
and burst cancellation remain separate. The earlier Android single-operation
abort tuple is recognized only by the Android backend.

The [interruption tests](../../packages/flutter_blue_plus/test/gatt_interruption_test.dart)
exercise both reply formats, event ordering, queue isolation, service resets,
adapter shutdown and reconnect. The [JVM probe](../../packages/flutter_blue_plus_android/test/run_callback_tests.py)
also executes the native connection callback with a pending request.
