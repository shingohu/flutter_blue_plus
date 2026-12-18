import 'dart:async';

import 'package:flutter/services.dart';

import 'flutter_blue_plus_platform_interface.dart';

/// Optional extension. Null means unsupported *before* any write was submitted.
abstract interface class BmPacketWriter {
  BmPacketTransfer? writePackets(BmWriteCharacteristicRequest target,
      List<Uint8List> packets, Duration timeout);
}

/// The public operation scope owns the only Dart deadline. It cancels this
/// handle on interruption before releasing the operation mutex.
final class BmPacketTransfer {
  final Future<void> done;
  final void Function() cancel;
  // Only a matching, still-active native burst can accept extra packets.
  // Its final completion count is authoritative even if an append was late.
  final bool Function(List<Uint8List>)? append;
  int? completed;
  BmPacketTransfer(this.done, this.cancel, {this.append});
}

/// Wire v1. Positional StandardMessageCodec frames preserve typed byte arrays
/// across all embeddings. A reply is already correlated by BinaryMessenger.
/// Never retry a request on the legacy channel after sending it here.
final class BleTransport {
  static const channel = BasicMessageChannel<Object?>(
      'flutter_blue_plus/data.v1', StandardMessageCodec());

  final void Function(BmCharacteristicData) received;
  final void Function(BmCharacteristicData) written;
  final Future<void> Function(MethodCall) control;
  bool _enabled = false;
  bool _queue = false;
  bool _append = false;
  int _nextId = 0;
  final _pending = <String, Object>{};

  BleTransport(this.received, this.written, this.control);

  Future<void> start() async {
    channel.setMessageHandler(_event);
    // Old plugins have no handler and return null. Probe once per restart.
    final capabilities = await channel.send(0);
    _append = capabilities == 7;
    _queue = _append || capabilities == 3;
    _enabled = _queue || capabilities == 1;
  }

  Future<Object?> _event(Object? message) async {
    final frame = message as List;
    final op = frame.first;
    if (op is String || op == 3) {
      if (op == 'OnConnectionStateChanged' || op == 'OnServicesReset') {
        _pending.remove((frame[1] as Map)['remote_id']);
      } else if (op == 'OnDetachedFromEngine') {
        _pending.clear();
      }
      await control(
          MethodCall(op == 3 ? 'OnScanResponse' : op as String, frame[1]));
    } else if (op == 7) {
      // Adjacent notifications already waiting for the platform thread.
      // Preserve packet boundaries, order and individual stream updates.
      final remote = DeviceIdentifier(frame[1]);
      final primary = Guid.parse(frame[2]);
      final service = Guid(frame[3]);
      final characteristic = Guid(frame[4]);
      for (final value in frame[6] as List) {
        received(BmCharacteristicData(
            remoteId: remote,
            primaryServiceUuid: primary,
            serviceUuid: service,
            characteristicUuid: characteristic,
            instanceId: frame[5],
            value: value as Uint8List,
            isNotification: true,
            success: true,
            errorCode: 0,
            errorString: frame[7]));
      }
    } else if (op == 1 || op == 2 || op == 5) {
      final event = BmCharacteristicData(
        remoteId: DeviceIdentifier(frame[1]),
        primaryServiceUuid: Guid.parse(frame[2]),
        serviceUuid: Guid(frame[3]),
        characteristicUuid: Guid(frame[4]),
        instanceId: frame[5],
        value: frame[6] as Uint8List,
        isNotification: op == 5,
        success: frame[7] == 1 || frame[7] == true,
        errorCode: frame[8],
        errorString: frame[9],
      );
      (op == 2 ? written : received)(event);
    }
    return null;
  }

  Future<bool>? read(BmReadCharacteristicRequest r) {
    if (!_enabled) return null;
    return _send([
      1,
      r.remoteId.str,
      r.primaryServiceUuid?.str,
      r.serviceUuid.str,
      r.characteristicUuid.str,
      r.instanceId
    ], r);
  }

  Future<bool>? write(BmWriteCharacteristicRequest r) {
    if (!_enabled) return null;
    final bytes = r.value;
    return _send([
      2,
      r.remoteId.str,
      r.primaryServiceUuid?.str,
      r.serviceUuid.str,
      r.characteristicUuid.str,
      r.instanceId,
      r.writeType.index,
      r.allowLongWrite ? 1 : 0,
      bytes is Uint8List ? bytes : Uint8List.fromList(bytes)
    ], r);
  }

