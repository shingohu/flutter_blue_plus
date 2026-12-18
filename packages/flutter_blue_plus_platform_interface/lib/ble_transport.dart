import 'dart:async';
import 'dart:typed_data';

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

typedef _Target = (DeviceIdentifier, Guid?, Guid, Guid, int);

// Compact requests already contain the StandardMessageCodec Uint8List prefix.
// A single allocation holds both the header and the snapshotted write bytes.
class _DataCodec extends StandardMessageCodec {
  const _DataCodec();

  @override
  ByteData? encodeMessage(Object? message) =>
      message is ByteData ? message : super.encodeMessage(message);
}

ByteData _single(int slot, BmWriteCharacteristicRequest? write) {
  final size = write == null ? 2 : 3 + write.value.length;
  final prefix = size < 254 ? 2 : 4;
  final bytes = Uint8List(prefix + size);
  final data = ByteData.sublistView(bytes);
  bytes[0] = 8; // StandardMessageCodec byte array
  bytes[1] = size < 254 ? size : 254;
  if (prefix == 4) data.setUint16(2, size, Endian.host);
  bytes[prefix] = write == null ? 1 : 2;
  bytes[prefix + 1] = slot;
  if (write != null) {
    bytes[prefix + 2] = write.writeType.index | (write.allowLongWrite ? 2 : 0);
    bytes.setRange(prefix + 3, bytes.length, write.value);
  }
  return data;
}

/// Wire v1. Positional StandardMessageCodec frames preserve typed byte arrays
/// across all embeddings. A reply is already correlated by BinaryMessenger.
/// Never retry a request on the legacy channel after sending it here.
final class BleTransport {
  static const channel =
      BasicMessageChannel<Object?>('flutter_blue_plus/data.v1', _DataCodec());

