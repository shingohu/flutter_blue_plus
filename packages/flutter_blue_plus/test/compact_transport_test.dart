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
  const channel = BleTransport.channel;
  const codec = StandardMessageCodec();
  const device = DeviceIdentifier('00:11:22:33:44:55');
  final service = Guid('12345678-1234-1234-1234-123456789abc');
  final chr = Guid('01234567-1234-1234-1234-123456789abc');
  final calls = <List>[];
  final lengths = <int>[];
  final received = <BmCharacteristicData>[];
  final written = <BmCharacteristicData>[];
  late BleTransport transport;
  late Future<Object?> Function(List) answer;

  BmReadCharacteristicRequest read({DeviceIdentifier remote = device, int instance = 0, Guid? primary, Guid? id}) =>
      BmReadCharacteristicRequest(
          remoteId: remote,
          primaryServiceUuid: primary,
          serviceUuid: service,
          characteristicUuid: id ?? chr,
          instanceId: instance);
  BmWriteCharacteristicRequest write(List<int> value, {int flags = 0}) => BmWriteCharacteristicRequest(
      remoteId: device,
      primaryServiceUuid: null,
      serviceUuid: service,
      characteristicUuid: chr,
      instanceId: 0,
      writeType: BmWriteType.values[flags & 1],
      allowLongWrite: flags == 2,
      value: value);
  Future<void> event(Object frame) async {
    await messenger.handlePlatformMessage(channel.name, codec.encodeMessage(frame), null);
    await Future<void>.delayed(Duration.zero);
  }

  setUp(() async {
    calls.clear();
    lengths.clear();
    received.clear();
    written.clear();
    answer = (_) async => true;
    messenger.setMockMessageHandler(channel.name, (bytes) async {
      final frame = codec.decodeMessage(bytes);
      if (frame == 0) return codec.encodeMessage(15);
      lengths.add(bytes!.lengthInBytes);
      calls.add(frame as List);
      return codec.encodeMessage(await answer(frame));
    });
    transport = BleTransport(received.add, written.add, (_) async {});
    await transport.start();
  });
  tearDown(() {
    messenger.setMockMessageHandler(channel.name, null);
    channel.setMessageHandler(null);
  });

  test('a registration carries the first operation and reuses its target for all packet sizes', () async {
    await transport.read(read());
    final target = [device.str, null, service.str, chr.str, 0];
    expect(calls.single, [
      9,
      0,
      [1, ...target]
    ]);
    expect(codec.encodeMessage([1, ...target])!.lengthInBytes, 108);
    await transport.read(read());
    expect(calls.last, isA<Uint8List>());
    expect(calls.last, [1, 0]);
    expect(lengths.last, 4);
    for (final size in [0, 20, 250, 251, 512]) {
      final value = Uint8List.fromList(List.generate(size, (i) => i));
      for (final flags in [0, 1, 2]) {
        await transport.write(write(value, flags: flags));
        expect(calls.last, [2, 0, flags, ...value]);
        expect(lengths.last, size + (size < 251 ? 5 : 7));
        expect(lengths.last, codec.encodeMessage(Uint8List.fromList([2, 0, flags, ...value]))!.lengthInBytes);
      }
    }
    expect(codec.encodeMessage([2, ...target, 0, 0, Uint8List(20)])!.lengthInBytes, 140);
    await transport.write(write(Uint8List(513)));
    expect(calls.last.take(6), [2, ...target]);
  });

  test('remote, included service, instance and mutable UUID are isolated across slot wrap', () async {
    final id = Guid(chr.str);
    await transport.read(read(id: id));
    id.bytes[0] ^= 1;
    await transport.read(read(id: id));
    await transport.read(read(primary: Guid('1801')));
    await transport.read(read(remote: const DeviceIdentifier('B')));
    expect(calls.map((f) => f[1]), [0, 1, 2, 3]);
    await transport.read(read());
    expect(calls.last, [1, 0]);
    for (var i = 1; i <= 253; i++) {
      await transport.read(read(instance: i));
      expect(calls.last.take(2), [9, (i + 3) & 255]);
    }
    await transport.read(read());
    expect(calls.last.take(2), [9, 1]);
  });

  test('lost and malformed replies invalidate a slot without replaying a write', () async {
    for (final bad in [
      null,
      [-1, 'transport', 'bad', null],
      [1]
    ]) {
      answer = (_) async => bad;
      await expectLater(transport.write(write([1])), throwsA(isA<PlatformException>()));
    }
    answer = (_) async => true;
    await transport.write(write([2]));
    expect(calls.map((f) => f.first), [9, 9, 9, 9]);
    expect(calls.map((f) => f[1]), [0, 1, 2, 3]);
  });

  test('short notifications preserve order and reset invalidates both directions', () async {
    final target = [device.str, '1801', service.str, chr.str, 7];
    for (final method in ['OnServicesReset', 'OnConnectionStateChanged']) {
      await transport.read(read());
      expect(calls.last.first, 9);
      await event([
        5,
        ...target,
        Uint8List.fromList([1]),
        1,
        0,
        'ok',
        255
      ]);
      await event(Uint8List.fromList([5, 255, 2]));
      await event([
        7,
        255,
        [
          Uint8List.fromList([3]),
          Uint8List.fromList([4])
        ]
      ]);
      await event([
        method,
        {'remote_id': device.str, 'connection_state': 0}
      ]);
      await event(Uint8List.fromList([5, 255, 5]));
      expect(received.map((r) => r.value.first), [1, 2, 3, 4]);
      expect(
          received.every((r) => r.isNotification && r.instanceId == 7 && r.primaryServiceUuid == Guid('1801')), true);
      received.clear();
    }
    await event([
      7,
      ...target,
      [Uint8List(0)],
      'ok',
      255
    ]);
    await event(Uint8List.fromList([5, 255]));
    expect(received.map((e) => e.value), [[], []]);
  });

  test('pending append coalesces the suffix and only final native count publishes writes', () async {
    await transport.read(read());
    final finish = Completer<Object?>();
    final first = Completer<Object?>();
    final second = Completer<Object?>();
    answer = (f) => f.first == 3
        ? finish.future
        : f[3] == 1
            ? first.future
            : second.future;
    List<Uint8List> packet(int byte) => [
          Uint8List.fromList([byte])
        ];
    final transfer = transport.writePackets(write([]), packet(1), const Duration(seconds: 1))!;
    expect(calls.last, [3, 0, packet(1), 1, 1000]);
    for (var i = 2; i <= 5; i++) {
      expect(transfer.append!(packet(i)), true);
    }
    expect(calls.last, [6, device.str, 1, 1, packet(2)]);
    first.complete(true);
    await Future<void>.delayed(Duration.zero);
    expect(calls.length, 4);
    expect(calls.last, [
      6,
      device.str,
      1,
      2,
      [
        [3],
        [4],
        [5]
      ]
    ]);
    finish.complete([3, 2, 0, '']);
    await transfer.done;
    second.complete(false);
    expect(transfer.completed, 2);
    expect(written.map((e) => e.value.first), [1, 2]);
    expect(transfer.append!(packet(6)), false);
  });

  test('last values survive switches between duplicate UUIDs and clear on disconnect', () async {
    const control = MethodChannel('flutter_blue_plus/methods');
    messenger.setMockMethodCallHandler(control, (call) async => call.method == 'flutterRestart' ? 0 : true);
    addTearDown(() {
      messenger.setMockMethodCallHandler(control, null);
      control.setMethodCallHandler(null);
    });
    FlutterBluePlusPlatform.instance = FlutterBluePlusAndroid();
    await FlutterBluePlus.isSupported;
    Future<void> state(int value) => event([
          'OnConnectionStateChanged',
          {'remote_id': device.str, 'connection_state': value}
        ]);
    await state(1);
    BluetoothCharacteristic target(int i) =>
        BluetoothCharacteristic(remoteId: device, serviceUuid: service, characteristicUuid: chr, instanceId: i);
    for (var i = 0; i < 3; i++) {
      await event([
        5,
        device.str,
        null,
        service.str,
        chr.str,
        i,
        Uint8List.fromList([i]),
        1,
        0,
        'ok',
        i
      ]);
    }
    await event(Uint8List.fromList([5, 0, 10]));
    await event(Uint8List.fromList([5, 1, 11]));
    expect(List.generate(3, (i) => target(i).lastValue), [
      [10],
      [11],
      [2]
    ]);
    await state(0);
    expect(List.generate(3, (i) => target(i).lastValue), [[], [], []]);
  });
}