  static PlatformException _error(Object? reply) {
    if (reply is List && reply.length == 4 && reply[0] == -1) {
      return PlatformException(
          code: reply[1], message: reply[2], details: reply[3]);
    }
    return PlatformException(
        code: 'transport', message: 'Missing or invalid BLE reply');
  }

  // A completion may race with disconnection and a new session using the
  // same remote id. Never publish a delayed reply into the new session.
  Future<Object?> _request(List<Object?> frame, Object token) async {
    final remote = frame[1] as String;
    if (_pending.containsKey(remote)) {
      throw PlatformException(
          code: 'transport', message: 'GATT request already pending');
    }
    _pending[remote] = token;
    try {
      final reply = await channel.send(frame);
      if (!identical(_pending[remote], token)) {
        throw PlatformException(
            code: 'transport', message: 'GATT session changed');
      }
      return reply;
    } finally {
      if (identical(_pending[remote], token)) _pending.remove(remote);
    }
  }

  Future<bool> _send(List<Object?> frame, Object request) async {
    final reply = await _request(frame, Object());
    if (reply == true || reply == false) return reply as bool; // separate event
    if (reply is! List || reply.length != 4 || reply[0] != 0) {
      throw _error(reply);
    }
    // Inline completion. Android can answer on the GATT callback thread
    // without posting another event through the platform thread.
    final value = reply[1] as Uint8List;
    final status = reply[2] as int;
    final text = reply[3] as String;
    if (request is BmReadCharacteristicRequest) {
      received(BmCharacteristicData(
          remoteId: request.remoteId,
          primaryServiceUuid: request.primaryServiceUuid,
          serviceUuid: request.serviceUuid,
          characteristicUuid: request.characteristicUuid,
          instanceId: request.instanceId,
          value: value,
          success: status == 0,
          errorCode: status,
          errorString: text));
    } else {
      _ack(request as BmWriteCharacteristicRequest, value, status, text);
    }
    return true;
  }

  void _ack(BmWriteCharacteristicRequest r, Uint8List value, int status,
      String text) {
    written(BmCharacteristicData(
        remoteId: r.remoteId,
        primaryServiceUuid: r.primaryServiceUuid,
        serviceUuid: r.serviceUuid,
        characteristicUuid: r.characteristicUuid,
        instanceId: r.instanceId,
        value: value,
        success: status == 0,
        errorCode: status,
        errorString: text));
  }

  BmPacketTransfer? writePackets(BmWriteCharacteristicRequest r,
      List<Uint8List> packets, Duration timeout) {
    if (!_queue) return null;
    final id = _nextId = (_nextId + 1) & 0x7fffffff;
    final token = Object();
    final remote = r.remoteId.str;
    final canAppend = _append && packets.length < 32;
    final offered = canAppend ? packets.toList() : packets;
    late final BmPacketTransfer transfer;
    bool append(List<Uint8List> extra) {
      if (!identical(_pending[remote], token) ||
          extra.isEmpty ||
          offered.length + extra.length > 32) {
        return false;
      }
      // The offset prevents a missing/late append from creating a hole.
      // Only the original request can acknowledge bytes or fail the burst.
      channel.send([6, remote, id, offered.length, extra]).ignore();
      offered.addAll(extra);
      return true;
    }

    transfer = BmPacketTransfer(
        _batch(r, offered, timeout, id, token,
            (count) => transfer.completed = count), () {
      if (identical(_pending[remote], token)) {
        _pending.remove(remote);
        channel.send([4, remote, id]).ignore();
      }
    }, append: canAppend ? append : null);
    return transfer;
  }

  Future<void> _batch(
      BmWriteCharacteristicRequest r,
      List<Uint8List> packets,
      Duration timeout,
      int id,
      Object token,
      void Function(int) acknowledge) async {
    final remote = r.remoteId.str;
    final initialCount = packets.length;
    final reply = await _request([
      3,
      remote,
      r.primaryServiceUuid?.str,
      r.serviceUuid.str,
      r.characteristicUuid.str,
      r.instanceId,
      packets,
      id,
      timeout.inMilliseconds.clamp(1, 0x7fffffff)
    ], token);
    if (reply is! List || reply.length != 4 || reply[0] != 3) {
      throw _error(reply);
    }
    final completed = reply[1] as int;
    final status = reply[2] as int;
    if (completed < 0 ||
        completed > packets.length ||
        (status == 0 && completed < initialCount)) {
      throw _error(null);
    }
    acknowledge(completed);
    for (var i = 0; i < completed; i++) {
      _ack(r, packets[i], 0, '');
    }
    if (status != 0) {
      throw PlatformException(
          code: 'writePackets',
          message: reply[3],
          details: {'completed': completed, 'status': status});
    }
  }
}