  final void Function(BmCharacteristicData) received;
  final void Function(BmCharacteristicData) written;
  final Future<void> Function(MethodCall) control;
  bool _compact = false;
  // The FIFO and the native tables are bounded. Only identity metadata is
  // retained. A slot never owns a GATT object or extends a connection.
  final _slots = <_Target, int>{};
  final _owners = List<_Target?>.filled(256, null);
  final _notifications = <int, (_Target, String)>{};
  int _cursor = 0;
  _Target? _recent;
  int _recentSlot = 0;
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
    _forget(null);
    _compact = capabilities == 15;
    _append = _compact || capabilities == 7;
    _queue = _append || capabilities == 3;
    _enabled = _queue || capabilities == 1;
  }

  void _forget(String? remote) {
    _recent = null;
    _slots.removeWhere((k, i) {
      if (remote != null && k.$1.str != remote) return false;
      _owners[i] = null;
      return true;
    });
    _notifications
        .removeWhere((_, t) => remote == null || t.$1.$1.str == remote);
  }

  void _notify(_Target t, Uint8List bytes, String text) {
    received(BmCharacteristicData(
        remoteId: t.$1,
        primaryServiceUuid: t.$2,
        serviceUuid: t.$3,
        characteristicUuid: t.$4,
        instanceId: t.$5,
        value: bytes,
        isNotification: true,
        success: true,
        errorCode: 0,
        errorString: text));
  }

  Future<Object?> _event(Object? message) async {
    if (_compact && message is Uint8List) {
      if (message.length < 2 || message[0] != 5) return null;
      final entry = _notifications[message[1]];
      if (entry != null) {
        _notify(entry.$1, Uint8List.sublistView(message, 2), entry.$2);
      }
      return null;
    }
    final frame = message as List;
    final op = frame.first;
    if (op is String || op == 3) {
      if (op == 'OnConnectionStateChanged' || op == 'OnServicesReset') {
        final remote = (frame[1] as Map)['remote_id'] as String;
        _pending.remove(remote);
        if (_compact) _forget(remote);
      } else if (op == 'OnDetachedFromEngine') {
        _pending.clear();
        _forget(null);
      }
      await control(
          MethodCall(op == 3 ? 'OnScanResponse' : op as String, frame[1]));
    } else if (_compact && op == 7 && frame.length == 3) {
      final entry = _notifications[frame[1]];
      if (entry != null) {
        for (final value in frame[2] as List) {
          _notify(entry.$1, value as Uint8List, entry.$2);
        }
      }
    } else if (op == 1 || op == 2 || op == 5 || op == 7) {
      // Compact notifications share identifiers with later events. Keep a
      // listener from changing their routing by mutating exposed Guid bytes.
      final registration = _compact &&
          ((op == 7 && frame.length == 9) || (op == 5 && frame.length == 11));
      Guid guid(String raw) {
        final parsed = Guid(raw);
        return registration
            ? Guid.fromBytes(List<int>.unmodifiable(parsed.bytes))
            : parsed;
      }

      final t = (
        DeviceIdentifier(frame[1]),
        frame[2] == null || frame[2] == '' ? null : guid(frame[2]),
        guid(frame[3]),
        guid(frame[4]),
        frame[5] as int
      );
      final text = frame[op == 7 ? 7 : 9] as String;
      if (registration) {
        final slot = frame.last as int;
        if (slot >= 0 && slot < 256) _notifications[slot] = (t, text);
      }
      if (op == 7) {
        for (final value in frame[6] as List) {
          _notify(t, value as Uint8List, text);
        }
      } else {
        final event = BmCharacteristicData(
          remoteId: t.$1,
          primaryServiceUuid: t.$2,
          serviceUuid: t.$3,
          characteristicUuid: t.$4,
          instanceId: t.$5,
          value: frame[6] as Uint8List,
          isNotification: op == 5,
          success: frame[7] == 1 || frame[7] == true,
          errorCode: frame[8],
          errorString: text,
        );
        (op == 2 ? written : received)(event);
      }
    }
    return null;
  }

  Future<bool>? read(BmReadCharacteristicRequest r) {
    if (!_enabled) return null;
    return _send((
      r.remoteId,
      r.primaryServiceUuid,
      r.serviceUuid,
      r.characteristicUuid,
      r.instanceId
    ), r);
  }

  Future<bool>? write(BmWriteCharacteristicRequest r) {
    if (!_enabled) return null;
    return _send((
      r.remoteId,
      r.primaryServiceUuid,
      r.serviceUuid,
      r.characteristicUuid,
      r.instanceId
    ), r);
  }

  Object _frame(
      _Target t, BmWriteCharacteristicRequest? write, List<Object>? burst) {
    final op = burst != null
        ? 3
        : write != null
            ? 2
            : 1;
    int? slot;
    if (_compact && (write == null || write.value.length <= 512)) {
      slot = t == _recent ? _recentSlot : _slots[t];
      if (slot != null) {
        _recent = _owners[slot];
        _recentSlot = slot;
        return burst == null ? _single(slot, write) : [3, slot, ...burst];
      }
      slot = _cursor;
      _cursor = (_cursor + 1) & 255;
      final old = _owners[slot];
      if (old != null) _slots.remove(old);
      // Guid.bytes is public. A caller changing the original list must not
      // accidentally address the previously registered characteristic.
      final saved = (
        t.$1,
        t.$2 == null ? null : Guid.fromBytes(Uint8List.fromList(t.$2!.bytes)),
        Guid.fromBytes(Uint8List.fromList(t.$3.bytes)),
        Guid.fromBytes(Uint8List.fromList(t.$4.bytes)),
        t.$5
      );
      _slots[saved] = slot;
      _owners[slot] = _recent = saved;
      _recentSlot = slot;
    }
    final frame = <Object?>[op, t.$1.str, t.$2?.str, t.$3.str, t.$4.str, t.$5];
    if (burst != null) {
      frame.addAll(burst);
    } else if (write != null) {
      final value = write.value;
      frame.addAll([
        write.writeType.index,
        write.allowLongWrite ? 1 : 0,
        value is Uint8List ? value : Uint8List.fromList(value)
      ]);
    }
    // Registration and the first operation share a single channel message.
    return slot == null ? frame : [9, slot, frame];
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
  Future<Object?> _request(_Target t, Object token,
      {BmWriteCharacteristicRequest? write, List<Object>? burst}) async {
    final remote = t.$1.str;
    if (_pending.containsKey(remote)) {
      throw PlatformException(
          code: 'transport', message: 'GATT request already pending');
    }
    _pending[remote] = token;
    try {
      final reply = await channel.send(_frame(t, write, burst));
      if (!identical(_pending[remote], token)) {
        throw PlatformException(
            code: 'transport', message: 'GATT session changed');
      }
      final valid = burst == null
          ? reply is bool || reply is List && reply.length == 4 && reply[0] == 0
          : reply is List && reply.length == 4 && reply[0] == 3;
      if (!valid) _dropSlot(t);
      return reply;
    } catch (_) {
      if (identical(_pending[remote], token)) _dropSlot(t);
      rethrow;
    } finally {
      if (identical(_pending[remote], token)) _pending.remove(remote);
    }
  }

  void _dropSlot(_Target t) {
    if (_recent == t) _recent = null;
    final i = _slots.remove(t);
    if (i != null) _owners[i] = null;
  }

  Future<bool> _send(_Target t, Object request) async {
    final reply = await _request(t, Object(),
        write: request is BmWriteCharacteristicRequest ? request : null);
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
    // At most one append awaits admission. New packets accumulate in the
    // same snapshot during that round trip. No timer delays the first packet.
    int submitted = offered.length;
    bool appending = false;
    Future<void> submitAppends() async {
      appending = true;
      while (submitted < offered.length && identical(_pending[remote], token)) {
        final offset = submitted;
        submitted = offered.length;
        final accepted = await channel
            .send([6, remote, id, offset, offered.sublist(offset, submitted)]);
        if (accepted != true) return;
      }
      appending = false;
    }

    bool append(List<Uint8List> extra) {
      if (!identical(_pending[remote], token) ||
          extra.isEmpty ||
          offered.length + extra.length > 32) {
        return false;
      }
      // The offset prevents a missing/late append from creating a hole.
      // Only the original request can acknowledge bytes or fail the burst.
      offered.addAll(extra);
      if (!appending) submitAppends().ignore();
      return true;
    }

    transfer = BmPacketTransfer(
        _batch(r, offered, timeout, id, token,
            (count) => transfer.completed = count), () {
      if (identical(_pending[remote], token)) {
        _pending.remove(remote);
        _dropSlot((
          r.remoteId,
          r.primaryServiceUuid,
          r.serviceUuid,
          r.characteristicUuid,
          r.instanceId
        ));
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
    final initialCount = packets.length;
    final reply = await _request(
        (
          r.remoteId,
          r.primaryServiceUuid,
          r.serviceUuid,
          r.characteristicUuid,
          r.instanceId
        ),
        token,
        burst: [packets, id, timeout.inMilliseconds.clamp(1, 0x7fffffff)]);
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
