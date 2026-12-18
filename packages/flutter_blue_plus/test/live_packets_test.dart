import 'dart:async';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_blue_plus/src/packet_decoder.dart' as worker;
import 'package:flutter_blue_plus_android/flutter_blue_plus_android.dart';
import 'package:flutter_blue_plus_platform_interface/ble_transport.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

String decodePacket(Uint8List bytes) {
  if (bytes.first == 9) throw FormatException('bad packet');
  return '${Isolate.current.debugName} ${bytes.first}';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const control = MethodChannel('flutter_blue_plus/methods');
  const channel = BleTransport.channel;
  final backend = FlutterBluePlusAndroid();
  const remote = DeviceIdentifier('live');
  final target = BluetoothCharacteristic(remoteId: remote, serviceUuid: Guid('180f'), characteristicUuid: Guid('2a19'));

  Future<void> event(List<Object?> frame) async {
    await messenger.handlePlatformMessage(channel.name, channel.codec.encodeMessage(frame), null);
    await Future<void>.delayed(Duration.zero);
  }

  Future<void> state(int value) => event([
        'OnConnectionStateChanged',
        {'remote_id': 'live', 'connection_state': value}
      ]);

  final calls = <List>[];
  final gates = <Completer<Object?>>[];
  Future<void> settle() => Future<void>.delayed(Duration.zero);

  setUpAll(() async {
    FlutterBluePlusPlatform.instance = backend;
    messenger.setMockMethodCallHandler(control, (call) async {
      if (call.method == 'flutterRestart') {
        expect(call.arguments, 2);
        return 0;
      }
      return true;
    });
    messenger.setMockDecodedMessageHandler(channel, (frame) async {
      if (frame == 0) return 7;
      calls.add(frame as List);
      if (frame.first == 3) {
        final gate = Completer<Object?>();
        gates.add(gate);
        return gate.future;
      }
      if (frame.first == 2) return [0, frame[8], 0, 'ok'];
      return true;
    });
    await FlutterBluePlus.isSupported;
    await state(1);
  });

  setUp(() {
    calls.clear();
    gates.clear();
  });

  test('live append preserves snapshot, capacity, order, and close', () async {
    final acks = <int>[];
    final sub = backend.onCharacteristicWritten.listen((e) => acks.add(e.value.first));
    final session = target.openWriteSession(maxPendingPackets: 3);
    final bytes = Uint8List.fromList([1]);
    session.add(bytes);
    bytes[0] = 88;
    await settle();
    session.add([2]);
    session.add([3]);
    expect(session.tryAdd([4]), false);
    expect(() => session.add([4]), throwsStateError);
    final capacity = session.ready;
    final flush = session.flush();
    await settle();
    expect(calls.map((e) => e.first), [3, 6]);
    expect(calls.last, [
      6,
      'live',
      calls.first[7],
      1,
      [
        [2],
        [3]
      ]
    ]);
    gates.first.complete([3, 3, 0, '']);
    await Future.wait([capacity, flush]);
    expect(session.pendingPackets, 0);
    await target.write([4]);
    expect(acks, [1, 2, 3, 4]);
    await session.close();
    await session.close();
    expect(() => session.add([5]), throwsStateError);
    await sub.cancel();
  });

  test('an append racing final completion starts only the unaccepted suffix', () async {
    final session = target.openWriteSession();
    session.add([11]);
    await settle();
    session.add([12]);
    await settle();
    final closed = session.close();
    gates.first.complete([3, 1, 0, '']);
    await settle();
    expect(calls.map((e) => e.first), [3, 6, 3]);
    expect(calls.last[6], [
      [12]
    ]);
    gates.last.complete([3, 1, 0, '']);
    await closed;
  });

  test('32-packet boundary yields the device lock to pending regular writes', () async {
    final session = target.openWriteSession(maxPendingPackets: 40);
    for (var i = 0; i < 40; i++) {
      session.add([i]);
    }
    await settle();
    final normal = target.write([99]);
    final closed = session.close();
    gates.first.complete([3, 32, 0, '']);
    await normal;
    await settle();
    expect(calls.map((e) => e.first), [3, 2, 3]);
    expect(calls.last[6], hasLength(8));
    gates.last.complete([3, 8, 0, '']);
    await closed;
  });

  test('partial failure fails all waiters and never resends', () async {
    final session = target.openWriteSession(maxPendingPackets: 2);
    session.add([1]);
    session.add([2]);
    final assertions = [session.ready, session.flush(), session.close()]
        .map((f) => expectLater(f, throwsA(isA<PlatformException>())))
        .toList();
    await settle();
    gates.first.complete([3, 1, 7, 'failed']);
    await Future.wait(assertions);
    expect(calls, hasLength(1));
    expect(target.lastValue, [1]);
  });

  test('disconnect while waiting for the mutex cannot submit on reconnect', () async {
    final blocking = target.writePackets([
      [55]
    ]);
    final failure = expectLater(blocking, throwsA(anything));
    await settle();
    final session = target.openWriteSession();
    session.add([42]);
    final ended = expectLater(session.done, throwsStateError);
    await state(0);
    await state(1);
    gates.first.complete([3, 1, 0, '']);
    await Future.wait([failure, ended]);
    await settle();
    expect(calls.where((c) => c.first == 3), hasLength(1));
  });

  test('service reset stops an active session and suppresses its late completion', () async {
    final acks = <int>[];
    final sub = backend.onCharacteristicWritten.listen((e) => acks.add(e.value.first));
    final session = target.openWriteSession();
    session.add([40]);
    await settle();
    session.add([41]);
    await settle();
    final ended = expectLater(session.done, throwsStateError);
    await event(['OnServicesReset', {'remote_id': 'live'}]);
    await ended;
    gates.first.complete([3, 2, 0, '']);
    await target.write([42]);
    expect(acks, [42]);
    expect(calls.map((e) => e.first), [3, 6, 2]);
    await sub.cancel();
  });

  test('timeout cancels the burst and fences the connection until reconnect', () async {
    final session = target.openWriteSession(timeout: const Duration(milliseconds: 30));
    session.add([1]);
    await expectLater(session.close(), throwsA(isA<FlutterBluePlusException>()));
    await settle();
    expect(calls.last, [4, 'live', calls.first[7]]);
    gates.first.complete([3, 1, 0, '']);
    await expectLater(target.write([2]), throwsA(isA<FlutterBluePlusException>()));
    await state(0);
    await state(1);
    await target.write([3]);
    expect(calls.map((e) => e.first), [3, 4, 2]);
  });

  test('notification groups keep individual values and the decoder uses a worker', () async {
    final regular = <int>[];
    final sub = target.onValueReceived.listen((v) => regular.add(v.first));
    final results = <String>[];
    final errors = <Object>[];
    final completed = Completer<void>();
    final decoder = target.decodeValues(decodePacket).listen((v) {
      results.add(v);
      if (results.length == 2) completed.complete();
    }, onError: errors.add);
    await event([
      7,
      'live',
      null,
      '180f',
      '2a19',
      0,
      [
        for (var i in [1, 9, 3]) Uint8List.fromList([i])
      ],
      'ok'
    ]);
    await completed.future.timeout(const Duration(seconds: 4));
    expect(regular, [1, 9, 3]);
    expect(results, ['BLE packet decoder 1', 'BLE packet decoder 3']);
    expect(errors.single, isA<RemoteError>());
    expect(target.lastValue, [3]);
    await decoder.cancel();
    await sub.cancel();
  });

  test('decoder overflow releases the source and cancellation during spawn is safe', () async {
    final source = StreamController<List<int>>.broadcast(sync: true);
    final failed = expectLater(
        worker.decodeValues(source.stream, decodePacket, 1), emitsInOrder([emitsError(isA<StateError>()), emitsDone]));
    source.add([1]);
    source.add([2]);
    await failed;
    expect(source.hasListener, false);
    await worker.decodeValues(source.stream, decodePacket, 1).listen((_) {}).cancel();
    expect(source.hasListener, false);
    await source.close();
  });
}
