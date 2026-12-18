import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_blue_plus_android/flutter_blue_plus_android.dart';
import 'package:flutter_blue_plus_darwin/flutter_blue_plus_darwin.dart';
import 'package:flutter_blue_plus_ohos/flutter_blue_plus_ohos.dart';
import 'package:flutter_blue_plus_platform_interface/ble_transport.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_blue_plus_winrt/flutter_blue_plus_winrt.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const control = MethodChannel('flutter_blue_plus/methods');
  const channel = BleTransport.channel;
  const remote = DeviceIdentifier('D');
  final target = BluetoothCharacteristic(
      remoteId: remote,
      primaryServiceUuid: Guid('1801'),
      serviceUuid: Guid('180f'),
      characteristicUuid: Guid('2a19'),
      instanceId: 7);
  final request = BmWriteCharacteristicRequest(
      remoteId: remote,
      primaryServiceUuid: target.primaryServiceUuid,
      serviceUuid: target.serviceUuid,
      characteristicUuid: target.characteristicUuid,
      instanceId: 7,
      writeType: BmWriteType.withResponse,
      allowLongWrite: false,
      value: [7, 8]);
  final methods = <String>[];
  final calls = <List>[];
  Future<void> event(List<Object?> frame) async {
    await messenger.handlePlatformMessage(channel.name, channel.codec.encodeMessage(frame), null);
    await Future<void>.delayed(Duration.zero);
  }

  Future<void> state(int state) => event([
        'OnConnectionStateChanged',
        {'remote_id': 'D', 'connection_state': state}
      ]);

  setUp(() {
    calls.clear();
    methods.clear();
    messenger.setMockMethodCallHandler(control, (call) async {
      methods.add(call.method);
      return call.method == 'flutterRestart' ? 0 : true;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(control, null);
    messenger.setMockDecodedMessageHandler(channel, null);
    channel.setMessageHandler(null);
    control.setMethodCallHandler(null);
  });

  for (final factory in <FlutterBluePlusPlatform Function()>[
    FlutterBluePlusAndroid.new,
    FlutterBluePlusDarwin.new,
    FlutterBluePlusOhos.new,
    FlutterBluePlusWinrt.new
  ]) {
    test('v1 inline completion, typed bytes, identity, no replay on missing response $factory', () async {
      final backend = factory();
      messenger.setMockDecodedMessageHandler(channel, (frame) async {
        if (frame == 0) return 3;
        calls.add(frame as List);
        if (calls.length > 1) return null;
        return [0, frame[8], 0, 'ok'];
      });
      await backend.isSupported(BmIsSupportedRequest());
      final ack = backend.onCharacteristicWritten.first;
      expect(await backend.writeCharacteristic(request), true);
      final result = await ack;
      expect(result.primaryServiceUuid, target.primaryServiceUuid);
      expect(result.instanceId, 7);
      expect(result.value, [7, 8]);
      expect(calls.single.sublist(0, 8), [2, 'D', '1801', '180f', '2a19', 7, 0, 0]);
      expect(calls.single[8], isA<Uint8List>());
      await expectLater(backend.writeCharacteristic(request), throwsA(isA<PlatformException>()));
      expect(methods, ['flutterRestart', 'isSupported']);
      expect(calls.length, 2);
    });

    test('legacy plugin fallback before submission $factory', () async {
      final backend = factory();
      await backend.isSupported(BmIsSupportedRequest());
      await backend.writeCharacteristic(request);
      expect(methods, ['flutterRestart', 'isSupported', 'writeCharacteristic']);
    });
  }

  test('a late batch completion cannot publish after disconnection and reconnect', () async {
    final backend = FlutterBluePlusAndroid();
    final gate = Completer<Object?>();
    messenger.setMockDecodedMessageHandler(channel, (frame) async => frame == 0 ? 3 : await gate.future);
    await backend.isSupported(BmIsSupportedRequest());
    final seen = <BmCharacteristicData>[];
    final sub = backend.onCharacteristicWritten.listen(seen.add);
    final completed = backend.writePackets(request, [Uint8List(1)], const Duration(seconds: 1))!;
    await state(0);
    await state(1);
    gate.complete([3, 1, 0, '']);
    await expectLater(completed.done, throwsA(isA<PlatformException>()));
    await sub.cancel();
    expect(seen, isEmpty);
  });

  test('ordinary calls, burst snapshot, ordering, partial failure and timeout cancellation', () async {
    final backend = FlutterBluePlusAndroid();
    FlutterBluePlusPlatform.instance = backend;
    final gate = Completer<Object?>();
    final entered = Completer<void>();
    final stalled = Completer<Object?>();
    var bursts = 0;
    messenger.setMockDecodedMessageHandler(channel, (frame) async {
      if (frame == 0) return 3;
      calls.add(frame as List);
      if (frame[0] == 1) {
        await event([
          5,
          ...frame.sublist(1),
          Uint8List.fromList([42]),
          1,
          0,
          'ok'
        ]);
        return [
          0,
          Uint8List.fromList([43]),
          0,
          'ok'
        ];
      }
      if (frame[0] == 2) return [0, frame[8], 0, 'ok'];
      if (frame[0] == 4) return true;
      bursts++;
      if (bursts == 1) {
        entered.complete();
        return gate.future;
      }
      if (bursts == 2) return [3, 1, 7, 'failed'];
      return stalled.future;
    });
    await FlutterBluePlus.isSupported;
    await state(1);
    final seen = <List<int>>[];
    final sub = backend.onCharacteristicWritten.listen((e) => seen.add(e.value));
    final values = <List<int>>[];
    final received = target.onValueReceived.listen(values.add);
    await expectLater(target.writePackets([]), throwsArgumentError);
    await expectLater(target.writePackets(List.filled(33, [0])), throwsArgumentError);
    expect(await target.read(), [43]);
    expect(values, [
      [42],
      [43]
    ]);
    final original = Uint8List.fromList([1]);
    final burst = target.writePackets([
      original,
      [2],
      [3]
    ]);
    original[0] = 255;
    await entered.future;
    final normal = target.write([4]);
    await Future<void>.delayed(Duration.zero);
    expect(calls.map((c) => c.first), [1, 3]);
    expect(calls.last[6], [
      [1],
      [2],
      [3]
    ]);
    gate.complete([3, 3, 0, 'ok']);
    await Future.wait([burst, normal]);
    expect(calls.map((c) => c.first), [1, 3, 2]);
    expect(seen, [
      [1],
      [2],
      [3],
      [4]
    ]);
    expect(target.lastValue, [4]);
    await expectLater(
        target.writePackets([
          [5],
          [6]
        ]),
        throwsA(isA<PlatformException>()));
    expect(seen.last, [5]);
    await expectLater(
        target.writePackets([
          [7]
        ], timeout: const Duration(milliseconds: 15)),
        throwsA(isA<FlutterBluePlusException>()));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(calls.last, [4, 'D', calls[calls.length - 2][7]]);
    stalled.complete([3, 1, 0, 'ok']);
    await expectLater(target.write([8]), throwsA(isA<FlutterBluePlusException>()));
    expect(seen.last, [5]);
    await state(0);
    await state(1);
    await target.write([9]);
    expect(seen.last, [9]);
    await sub.cancel();
    await received.cancel();
  });
}
