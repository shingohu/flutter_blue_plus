import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'flutter_blue_plus_platform_interface.dart';

/// A submitted single request lost its GATT callback. The public operation
/// must still be settled by its existing lifecycle listeners or deadline.
final class BmGattInterrupted extends PlatformException {
  BmGattInterrupted._(String code, String message)
      : super(code: code, message: message, details: 0);
}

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

/// Only negotiated backends that complete single requests in their reply.
/// Events still reach listeners, but a second subscription is unnecessary.
abstract interface class BmInlineTransport {
  BleTransport? get inlineTransport;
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
  final String writeSuccess;
  final bool _legacyAndroidAbort;
  bool _shortReplies = false;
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

  BleTransport(this.received, this.written, this.control,
      {this.writeSuccess = 'GATT_SUCCESS', bool legacyAndroidAbort = false})
      : _legacyAndroidAbort = legacyAndroidAbort;

  Future<void> start() async {
    channel.setMessageHandler(_event);
    // Old plugins have no handler and return null. Probe once per restart.
    final capabilities = await channel.send(0);
    _forget(null);
    _shortReplies = capabilities == 31;
    _compact = _shortReplies || capabilities == 15;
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

  bool get repliesInline => _shortReplies;

  _Target _readTarget(BmReadCharacteristicRequest r) => (
        r.remoteId,
        r.primaryServiceUuid,
        r.serviceUuid,
        r.characteristicUuid,
        r.instanceId
      );

  _Target _writeTarget(BmWriteCharacteristicRequest r) => (
        r.remoteId,
        r.primaryServiceUuid,
        r.serviceUuid,
        r.characteristicUuid,
        r.instanceId
      );

  Future<bool>? read(BmReadCharacteristicRequest r) =>
      _enabled ? _send(_readTarget(r), null) : null;

  Future<bool>? write(BmWriteCharacteristicRequest r) =>
      _enabled ? _send(_writeTarget(r), r) : null;

  Future<BmCharacteristicData> readInline(BmReadCharacteristicRequest r) =>
      _inline(_readTarget(r), null);

  Future<BmCharacteristicData> writeInline(BmWriteCharacteristicRequest r) =>
      _inline(_writeTarget(r), r);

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
        !_shortReplies && value is Uint8List ? value : Uint8List.fromList(value)
      ]);
    }
    // Registration and the first operation share a single channel message.
    return slot == null ? frame : [9, slot, frame];
  }

  PlatformException _error(Object? reply,
      {bool single = false, bool stale = false}) {
    // A service reset can retire the slot before its abort arrives. Only an
    // explicit interruption of a single request can wait for lifecycle events.
    // Older Android data.v1 builds used the exact transport tuple below.
    if (reply case [-1, final String code, final String message, 0]
        when single) {
      if (code == 'gattInterrupted' ||
          (_legacyAndroidAbort &&
              code == 'transport' &&
              message == 'GATT session ended')) {
        return BmGattInterrupted._(code, message);
      }
    }
    if (stale) {
      return PlatformException(
          code: 'transport', message: 'GATT session changed');
    }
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
      final frame = _frame(t, write, burst);
      final reply = await channel.send(frame);
      if (!identical(_pending[remote], token)) {
        throw _error(reply, single: burst == null, stale: true);
      }
      if (_shortReplies && burst == null) {
        if (write == null && reply is Uint8List) return reply;
        if (write != null && reply is int && reply == 0) {
          // The OS acknowledged the exact bytes in this request. Return the
          // snapshot, even if the caller changed its input during the write.
          if (frame is ByteData) {
            return Uint8List.sublistView(
                frame, frame.getUint8(1) == 254 ? 7 : 5);
          }
          final list = frame as List;
          return (list.first == 9 ? list[2] : list)[8] as Uint8List;
        }
      }
      final valid = burst == null
          ? (!_shortReplies && reply is bool) ||
              reply is List && reply.length == 4 && reply[0] == 0
          : reply is List && reply.length == 4 && reply[0] == 3;
      if (!valid) throw _error(reply, single: burst == null);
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

  Future<bool> _send(_Target t, BmWriteCharacteristicRequest? write) async {
    final reply = await _request(t, Object(), write: write);
    if (reply is bool) return reply; // separate event on older backends
    _publish(t, write, reply);
    return true;
  }

  Future<BmCharacteristicData> _inline(
      _Target t, BmWriteCharacteristicRequest? write) async {
    if (!repliesInline) throw StateError('Inline BLE reply unavailable');
    final reply = await _request(t, Object(), write: write);
    return _publish(t, write, reply);
  }

  BmCharacteristicData _publish(
      _Target t, BmWriteCharacteristicRequest? write, Object? reply) {
    final Uint8List value;
    final int status;
    final String text;
    if (reply is Uint8List && _shortReplies) {
      value = reply;
      status = 0;
      text = write == null ? 'GATT_SUCCESS' : writeSuccess;
    } else if (reply is List && reply.length == 4 && reply[0] == 0) {
      value = reply[1] as Uint8List;
      status = reply[2] as int;
      text = reply[3] as String;
    } else {
      throw _error(reply);
    }
    return _emit(t, write == null, value, status, text);
  }

  BmCharacteristicData _emit(
      _Target t, bool read, Uint8List value, int status, String text) {
    final event = BmCharacteristicData(
        remoteId: t.$1,
        primaryServiceUuid: t.$2,
        serviceUuid: t.$3,
        characteristicUuid: t.$4,
        instanceId: t.$5,
        value: value,
        success: status == 0,
        errorCode: status,
        errorString: text);
    (read ? received : written)(event);
    return event;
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
        _dropSlot(_writeTarget(r));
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
    final target = _writeTarget(r);
    final reply = await _request(target, token,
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
      _emit(target, false, packets[i], 0, '');
    }
    if (status != 0) {
      throw PlatformException(
          code: 'writePackets',
          message: reply[3],
          details: {'completed': completed, 'status': status});
    }
  }
}
