// Copyright 2017-2023, Charles Weinberger
// All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

part of '../flutter_blue_plus.dart';

final Guid cccdUuid = Guid("00002902-0000-1000-8000-00805f9b34fb");

class BluetoothCharacteristic {
  final DeviceIdentifier remoteId;
  final Guid? primaryServiceUuid;
  final Guid serviceUuid;
  final Guid characteristicUuid;

  /// typically 0. If set, it distinguishes duplicate
  /// characteristics within the same service (rare),
  ///  - iOS: index within `CBService` -> characteristics
  ///  - Android: uses `getInstanceId()` directly
  ///  - Linux: index of chr during discovery
  ///  - Web: index within `BlueZGattService` -> characteristics
  final int instanceId;

  // cached filtered response streams (avoid per-call .where() allocation)
  Stream<BmCharacteristicData>? _cachedOnReceivedStream;
  Stream<BmCharacteristicData>? _cachedOnWrittenStream;
  Stream<BmDescriptorData>? _cachedOnDescriptorWrittenStream;

  /// for convenience
  Guid get uuid => characteristicUuid;
  BluetoothDevice get device => BluetoothDevice(remoteId: remoteId);

  /// get properties from known services
  CharacteristicProperties get properties {
    final c = _findCharacteristic(FlutterBluePlus._knownServices[remoteId], this);
    return c != null ? CharacteristicProperties.fromProto(c.properties) : CharacteristicProperties();
  }

  /// get descriptors from known services
  List<BluetoothDescriptor> get descriptors {
    final c = _findCharacteristic(FlutterBluePlus._knownServices[remoteId], this);
    return c != null ? c.descriptors.map((d) => BluetoothDescriptor.fromProto(d)).toList() : [];
  }

  BluetoothCharacteristic({
    required this.remoteId,
    this.primaryServiceUuid,
    required this.serviceUuid,
    required this.characteristicUuid,
    this.instanceId = 0,
  });

