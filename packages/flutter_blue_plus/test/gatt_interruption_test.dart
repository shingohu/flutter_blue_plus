import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_blue_plus_android/flutter_blue_plus_android.dart';
import 'package:flutter_blue_plus_platform_interface/ble_transport.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const control = MethodChannel('flutter_blue_plus/methods');
  const data = BleTransport.channel;
  final target = BluetoothCharacteristic(
      remoteId: const DeviceIdentifier('D'), serviceUuid: Guid('00ff'), characteristicUuid: Guid('ff03'));
  final replies = <Completer<Object?>>[];
  const interrupted = [-1, 'gattInterrupted', 'Disconnected', 0];
  const reset = [-1, 'gattInterrupted', 'Services changed', 0];
  const previous = [-1, 'transport', 'GATT session ended', 0];
  Future<void> drain() => Future<void>.delayed(Duration.zero);
  Future<void> event(String name, Map fields) async {
    await messenger.handlePlatformMessage(data.name, data.codec.encodeMessage([name, fields]), null);
    await drain();
  }

  Future<void> state(int value, [String remote = 'D']) =>
      event('OnConnectionStateChanged', {'remote_id': remote, 'connection_state': value});

  Matcher failure(String function, FbpErrorCode code, String text) => isA<FlutterBluePlusException>()
      .having((e) => e.platform, 'platform', ErrorPlatform.fbp)
      .having((e) => e.function, 'function', function)
      .having((e) => e.code, 'code', code.index)
      .having((e) => e.description, 'description', text);

  setUpAll(() async {
    FlutterBluePlusPlatform.instance = FlutterBluePlusAndroid();
    messenger.setMockMethodCallHandler(control, (call) async => call.method == 'flutterRestart' ? 0 : true);
    messenger.setMockDecodedMessageHandler(data, (frame) async {
      if (frame == 0) return 31;
      final result = Completer<Object?>();
      replies.add(result);
      return result.future;
    });
    await FlutterBluePlus.isSupported;
  });
  setUp(() async {
    replies.clear();
    await state(1);
  });
  tearDown(() async {
    await state(0);
    expect(replies.every((r) => r.isCompleted), isTrue);
  });
  tearDownAll(() {
    messenger.setMockMethodCallHandler(control, null);
    messenger.setMockDecodedMessageHandler(data, null);
    data.setMessageHandler(null);
    control.setMethodCallHandler(null);
  });

  for (final frame in [interrupted, previous]) {
    test('disconnect is visible before an accepted write fails (${frame[1]})', () async {
      final trace = <String>[];
      final states = target.device.connectionState.listen((s) => trace.add(s.name));
      final acks = FlutterBluePlus.events.onCharacteristicWritten.listen((_) => trace.add('ack'));
      final result = expectLater(target.write([1]).whenComplete(() => trace.add('failed')),
          throwsA(failure('writeCharacteristic', FbpErrorCode.deviceIsDisconnected, 'Device is disconnected')));
      await drain();
      replies.single.complete(frame);
      await drain();
      await state(0, 'other');
      expect(trace, ['connected']);
      await state(0);
      await result;
      expect(trace, ['connected', 'disconnected', 'failed']);
      expect(replies, hasLength(1));
      await states.cancel();
      await acks.cancel();
    });
  }

  test('a local disconnect interrupts a read without unlocking the next write early', () async {
    final read = expectLater(target.read(),
        throwsA(failure('readCharacteristic', FbpErrorCode.deviceIsDisconnected, 'Device is disconnected')));
    await drain();
    final queued = expectLater(target.write([2]),
        throwsA(failure('writeCharacteristic', FbpErrorCode.deviceIsDisconnected, 'Device is disconnected')));
    final disconnect = target.device.disconnect(queue: false, androidDelay: 0);
    await drain();
    replies.single.complete(interrupted);
    await drain();
    expect(replies, hasLength(1));
    await state(0);
    await Future.wait([read, queued, disconnect]);
    expect(replies, hasLength(1));
  });

  test('an interrupted transfer uses the actual adapter status', () async {
    final read = expectLater(
        target.read(), throwsA(failure('readCharacteristic', FbpErrorCode.adapterIsOff, 'Bluetooth adapter is off')));
    await drain();
    replies.single.complete(interrupted);
    await event('OnAdapterStateChanged', {'adapter_state': 6});
    await read;
    await event('OnAdapterStateChanged', {'adapter_state': 4});
  });

  for (final resetFirst in [true, false]) {
    test('a service change without a receipt keeps the operation deadline and reconnect fence ($resetFirst)', () async {
      final read = expectLater(target.read(timeout: const Duration(milliseconds: 60)),
          throwsA(failure('readCharacteristic', FbpErrorCode.timeout, 'Timed out after 60ms')));
      await drain();
      if (resetFirst) await event('OnServicesReset', {'remote_id': 'D'});
      replies.single.complete(reset);
      if (!resetFirst) await event('OnServicesReset', {'remote_id': 'D'});
      await read;
      await expectLater(
          target.write([1]),
          throwsA(failure('writeCharacteristic', FbpErrorCode.timeout,
              'A previous operation timed out; disconnect and reconnect before issuing more operations')));
      expect(replies, hasLength(1));
      expect(target.device.isConnected, isTrue);
    });
  }

  test('late success after reconnect cannot acknowledge a new write', () async {
    final events = <List<int>>[];
    final sub = FlutterBluePlus.events.onCharacteristicWritten.listen((e) => events.add(e.value));
    final first = expectLater(target.write([1]), throwsA(isA<FlutterBluePlusException>()));
    await drain();
    await state(0);
    await first;
    await state(1);
    final second = target.write([2]);
    await drain();
    replies.first.complete(0);
    await drain();
    expect(events, isEmpty);
    expect(target.lastValue, isEmpty);
    replies.last.complete(0);
    await second;
    await state(0);
    expect(events, [
      [2]
    ]);
    await sub.cancel();
  });

  test('a cancelled burst is not treated as an interrupted single write', () async {
    final result = expectLater(
        target.writePackets([
          [1],
          [2]
        ], timeout: const Duration(milliseconds: 250)),
        throwsA(isA<PlatformException>()
            .having((e) => e.code, 'code', 'transport')
            .having((e) => e.details, 'completed', 0)
            .having((e) => e is BmGattInterrupted, 'interrupted', false)));
    await drain();
    replies.single.complete(previous);
    await result;
    expect(replies, hasLength(1));
  });

  test('unrelated errors are immediate and never cause a replay', () async {
    for (final error in [
      [-1, 'transport', 'bad frame', 0],
      [-1, 'writeCharacteristic', 'GATT session ended', 0],
      [-1, 'transport', 'GATT session ended', 2],
      [-1, 'transport', 'Engine stopped', 0],
    ]) {
      final result = expectLater(target.write([3], timeout: const Duration(milliseconds: 250)),
          throwsA(isA<PlatformException>().having((e) => e.code, 'code', error[1])));
      await drain();
      replies.last.complete(error);
      await result;
    }
    expect(replies, hasLength(4));
  });
}
