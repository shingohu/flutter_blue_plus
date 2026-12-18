import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_blue_plus_android/flutter_blue_plus_android.dart';
import 'package:flutter_blue_plus_ohos/flutter_blue_plus_ohos.dart';
import 'package:flutter_blue_plus_platform_interface/ble_transport.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_blue_plus_winrt/flutter_blue_plus_winrt.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = BleTransport.channel;
  const control = MethodChannel('flutter_blue_plus/methods');
  const device = DeviceIdentifier('D');
  final chr = BluetoothCharacteristic(remoteId: device, serviceUuid: Guid('180f'), characteristicUuid: Guid('2a19'));
  late Future<Object?> Function(List) answer;
  final calls = <List>[];
  Future<void> event(List frame) async {
    await messenger.handlePlatformMessage(channel.name, channel.codec.encodeMessage(frame), null);
    await Future<void>.delayed(Duration.zero);
  }

  Future<void> state(int value) => event([
        'OnConnectionStateChanged',
        {'remote_id': 'D', 'connection_state': value}
      ]);

  setUp(() {
    calls.clear();
    messenger.setMockMethodCallHandler(control, (call) async {
      if (call.method == 'flutterRestart') {
        expect(call.arguments, 4);
        return 0;
      }
      return true;
    });
    messenger.setMockDecodedMessageHandler(channel, (frame) async {
      if (frame == 0) return 31;
      calls.add(frame as List);
      return answer(frame);
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(control, null);
    messenger.setMockDecodedMessageHandler(channel, null);
    control.setMethodCallHandler(null);
    channel.setMessageHandler(null);
  });

  test('short success replies avoid repeating the payload and status string', () {
    const codec = StandardMessageCodec();
    final value = Uint8List(20);
    expect(codec.encodeMessage([0, value, 0, 'GATT_SUCCESS'])!.lengthInBytes, 48);
    expect(codec.encodeMessage(value)!.lengthInBytes, 22);
    expect(codec.encodeMessage(0)!.lengthInBytes, 5);
  });

  for (final factory in <FlutterBluePlusPlatform Function()>[
    FlutterBluePlusAndroid.new,
    FlutterBluePlusOhos.new,
    FlutterBluePlusWinrt.new
  ]) {
    test('write status acknowledges the submitted snapshot exactly once on $factory', () async {
      final platform = factory();
      await platform.isSupported(BmIsSupportedRequest());
      final transport = (platform as BmInlineTransport).inlineTransport!;
      final seen = <BmCharacteristicData>[];
      final sub = platform.onCharacteristicWritten.listen(seen.add);
      for (final size in [20, 0, 250, 251, 512]) {
        final input = Uint8List(size)..fillRange(0, size, 42);
        final gate = Completer<Object?>();
        answer = (_) => gate.future;
        final result = transport.writeInline(BmWriteCharacteristicRequest(
            remoteId: device,
            primaryServiceUuid: null,
            serviceUuid: chr.serviceUuid,
            characteristicUuid: chr.characteristicUuid,
            instanceId: 0,
            writeType: BmWriteType.withResponse,
            allowLongWrite: size > 20,
            value: input));
        input.fillRange(0, size, 99);
        final before = seen.length;
        gate.complete(0);
        final data = await result;
        expect(data.value, List.filled(size, 42));
        expect(data.errorString, platform is FlutterBluePlusOhos ? '' : 'GATT_SUCCESS');
        await Future<void>.delayed(Duration.zero);
        expect(seen.length, before + 1);
        expect(seen.last, same(data));
      }
      expect(calls.map((e) => e.first), [9, 2, 2, 2, 2]);
      await sub.cancel();
    });
  }

  test('public operations correlate replies, publish once and discard stale completions', () async {
    final platform = FlutterBluePlusAndroid();
    FlutterBluePlusPlatform.instance = platform;
    await FlutterBluePlus.isSupported;
    await state(1);
    final seen = <List<int>>[];
    final sub = chr.onValueReceived.listen(seen.add);
    final gate = Completer<Object?>();
    answer = (_) => gate.future;
    final read = chr.read();
    await Future<void>.delayed(Duration.zero);
    await event([
      5,
      'D',
      null,
      '180f',
      '2a19',
      0,
      Uint8List.fromList([90]),
      1,
      0,
      'ok'
    ]);
    gate.complete(Uint8List.fromList([11]));
    expect(await read, [11]);
    expect(chr.lastValue, [11]);
    expect(seen, [
      [90],
      [11]
    ]);
    answer = (_) async => 0;
    await chr.write([12], withoutResponse: true);
    expect(chr.lastValue, [12]);
    answer = (_) async => [
          0,
          Uint8List.fromList([13]),
          5,
          'denied'
        ];
    await expectLater(chr.write([13]), throwsA(isA<FlutterBluePlusException>()));
    expect(chr.lastValue, [12]);
    answer = (_) async => true;
    await expectLater(chr.write([14]), throwsA(isA<PlatformException>()));
    expect(calls.length, 4);
    final lateReply = Completer<Object?>();
    answer = (_) => lateReply.future;
    final rejected = expectLater(chr.read(), throwsA(isA<FlutterBluePlusException>()));
    await Future<void>.delayed(Duration.zero);
    expect(calls.last.first, 9);
    await state(0);
    await rejected;
    await state(1);
    lateReply.complete(Uint8List.fromList([15]));
    await Future<void>.delayed(Duration.zero);
    expect(chr.lastValue, isEmpty);
    expect(seen.length, 2);
    answer = (_) async => Uint8List(0);
    expect(await chr.read(), isEmpty);
    expect(seen.length, 3);
    await sub.cancel();
  });
}