  BluetoothCharacteristic.fromProto(BmBluetoothCharacteristic p)
      : remoteId = p.remoteId,
        primaryServiceUuid = p.primaryServiceUuid,
        serviceUuid = p.serviceUuid,
        characteristicUuid = p.characteristicUuid,
        instanceId = p.instanceId;

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is BluetoothCharacteristic &&
            remoteId == other.remoteId &&
            primaryServiceUuid == other.primaryServiceUuid &&
            serviceUuid == other.serviceUuid &&
            characteristicUuid == other.characteristicUuid &&
            instanceId == other.instanceId;
  }

  @override
  int get hashCode => Object.hash(remoteId, primaryServiceUuid, serviceUuid, characteristicUuid, instanceId);

  /// this variable is updated:
  ///   - anytime `read()` is called
  ///   - anytime `write()` is called
  ///   - anytime a notification arrives (if subscribed)
  ///   - when the device is disconnected it is cleared
  List<int> get lastValue {
    return FlutterBluePlus._lastChrs[remoteId]?.get(this) ?? [];
  }

  /// this stream emits values:
  ///   - anytime `read()` is called
  ///   - anytime `write()` is called
  ///   - anytime a notification arrives (if subscribed)
  ///   - and when first listened to, it re-emits the last value for convenience
  Stream<List<int>> get lastValueStream => _mergeStreams([
        onValueReceived,
        _writtenValues.stream(this),
      ], initialValue: () => lastValue);

  /// this stream emits values:
  ///   - anytime `read()` is called
  ///   - anytime a notification arrives (if subscribed)
  Stream<List<int>> get onValueReceived => _receivedValues.stream(this);

  /// Decode CPU-intensive packets off the UI isolate on native platforms.
  /// Use a synchronous, sendable top-level or static function. Results are
  /// delivered in order. Cancel the subscription to release the worker.
  /// Overflow closes the stream with an error. Web decodes synchronously.
  Stream<T> decodeValues<T>(T Function(Uint8List) decode, {int maxPendingPackets = 64}) {
    RangeError.checkValueInInterval(maxPendingPackets, 1, 4096, 'maxPendingPackets');
    return packet_decoder.decodeValues(onValueReceived, decode, maxPendingPackets);
  }

  /// return true if we're subscribed to this characteristic
  ///   -  you can subscribe using setNotifyValue(true)
  bool get isNotifying {
    var cccd = descriptors._firstWhereOrNull(
      (d) => d.descriptorUuid == cccdUuid && d.instanceId == instanceId,
    );
    if (cccd == null) {
      return false;
    }
    var hasNotify = cccd.lastValue.isNotEmpty && (cccd.lastValue[0] & 0x01) > 0;
    var hasIndicate = cccd.lastValue.isNotEmpty && (cccd.lastValue[0] & 0x02) > 0;
    return hasNotify || hasIndicate;
  }

  /// read a characteristic
  Future<List<int>> read({Duration timeout = const Duration(seconds: 15)}) async {
    // check connected
    if (device.isDisconnected) {
      throw FlutterBluePlusException(
          ErrorPlatform.fbp, "readCharacteristic", FbpErrorCode.deviceIsDisconnected.index, "device is not connected");
    }

    // Only allow a single BLE operation to be underway per device.
    _Mutex mtx = _MutexFactory.getMutexForKey(FlutterBluePlus._bleOperationMutexKey(remoteId));
    await mtx.take(timeout: timeout, function: "readCharacteristic");

    // return value
    List<int> responseValue = [];

    final scope = _OperationScope(device, "readCharacteristic", timeout);
    try {
      var request = BmReadCharacteristicRequest(
        remoteId: remoteId,
        primaryServiceUuid: primaryServiceUuid,
        serviceUuid: serviceUuid,
        characteristicUuid: characteristicUuid,
        instanceId: instanceId,
      );

      // Start listening now, before invokeMethod, to ensure we don't miss the response
      Future<BmCharacteristicData> futureResponse = scope.first((_cachedOnReceivedStream ??=
          FlutterBluePlusPlatform.instance.onCharacteristicReceived.where((p) =>
              !p.isNotification &&
              p.remoteId == remoteId &&
              p.primaryServiceUuid == primaryServiceUuid &&
              p.serviceUuid == serviceUuid &&
              p.characteristicUuid == characteristicUuid &&
              p.instanceId == instanceId)));

      // invoke
      await scope.invoke(
          () => FlutterBluePlus._invokePlatform(() => FlutterBluePlusPlatform.instance.readCharacteristic(request)));

      // wait for response
      BmCharacteristicData response = await scope.wait(futureResponse);

      // failed?
      if (!response.success) {
        throw FlutterBluePlusException(_nativeError, "readCharacteristic", response.errorCode, response.errorString);
      }

      // set return value
      responseValue = response.value;
    } finally {
      await scope.close();
      mtx.give();
    }

    return responseValue;
  }

  /// Writes a characteristic.
  ///  - [withoutResponse]:
  ///       If `true`, the write is not guaranteed and always returns immediately with success.
  ///       If `false`, the write returns error on failure.
  ///  - [allowLongWrite]: if set, larger writes > MTU are allowed (up to 512 bytes).
  ///       This should be used with caution.
  ///         1. it can only be used *with* response
  ///         2. the peripheral device must support the 'long write' ble protocol.
  ///         3. Interrupted transfers can leave the characteristic in a partially written state
  ///         4. If the mtu is small, it is very very slow.
  Future<void> write(List<int> value,
      {bool withoutResponse = false,
      bool allowLongWrite = false,
      Duration timeout = const Duration(seconds: 15)}) async {
    //  check args
    if (withoutResponse && allowLongWrite) {
      throw ArgumentError("cannot longWrite withoutResponse, not allowed on iOS or Android");
    }

    // check connected
    if (device.isDisconnected) {
      throw FlutterBluePlusException(
          ErrorPlatform.fbp, "writeCharacteristic", FbpErrorCode.deviceIsDisconnected.index, "device is not connected");
    }

    // Only allow a single BLE operation to be underway per device.
    _Mutex mtx = _MutexFactory.getMutexForKey(FlutterBluePlus._bleOperationMutexKey(remoteId));
    await mtx.take(timeout: timeout, function: "writeCharacteristic");

    final scope = _OperationScope(device, "writeCharacteristic", timeout);
    try {
      await _writeLocked(scope, value, withoutResponse, allowLongWrite);
    } finally {
      await scope.close();
      mtx.give();
    }
  }

  /// Opens a bounded, without-response writer for live packet sources.
  /// Call [BluetoothWriteSession.close] when finished. No lock is held while idle.
  BluetoothWriteSession openWriteSession({
    int maxPendingPackets = 32,
    Duration timeout = const Duration(seconds: 15),
  }) {
    RangeError.checkValueInInterval(maxPendingPackets, 1, 256, 'maxPendingPackets');
    if (timeout <= Duration.zero) throw ArgumentError.value(timeout, 'timeout');
    if (device.isDisconnected) throw StateError('Device is disconnected');
    return BluetoothWriteSession._(this, maxPendingPackets, timeout);
  }

  /// Sends 1–32 already-framed packets without response, in order, holding
  /// the same operation lock as [write]. Await before submitting more packets.
  /// A platform may report successful packets together at the end of a burst.
  /// Completion means local acceptance, not delivery to the peripheral.
  /// Errors can leave a prefix sent. Never blindly replay a failed burst.
  Future<void> writePackets(List<List<int>> packets,
      {Duration timeout = const Duration(seconds: 15)}) async {
    if (packets.isEmpty || packets.length > 32 || packets.any((p) => p.length > 512)) {
      throw ArgumentError('Expected 1–32 packets, each at most 512 bytes');
    }
    if (timeout <= Duration.zero) throw ArgumentError.value(timeout, 'timeout');
    if (device.isDisconnected) {
      throw FlutterBluePlusException(
          ErrorPlatform.fbp, 'writePackets', FbpErrorCode.deviceIsDisconnected.index, 'device is not connected');
    }
    final frames = packets.map(Uint8List.fromList).toList(growable: false);
    await _writeBurst(frames, timeout);
  }

  Future<int> _writeBurst(List<Uint8List> frames, Duration timeout, {BluetoothWriteSession? session}) async {
    final mutex = _MutexFactory.getMutexForKey(FlutterBluePlus._bleOperationMutexKey(remoteId));
    await mutex.take(timeout: timeout, function: 'writePackets');
    final scope = _OperationScope(device, 'writePackets', timeout);
    try {
      session?._checkActive();
      final platform = FlutterBluePlusPlatform.instance;
      if (platform is BmPacketWriter) {
        final target = BmWriteCharacteristicRequest(
          remoteId: remoteId, primaryServiceUuid: primaryServiceUuid, serviceUuid: serviceUuid,
          characteristicUuid: characteristicUuid, instanceId: instanceId,
          writeType: BmWriteType.withoutResponse, allowLongWrite: false, value: frames.first);
        BmPacketTransfer? transfer;
        try {
          await scope.invoke(() {
            transfer = (platform as BmPacketWriter).writePackets(target, frames, timeout);
            session?._attach(transfer, frames.length);
            return transfer?.done ?? Future<void>.value();
          });
          if (transfer != null) return transfer!.completed ?? frames.length;
        } finally {
          session?._detach();
          transfer?.cancel();
        }
      }
      // Direct backends (BlueZ, Web Bluetooth) and older plugins use the
      // same deadline, without releasing the device between packets.
      for (final frame in frames) {
        session?._checkActive();
        await _writeLocked(scope, frame, true, false);
      }
      return frames.length;
    } finally {
      await scope.close();
      mutex.give();
    }
  }

  Future<void> _writeLocked(_OperationScope scope, List<int> value,
      bool withoutResponse, bool allowLongWrite) async {
    final writeType = withoutResponse ? BmWriteType.withoutResponse : BmWriteType.withResponse;

    var request = BmWriteCharacteristicRequest(
      remoteId: remoteId,
      primaryServiceUuid: primaryServiceUuid,
      serviceUuid: serviceUuid,
      characteristicUuid: characteristicUuid,
      instanceId: instanceId,
      writeType: writeType,
      allowLongWrite: allowLongWrite,
      value: value,
    );

    // Start listening now, before invokeMethod, to ensure we don't miss the response
    Future<BmCharacteristicData> futureResponse = scope.first((_cachedOnWrittenStream ??=
        FlutterBluePlusPlatform.instance.onCharacteristicWritten.where((p) =>
            p.remoteId == remoteId &&
            p.primaryServiceUuid == primaryServiceUuid &&
            p.serviceUuid == serviceUuid &&
            p.characteristicUuid == characteristicUuid &&
            p.instanceId == instanceId)));

    // invoke
    await scope.invoke(
        () => FlutterBluePlus._invokePlatform(() => FlutterBluePlusPlatform.instance.writeCharacteristic(request)));

    // wait for response so that we can:
    //  1. check for success (writeWithResponse)
    //  2. wait until the packet has been sent, to prevent iOS & Android dropping packets (writeWithoutResponse)
    BmCharacteristicData response = await scope.wait(futureResponse);

    // failed?
    if (!response.success) {
      throw FlutterBluePlusException(_nativeError, "writeCharacteristic", response.errorCode, response.errorString);
    }
  }

  /// Sets notifications or indications for the characteristic.
  ///   - If a characteristic supports both notifications and indications,
  ///     we use notifications. This is a limitation of CoreBluetooth on iOS.
  ///   - [forceIndications] Android Only. force indications to be used instead of notifications.
  Future<bool> setNotifyValue(bool notify,
      {Duration timeout = const Duration(seconds: 15), bool forceIndications = false}) async {
    // check connected
    if (device.isDisconnected) {
      throw FlutterBluePlusException(
          ErrorPlatform.fbp, "setNotifyValue", FbpErrorCode.deviceIsDisconnected.index, "device is not connected");
    }

    // check
    if (!kIsWeb && !Platform.isAndroid) {
      assert(forceIndications == false, "Only Android supports forcing indications");
    }

    // Only allow a single BLE operation to be underway per device.
    _Mutex mtx = _MutexFactory.getMutexForKey(FlutterBluePlus._bleOperationMutexKey(remoteId));
    await mtx.take(timeout: timeout, function: "setNotifyValue");

    final scope = _OperationScope(device, "setNotifyValue", timeout);
    try {
      var request = BmSetNotifyValueRequest(
        remoteId: remoteId,
        primaryServiceUuid: primaryServiceUuid,
        serviceUuid: serviceUuid,
        characteristicUuid: characteristicUuid,
        instanceId: instanceId,
        forceIndications: forceIndications,
        enable: notify,
      );

      // Notifications & Indications are configured by writing to the
      // Client Characteristic Configuration Descriptor (CCCD)
      // Start listening now, before invokeMethod, to ensure we don't miss the response
      Future<BmDescriptorData> futureResponse = scope.first((_cachedOnDescriptorWrittenStream ??=
          FlutterBluePlusPlatform.instance.onDescriptorWritten.where((p) =>
              p.remoteId == remoteId &&
              p.primaryServiceUuid == primaryServiceUuid &&
              p.serviceUuid == serviceUuid &&
              p.characteristicUuid == characteristicUuid &&
              p.descriptorUuid == cccdUuid &&
              p.instanceId == instanceId)));

      // invoke
      bool hasCCCD = await scope.invoke(
          () => FlutterBluePlus._invokePlatform(() => FlutterBluePlusPlatform.instance.setNotifyValue(request)));

      // wait for CCCD descriptor to be written?
      if (hasCCCD) {
        BmDescriptorData response = await scope.wait(futureResponse);

        // failed?
        if (!response.success) {
          throw FlutterBluePlusException(_nativeError, "setNotifyValue", response.errorCode, response.errorString);
        }
      }
    } finally {
      await scope.close();
      mtx.give();
    }

    return true;
  }

  @override
  String toString() {
    return 'BluetoothCharacteristic{'
        'remoteId: $remoteId, '
        'primaryServiceUuid: $primaryServiceUuid, '
        'serviceUuid: $serviceUuid, '
        'characteristicUuid: $characteristicUuid, '
        'instanceId: $instanceId, '
        'descriptors: $descriptors, '
        'properties: $properties, '
        'value: $lastValue'
        '}';
  }
}

