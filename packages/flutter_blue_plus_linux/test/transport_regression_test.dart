import 'dart:async';

import 'package:bluez/bluez.dart';
import 'package:flutter_blue_plus_linux/flutter_blue_plus_linux.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeAdapter implements BlueZAdapter {
  final changes = StreamController<List<String>>.broadcast();
  final duplicateFilters = <bool?>[];
  bool interfaceRemoved = false;
  bool failStart = false;
  bool failStop = false;
  Completer<void>? startGate;
  Completer<void>? startEntered;
  @override
  Stream<List<String>> get propertiesChanged {
    if (interfaceRemoved) throw StateError('adapter interface removed');
    return changes.stream;
  }

  @override
  String get name => 'test adapter';
  @override
  bool powered = true;
  @override
  Future<void> setDiscoveryFilter(
      {List<String>? uuids,
      int? rssi,
      int? pathloss,
      String? transport,
      bool? duplicateData,
      bool? discoverable,
      String? pattern}) async {
    duplicateFilters.add(duplicateData);
  }

  @override
  Future<void> startDiscovery() async {
    startEntered?.complete();
    if (startGate != null) await startGate!.future;
    if (failStart) throw StateError('scan failed');
  }

  @override
  Future<void> stopDiscovery() async {
    if (failStop) throw StateError('stop failed');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class CharacteristicData {
  final changes = StreamController<List<String>>.broadcast();
  List<int> value;
  CharacteristicData(int value) : value = [value];
}

// BlueZ returns fresh wrappers backed by the same property-change stream.
class FakeCharacteristic implements BlueZGattCharacteristic {
  final CharacteristicData data;
  FakeCharacteristic(this.data);
  @override
  BlueZUUID get uuid => BlueZUUID.short(0x2a19);
  @override
  Stream<List<String>> get propertiesChanged => data.changes.stream;
  @override
  List<int> get value => data.value;
  @override
  List<BlueZGattDescriptor> get descriptors => [];
  @override
  Set<BlueZGattCharacteristicFlag> get flags => {BlueZGattCharacteristicFlag.read, BlueZGattCharacteristicFlag.notify};
  @override
  Future<List<int>> readValue({int? offset}) async => data.value;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeService implements BlueZGattService {
  final List<CharacteristicData> data;
  FakeService(this.data);
  @override
  BlueZUUID get uuid => BlueZUUID.short(0x180f);
  @override
  bool get primary => true;
  @override
  List<BlueZGattCharacteristic> get characteristics => data.map(FakeCharacteristic.new).toList();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeDevice implements BlueZDevice {
  final changes = StreamController<List<String>>.broadcast();
  final String _address;
  FakeDevice([this._address = '11:22:33:44:55:66']);
  bool interfaceRemoved = false;
  @override
  String get address => interfaceRemoved ? '' : _address;
  @override
  Stream<List<String>> get propertiesChanged {
    if (interfaceRemoved) throw StateError('device interface removed');
    return changes.stream;
  }

  @override
  bool connected = true;
  @override
  bool servicesResolved = false;
  @override
  bool paired = false;
  @override
  String name = 'test peripheral';
  @override
  int rssi = -50;
  @override
  int get txPower => 0;
  @override
  int get appearance => 0;
  @override
  Map<BlueZManufacturerId, List<int>> get manufacturerData => {};
  @override
  Map<BlueZUUID, List<int>> get serviceData => {};
  @override
  List<BlueZUUID> uuids = [BlueZUUID.short(0x180f)];
  @override
  List<BlueZGattService> gattServices = [];
  @override
  Future<void> disconnect() async {
    connected = false;
    changes.add(['Connected']);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeClient implements BlueZClient {
  final added = StreamController<BlueZDevice>.broadcast();
  final removed = StreamController<BlueZDevice>.broadcast();
  final adapterAddedEvents = StreamController<BlueZAdapter>.broadcast();
  final adapterRemovedEvents = StreamController<BlueZAdapter>.broadcast();
  @override
  final devices = <BlueZDevice>[];
  @override
  final adapters = <BlueZAdapter>[];
  @override
  Stream<BlueZDevice> get deviceAdded => added.stream;
  @override
  Stream<BlueZDevice> get deviceRemoved => removed.stream;
  @override
  Stream<BlueZAdapter> get adapterAdded => adapterAddedEvents.stream;
  @override
  Stream<BlueZAdapter> get adapterRemoved => adapterRemovedEvents.stream;
  @override
  Future<void> connect() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

BmScanSettings scanSettings({bool continuous = false, int divisor = 1, List<Guid> services = const []}) =>
    BmScanSettings(
      withServices: services,
      withRemoteIds: [],
      withNames: [],
      withKeywords: [],
      withMsd: [],
      withServiceData: [],
      continuousUpdates: continuous,
      continuousDivisor: divisor,
      androidLegacy: false,
      androidScanMode: 0,
      androidUsesFineLocation: false,
      webOptionalServices: [],
    );

void main() {
  late FakeClient client;
  late FakeAdapter adapter;
  late FakeDevice device;
  late FlutterBluePlusLinux plugin;
  late List<StreamSubscription<dynamic>> subscriptions;
  late List<CharacteristicData> characteristicData;
  late List<FakeDevice> allDevices;
  Future<void> flush() => pumpEventQueue(times: 5);
  List<T> collect<T>(Stream<T> stream) {
    final values = <T>[];
    subscriptions.add(stream.listen(values.add));
    return values;
  }

  Future<void> initialize() async {
    await plugin.isSupported(BmIsSupportedRequest());
    await flush();
  }

  Future<void> change(List<String> properties, [FakeDevice? target]) async {
    (target ?? device).changes.add(properties);
    await flush();
  }

  Future<void> discover() async {
    expect(
        await plugin
            .discoverServices(BmDiscoverServicesRequest(remoteId: DeviceIdentifier(device.address)))
            .timeout(const Duration(milliseconds: 200)),
        isTrue);
    await flush();
  }

  CharacteristicData characteristic(int value) {
    final data = CharacteristicData(value);
    characteristicData.add(data);
    return data;
  }

  setUp(() {
    client = FakeClient();
    adapter = FakeAdapter();
    device = FakeDevice();
    client.adapters.add(adapter);
    client.devices.add(device);
    allDevices = [device];
    subscriptions = [];
    characteristicData = [];
    plugin = FlutterBluePlusLinux(client: client);
  });
  tearDown(() async {
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    client.devices.clear();
    for (final device in allDevices) {
      client.removed.add(device);
    }
    client.adapters.clear();
    client.adapterRemovedEvents.add(adapter);
    await flush();
    for (final data in characteristicData) {
      await data.changes.close();
    }
    for (final device in allDevices) {
      await device.changes.close();
    }
    await adapter.changes.close();
    await client.added.close();
    await client.removed.close();
    await client.adapterAddedEvents.close();
    await client.adapterRemovedEvents.close();
  });

  for (final duplicateServices in [false, true]) {
    test('duplicate UUID routing survives recreated wrappers (services=$duplicateServices)', () async {
      device.servicesResolved = true;
      final first = characteristic(10);
      final second = characteristic(20);
      device.gattServices = duplicateServices
          ? [
              FakeService([first]),
              FakeService([second])
            ]
          : [
              FakeService([first, second])
            ];
      final discoveries = collect(plugin.onDiscoveredServices);
      final reads = collect(plugin.onCharacteristicReceived);
      await discover();
      expect(discoveries.single.services.expand((s) => s.characteristics).map((c) => c.instanceId), [0, 1]);
      expect(
          await plugin.readCharacteristic(BmReadCharacteristicRequest(
              remoteId: DeviceIdentifier(device.address),
              serviceUuid: Guid('180f'),
              characteristicUuid: Guid('2a19'),
              instanceId: 1)),
          isTrue);
      await flush();
      expect(reads.single.value, [20]);
      expect(reads.single.instanceId, 1);
    });
  }

  test('repeat scans rediscover cached devices and reset duplicate counts', () async {
    final results = collect(plugin.onScanResponse);
    await plugin.startScan(scanSettings());
    await change(['RSSI']);
    await change(['ManufacturerData']);
    expect(results, hasLength(1));
    await plugin.stopScan(BmStopScanRequest());
    await change(['RSSI']);
    expect(results, hasLength(1));
    await plugin.startScan(scanSettings());
    await change(['ServiceData']);
    expect(results, hasLength(2));
  });

  test('scan receives new devices once and ignores additions after stop', () async {
    final results = collect(plugin.onScanResponse);
    await plugin.startScan(scanSettings());
    for (final address in ['22:22:33:44:55:66', '33:22:33:44:55:66']) {
      final next = FakeDevice(address);
      allDevices.add(next);
      client.devices.add(next);
      client.added.add(next);
      await flush();
      await change(['RSSI'], next);
      expect(results, hasLength(1));
      expect(results.single.advertisements.single.remoteId.str, '22:22:33:44:55:66');
      await plugin.stopScan(BmStopScanRequest());
    }
  });

  test('continuous scan applies divisor to matching advertisements only', () async {
    final results = collect(plugin.onScanResponse);
    await plugin.startScan(scanSettings(continuous: true, divisor: 2, services: [Guid('180f')]));
    device.uuids = [BlueZUUID.short(0x180a)];
    await change(['RSSI']);
    expect(results, isEmpty);
    device.uuids = [BlueZUUID.short(0x180f)];
    for (var i = 0; i < 5; i++) {
      await change(['RSSI']);
    }
    expect(results, hasLength(3));
    expect(adapter.duplicateFilters.single, isTrue);
  });

  test('service filters do not count rejected devices as already reported', () async {
    final results = collect(plugin.onScanResponse);
    await plugin.startScan(scanSettings(services: [Guid('180f')]));
    device.uuids = [BlueZUUID.short(0x180a)];
    await change(['AdvertisingData']);
    expect(results, isEmpty);
    device.uuids = [BlueZUUID.short(0x180f)];
    await change(['AdvertisingData']);
    expect(results, hasLength(1));
  });

  test('scan listens before startDiscovery completes; failure clears state and retry works', () async {
    final results = collect(plugin.onScanResponse);
    await initialize();
    adapter.startGate = Completer<void>();
    adapter.startEntered = Completer<void>();
    adapter.failStart = true;
    final start = expectLater(plugin.startScan(scanSettings()), throwsStateError);
    await adapter.startEntered!.future;
    await change(['RSSI']);
    final earlyResults = results.length;
    adapter.startGate!.complete();
    await start;
    expect(earlyResults, 1);
    await change(['RSSI']);
    expect(results, hasLength(1));
    adapter.failStart = false;
    adapter.startEntered = null;
    await plugin.startScan(scanSettings());
    await change(['RSSI']);
    expect(results, hasLength(2));
  });

  test('failed stop still disables result delivery', () async {
    final results = collect(plugin.onScanResponse);
    await plugin.startScan(scanSettings(continuous: true));
    await change(['RSSI']);
    adapter.failStop = true;
    await expectLater(plugin.stopScan(BmStopScanRequest()), throwsStateError);
    await change(['RSSI']);
    expect(results, hasLength(1));
  });

  test('discovery returns promptly and completes only once on ServicesResolved', () async {
    final results = collect(plugin.onDiscoveredServices);
    device.gattServices = [
      FakeService([characteristic(10)])
    ];
    await discover();
    expect(results, isEmpty);
    device.servicesResolved = true;
    await change(['ServicesResolved']);
    expect(results.single.success, isTrue);
    await change(['ServicesResolved']);
    expect(results, hasLength(1));
  });

  test('disconnect fails pending discovery without a late success', () async {
    final results = collect(plugin.onDiscoveredServices);
    await discover();
    await plugin.disconnect(BmDisconnectRequest(remoteId: DeviceIdentifier(device.address)));
    await flush();
    expect(results.single.success, isFalse);
    device.connected = true;
    device.servicesResolved = true;
    await change(['Connected', 'ServicesResolved']);
    expect(results, hasLength(1));
    await discover();
    expect(results.last.success, isTrue);
    expect(results, hasLength(2));
  });

  test('removal fails pending discovery and cancels listeners', () async {
    final results = collect(plugin.onDiscoveredServices);
    await discover();
    client.devices.remove(device);
    client.removed.add(device);
    await flush();
    expect(results.single.success, isFalse);
    expect(device.changes.hasListener, isFalse);
    device.servicesResolved = true;
    await change(['ServicesResolved']);
    expect(results, hasLength(1));
  });

  test('late service resolution binds notifications once for multiple subscribers', () async {
    final values = collect(plugin.onCharacteristicReceived);
    final secondListener = collect(plugin.onCharacteristicReceived);
    await initialize();
    final data = characteristic(10);
    device.gattServices = [
      FakeService([data])
    ];
    device.servicesResolved = true;
    await change(['ServicesResolved']);
    data.changes.add(['Value']);
    await flush();
    expect(values.single.value, [10]);
    expect(secondListener.single.value, [10]);
    await change(['ServicesResolved', 'UUIDs']);
    data.changes.add(['Value']);
    await flush();
    expect(values, hasLength(2));
    expect(secondListener, hasLength(2));
  });

  test('unchanged topology keeps notifications already queued for delivery', () async {
    final values = collect(plugin.onCharacteristicReceived);
    final data = characteristic(10);
    device.servicesResolved = true;
    device.gattServices = [
      FakeService([data])
    ];
    await initialize();
    device.changes.add(['UUIDs']);
    data.changes.add(['Value']);
    await flush();
    expect(values.single.value, [10]);
  });

  test('disconnect drops queued notifications and reconnect binds once', () async {
    final values = collect(plugin.onCharacteristicReceived);
    final data = characteristic(10);
    device.servicesResolved = true;
    device.gattServices = [
      FakeService([data])
    ];
    await initialize();
    device.connected = false;
    device.changes.add(['Connected']);
    data.changes.add(['Value']);
    await flush();
    expect(values, isEmpty);
    expect(data.changes.hasListener, isFalse);
    device.connected = true;
    await change(['Connected']);
    data.changes.add(['Value']);
    await flush();
    expect(values.single.value, [10]);
  });

  test('service reset drops old notifications and binds the new tree', () async {
    final values = collect(plugin.onCharacteristicReceived);
    final oldData = characteristic(10);
    device.servicesResolved = true;
    device.gattServices = [
      FakeService([oldData])
    ];
    await initialize();
    device.servicesResolved = false;
    await change(['ServicesResolved']);
    expect(oldData.changes.hasListener, isFalse);
    oldData.changes.add(['Value']);
    final newData = characteristic(20);
    device.gattServices = [
      FakeService([newData])
    ];
    device.servicesResolved = true;
    await change(['ServicesResolved']);
    newData.changes.add(['Value']);
    await flush();
    expect(values.single.value, [20]);
  });

  test('device replacement cancels old subscriptions and ignores old removal', () async {
    final values = collect(plugin.onCharacteristicReceived);
    final discoveries = collect(plugin.onDiscoveredServices);
    final oldData = characteristic(10);
    device.servicesResolved = true;
    device.gattServices = [
      FakeService([oldData])
    ];
    await initialize();
    final replacement = FakeDevice(device.address);
    final newData = characteristic(20);
    replacement.servicesResolved = true;
    replacement.gattServices = [
      FakeService([newData])
    ];
    allDevices.add(replacement);
    client.devices[0] = replacement;
    client.added.add(replacement);
    await flush();
    client.removed.add(device);
    await flush();
    expect(oldData.changes.hasListener, isFalse);
    oldData.changes.add(['Value']);
    newData.changes.add(['Value']);
    await flush();
    expect(values.single.value, [20]);
    await discover();
    expect(discoveries.single.success, isTrue);
  });

  test('removal after BlueZ drops its interface still fails discovery and cleans up', () async {
    final results = collect(plugin.onDiscoveredServices);
    final remoteId = DeviceIdentifier(device.address);
    await discover();
    client.devices.clear();
    device.interfaceRemoved = true;
    client.removed.add(device);
    await flush();
    expect(results.single.remoteId, remoteId);
    expect(results.single.success, isFalse);
    expect(device.changes.hasListener, isFalse);
  });

  test('queued addition of a device already removed by BlueZ is ignored', () async {
    final values = collect(plugin.onScanResponse);
    await plugin.startScan(scanSettings());
    final removed = FakeDevice('22:22:33:44:55:66');
    allDevices.add(removed);
    client.added.add(removed);
    removed.interfaceRemoved = true;
    client.removed.add(removed);
    await flush();
    expect(values, isEmpty);
    expect(removed.changes.hasListener, isFalse);
  });

  test('adapter removal does not read its deleted BlueZ interface', () async {
    final states = collect(plugin.onAdapterStateChanged);
    await initialize();
    client.adapters.clear();
    adapter.interfaceRemoved = true;
    client.adapterRemovedEvents.add(adapter);
    adapter.changes.add(['Powered']);
    await flush();
    expect(states, isEmpty);
    expect(adapter.changes.hasListener, isFalse);
  });

  test('adapter and device properties reach subscribers once', () async {
    final adapters = collect(plugin.onAdapterStateChanged);
    final connections = collect(plugin.onConnectionStateChanged);
    final bonds = collect(plugin.onBondStateChanged);
    final names = collect(plugin.onNameChanged);
    final resets = collect(plugin.onServicesReset);
    await initialize();
    adapter.powered = false;
    adapter.changes.add(['Powered']);
    device.connected = false;
    device.paired = true;
    device.name = 'renamed';
    await change(['Connected', 'Paired', 'Name', 'UUIDs']);
    expect(adapters.single.adapterState, BmAdapterStateEnum.off);
    expect(connections.single.connectionState, BmConnectionStateEnum.disconnected);
    expect(bonds.single.bondState, BmBondStateEnum.bonded);
    expect(names.single.name, 'renamed');
    expect(resets, hasLength(1));
  });
}
