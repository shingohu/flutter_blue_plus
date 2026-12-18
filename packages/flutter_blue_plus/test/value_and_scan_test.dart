import 'dart:async';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Platform extends FlutterBluePlusPlatform {
  final rx = StreamController<BmCharacteristicData>.broadcast();
  final tx = StreamController<BmCharacteristicData>.broadcast();
  final dr = StreamController<BmDescriptorData>.broadcast();
  final dw = StreamController<BmDescriptorData>.broadcast();
  final scan = StreamController<BmScanResponse>.broadcast();
  int forwarded = 0;

  @override
  Stream<BmCharacteristicData> get onCharacteristicReceived =>
      rx.stream.map((e) {
        forwarded++;
        return e;
      });
  @override
  Stream<BmCharacteristicData> get onCharacteristicWritten => tx.stream;
  @override
  Stream<BmDescriptorData> get onDescriptorRead => dr.stream;
  @override
  Stream<BmDescriptorData> get onDescriptorWritten => dw.stream;
  @override
  Stream<BmScanResponse> get onScanResponse => scan.stream;
  @override
  Future<bool> isSupported(BmIsSupportedRequest request) async => true;
  @override
  Future<bool> startScan(BmScanSettings request) async => true;
  @override
  Future<bool> stopScan(BmStopScanRequest request) async => true;

  void advertise(List<String> ids, int rssi) {
    scan.add(BmScanResponse.fromMap({
      'advertisements': [
        for (final id in ids) {'remote_id': id, 'rssi': rssi}
      ]
    }));
  }
}

BluetoothCharacteristic _characteristic({int instance = 0, Guid? primary}) =>
    BluetoothCharacteristic(
        remoteId: const DeviceIdentifier('A'),
        serviceUuid: Guid('180f'),
        characteristicUuid: Guid('2a19'),
        instanceId: instance,
        primaryServiceUuid: primary);

BmCharacteristicData _event(int n,
        {int instance = 0, bool success = true, Guid? primary}) =>
    BmCharacteristicData(
        remoteId: const DeviceIdentifier('A'),
        primaryServiceUuid: primary,
        serviceUuid: Guid('0000180f-0000-1000-8000-00805f9b34fb'),
        characteristicUuid: Guid('2a19'),
        instanceId: instance,
        value: [n],
        success: success,
        errorCode: 0,
        errorString: '');

Future<void> _flush() => Future<void>.delayed(Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
      'routing shares one listener and preserves identity, errors, pause and cancellation',
      () async {
    final p = _Platform();
    FlutterBluePlusPlatform.instance = p;
    final a = <int>[], b = <int>[], other = <int>[], errors = <Object>[];
    final values = _characteristic().onValueReceived;
    final s1 = values.listen((v) => a.add(v.single), onError: errors.add);
    final s2 = values.listen((v) => b.add(v.single));
    final s3 = _characteristic(instance: 1)
        .onValueReceived
        .listen((v) => other.add(v.single));
    final s4 = _characteristic(primary: Guid('1801'))
        .onValueReceived
        .listen((v) => other.add(v.single));
    s2.pause();
    p.rx.add(_event(1));
    p.rx.add(_event(2, instance: 1));
    p.rx.add(_event(3, success: false));
    p.rx.add(_event(4, primary: Guid('1801')));
    await _flush();
    expect(p.forwarded, 4);
    expect(other, [2, 4]);
    expect(a, [1]);
    expect(b, isEmpty);
    s2.resume();
    await _flush();
    expect(b, [1]);
    await s2.cancel();
    await s3.cancel();
    await s4.cancel();
    p.rx.addError(StateError('route error'));
    p.rx.add(_event(5));
    await _flush();
    expect(errors.single, isA<StateError>());
    expect(a, [1, 5]);
    await s1.cancel();
    expect(p.rx.hasListener, false);
    final done = values.drain<void>();
    await p.rx.close();
    await done;
  });

  test(
      'lastValueStream subscribes lazily and starts at the latest value at listen time',
      () async {
    final p = _Platform();
    FlutterBluePlusPlatform.instance = p;
    final c = _characteristic();
    final d = BluetoothDescriptor(
        remoteId: c.remoteId,
        serviceUuid: c.serviceUuid,
        characteristicUuid: c.uuid,
        descriptorUuid: Guid('2902'));
    final values = c.lastValueStream;
    final descriptor = d.lastValueStream;
    expect([p.rx, p.tx, p.dr, p.dw].any((s) => s.hasListener), false);
    await FlutterBluePlus.isSupported;
    p.rx.add(_event(1));
    p.rx.add(_event(2));
    await _flush();
    final received = <List<int>>[];
    final desc = <List<int>>[];
    final s = values.listen(received.add);
    final ds = descriptor.listen(desc.add);
    p.tx.add(_event(3));
    p.dw.add(BmDescriptorData(
        remoteId: d.remoteId,
        primaryServiceUuid: null,
        serviceUuid: d.serviceUuid,
        characteristicUuid: d.characteristicUuid,
        instanceId: 0,
        descriptorUuid: d.descriptorUuid,
        value: [1],
        success: true,
        errorCode: 0,
        errorString: ''));
    await _flush();
    expect(received, [
      [2],
      [3]
    ]);
    expect(desc, [
      [],
      [1]
    ]);
    await s.cancel();
    await ds.cancel();
  });

  test(
      'scan updates preserve order and snapshots across expiry and new sessions',
      () async {
    final p = _Platform();
    FlutterBluePlusPlatform.instance = p;
    await FlutterBluePlus.startScan(
        continuousUpdates: true,
        removeIfGone: const Duration(milliseconds: 100));
    p.advertise(['a', 'b', 'a'], -10);
    await _flush();
    final first = FlutterBluePlus.lastScanResults;
    expect(first.map((r) => r.device.remoteId.str), ['a', 'b']);
    p.advertise(['a'], -20);
    await _flush();
    expect(first.first.rssi, -10);
    expect(FlutterBluePlus.lastScanResults.first.rssi, -20);
    await FlutterBluePlus.scanResults
        .firstWhere((e) => e.isEmpty)
        .timeout(const Duration(seconds: 2));
    p.advertise(['b', 'a'], -30);
    p.advertise(['b'], -40);
    await _flush();
    expect(FlutterBluePlus.lastScanResults.map((r) => r.rssi), [-40, -30]);
    await FlutterBluePlus.stopScan();
    await FlutterBluePlus.startScan(oneByOne: true);
    p.advertise(['c', 'd'], -15);
    await _flush();
    expect(FlutterBluePlus.lastScanResults.single.device.remoteId.str, 'd');
    await FlutterBluePlus.stopScan();
  });
}