class CharacteristicProperties {
  final bool broadcast;
  final bool read;
  final bool writeWithoutResponse;
  final bool write;
  final bool notify;
  final bool indicate;
  final bool authenticatedSignedWrites;
  final bool extendedProperties;
  final bool notifyEncryptionRequired;
  final bool indicateEncryptionRequired;

  const CharacteristicProperties(
      {this.broadcast = false,
      this.read = false,
      this.writeWithoutResponse = false,
      this.write = false,
      this.notify = false,
      this.indicate = false,
      this.authenticatedSignedWrites = false,
      this.extendedProperties = false,
      this.notifyEncryptionRequired = false,
      this.indicateEncryptionRequired = false});

  CharacteristicProperties.fromProto(BmCharacteristicProperties p)
      : broadcast = p.broadcast,
        read = p.read,
        writeWithoutResponse = p.writeWithoutResponse,
        write = p.write,
        notify = p.notify,
        indicate = p.indicate,
        authenticatedSignedWrites = p.authenticatedSignedWrites,
        extendedProperties = p.extendedProperties,
        notifyEncryptionRequired = p.notifyEncryptionRequired,
        indicateEncryptionRequired = p.indicateEncryptionRequired;

  @override
  String toString() {
    return 'CharacteristicProperties{'
        'broadcast: $broadcast, '
        'read: $read, '
        'writeWithoutResponse: $writeWithoutResponse, '
        'write: $write, '
        'notify: $notify, '
        'indicate: $indicate, '
        'authenticatedSignedWrites: $authenticatedSignedWrites, '
        'extendedProperties: $extendedProperties, '
        'notifyEncryptionRequired: $notifyEncryptionRequired, '
        'indicateEncryptionRequired: $indicateEncryptionRequired'
        '}';
  }
}

// Keep the most recent entry handy for notification streams. Snapshot each
// new key once because an application can mutate the bytes of a Guid.
typedef _LastValueKey = (Guid?, Guid, Guid, int);

class _LastValue {
  final _LastValueKey key;
  List<int> value;
  _LastValue(this.key, this.value);
}

class _LastValues {
  final _entries = <_LastValueKey, _LastValue>{};
  _LastValue? _recent;

  _LastValue? _lookup(_LastValueKey key) => _recent?.key == key ? _recent : _entries[key];

  List<int>? get(BluetoothCharacteristic c) =>
      _lookup((c.primaryServiceUuid, c.serviceUuid, c.characteristicUuid, c.instanceId))?.value;

  void put(BmCharacteristicData event) {
    final key = (event.primaryServiceUuid, event.serviceUuid, event.characteristicUuid, event.instanceId);
    final entry = _lookup(key);
    if (entry != null) {
      entry.value = event.value;
      _recent = entry;
      return;
    }
    Guid copy(Guid guid) => Guid.fromBytes(Uint8List.fromList(guid.bytes));
    final saved = (key.$1 == null ? null : copy(key.$1!), copy(key.$2), copy(key.$3), key.$4);
    _entries[saved] = _recent = _LastValue(saved, event.value);
  }
}

// Keep read/write request waiters separate: they must also see failed responses.
final _receivedValues = _ValueRouter((p) => p.onCharacteristicReceived);
final _writtenValues = _ValueRouter((p) => p.onCharacteristicWritten);

class _ValueRouter {
  final Stream<BmCharacteristicData> Function(FlutterBluePlusPlatform) source;
  final _routes = Expando<_ValueRoutes>();

  _ValueRouter(this.source);

  Stream<List<int>> stream(BluetoothCharacteristic c) {
    final platform = FlutterBluePlusPlatform.instance;
    return Stream.multi((out) {
      final routes = _routes[platform] ??= _ValueRoutes();
      routes.listen(source, platform, c, out);
    }, isBroadcast: true);
  }
}

typedef _ValueKey = (DeviceIdentifier, Guid?, Guid, Guid, int);
typedef _ValueSink = MultiStreamController<List<int>>;

class _ValueRoutes {
  final _listeners = <_ValueKey, Set<_ValueSink>>{};
  StreamSubscription<BmCharacteristicData>? _subscription;

  void listen(Stream<BmCharacteristicData> Function(FlutterBluePlusPlatform) source,
      FlutterBluePlusPlatform platform, BluetoothCharacteristic c, _ValueSink out) {
    final key = (c.remoteId, c.primaryServiceUuid, c.serviceUuid, c.characteristicUuid, c.instanceId);
    final group = _listeners.putIfAbsent(key, () => <_ValueSink>{});
    group.add(out);
    out.onCancel = () async {
      group.remove(out);
      if (group.isNotEmpty || !identical(_listeners[key], group)) return;
      _listeners.remove(key);
      if (_listeners.isEmpty) {
        final subscription = _subscription;
        _subscription = null;
        await subscription?.cancel();
      }
    };
    try {
      _subscription ??= source(platform).listen(_dispatch, onError: _error, onDone: _done);
    } catch (error, stack) {
      out.addError(error, stack);
      out.close();
    }
  }

  void _dispatch(BmCharacteristicData event) {
    if (!event.success || _listeners.isEmpty) return;
    // Avoid hashing two or three UUIDs on the common single-characteristic path.
    final key = (event.remoteId, event.primaryServiceUuid, event.serviceUuid, event.characteristicUuid, event.instanceId);
    final Set<_ValueSink>? group;
    if (_listeners.length == 1) {
      if (key != _listeners.keys.first) return;
      group = _listeners.values.first;
    } else {
      group = _listeners[key];
    }
    if (group == null) return;
    if (group.length == 1) {
      group.first.addSync(event.value);
    } else {
      // A synchronous consumer can cancel another listener during dispatch.
      for (final out in group.toList(growable: false)) {
        out.addSync(event.value);
      }
    }
  }

  void _error(Object error, StackTrace stack) {
    for (final group in _listeners.values) {
      for (final out in group) {
        out.addError(error, stack);
      }
    }
  }

  void _done() {
    _subscription = null;
    for (final group in _listeners.values) {
      for (final out in group) {
        out.close();
      }
    }
    _listeners.clear();
  }
}
