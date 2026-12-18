part of '../flutter_blue_plus.dart';

/// A bounded FIFO for live packets on one characteristic. All packets are
/// written without response. Completion means acceptance by the local stack.
/// A failed session never retries a packet or follows a reconnect.
final class BluetoothWriteSession {
  final BluetoothCharacteristic _target;
  final int maxPendingPackets;
  final Duration _timeout;
  final _packets = <Uint8List>[];
  final _subscriptions = <StreamSubscription>[];
  final _done = Completer<void>();
  Completer<void>? _space;
  Completer<void>? _drained;
  BmPacketTransfer? _transfer;
  int _offered = 0;
  bool _appending = false;
  bool _running = false;
  bool _closing = false;
  Object? _failure;
  StackTrace? _stack;

  BluetoothWriteSession._(this._target, this.maxPendingPackets, this._timeout) {
    _done.future.ignore();
    final platform = FlutterBluePlusPlatform.instance;
    try {
      _subscriptions.add(platform.onConnectionStateChanged.listen((event) {
        if (event.remoteId == _target.remoteId && event.connectionState == BmConnectionStateEnum.disconnected) {
          _fail(StateError('Device disconnected'));
        }
      }, onError: _fail));
      _subscriptions.add(platform.onServicesReset.listen((event) {
        if (event.remoteId == _target.remoteId) _fail(StateError('Services changed'));
      }, onError: _fail));
      _subscriptions.add(platform.onAdapterStateChanged.listen((event) {
        if (event.adapterState == BmAdapterStateEnum.off || event.adapterState == BmAdapterStateEnum.turningOff) {
          _fail(StateError('Bluetooth adapter is off'));
        }
      }, onError: _fail));
    } catch (error, stack) {
      _fail(error, stack);
      rethrow;
    }
  }

  /// Includes all submitted packets awaiting acknowledgement.
  int get pendingPackets => _packets.length;
  Future<void> get done => _done.future;

  /// Wait for capacity, then retry [tryAdd]. Multiple producers can race.
  Future<void> get ready {
    if (_closing) return Future.error(_failure ?? StateError('Session closed'), _stack);
    if (pendingPackets < maxPendingPackets) return Future.value();
    return (_space ??= Completer<void>()).future;
  }

  /// Snapshots an accepted packet. Returns false when the queue is full.
  bool tryAdd(List<int> packet) {
    _checkActive();
    if (_closing) throw StateError('Session closed');
    if (packet.length > 512) throw ArgumentError('Packet exceeds 512 bytes');
    if (pendingPackets >= maxPendingPackets) return false;
    _packets.add(Uint8List.fromList(packet));
    if (!_running) {
      _running = true;
      scheduleMicrotask(_drain);
    } else if (!_appending && _transfer?.append != null && _offered < 32) {
      _appending = true;
      scheduleMicrotask(_append);
    }
    return true;
  }

  /// Throws on overflow. Use [tryAdd] and [ready] for backpressure.
  void add(List<int> packet) {
    if (!tryAdd(packet)) throw StateError('Write queue is full');
  }

  void _checkActive() {
    if (_failure != null) Error.throwWithStackTrace(_failure!, _stack!);
  }

  void _attach(BmPacketTransfer? transfer, int count) {
    _transfer = transfer;
    _offered = count;
    _append();
  }

  void _detach() {
    _transfer = null;
    _offered = 0;
  }

  void _append() {
    _appending = false;
    final append = _transfer?.append;
    if (append == null || _failure != null) return;
    final end = pendingPackets.clamp(0, 32);
    if (_offered < end && append(_packets.sublist(_offered, end))) _offered = end;
  }

  Future<void> _drain() async {
    try {
      while (_packets.isNotEmpty && _failure == null) {
        final chunk = _packets.take(32).toList(growable: false);
        final sent = await _target._writeBurst(chunk, _timeout, session: this);
        if (_failure != null) return;
        _packets.removeRange(0, sent);
        _space?.complete();
        _space = null;
      }
      _drained?.complete();
      _drained = null;
      if (_closing && !_done.isCompleted) {
        _dispose();
        _done.complete();
      }
    } catch (error, stack) {
      _fail(error, stack);
    } finally {
      _running = false;
    }
  }

  /// Wait until the queue becomes empty, including packets added while waiting.
  Future<void> flush() {
    if (_failure != null) return done;
    if (!_running) return Future.value();
    return (_drained ??= Completer<void>()).future;
  }

  /// Stop accepting new packets and drain the queue. Safe to call repeatedly.
  Future<void> close() {
    if (!_closing) {
      _closing = true;
      if (!_running) {
        _dispose();
        _done.complete();
      }
    }
    return done;
  }

  void _fail(Object error, [StackTrace? stack]) {
    if (_done.isCompleted) return;
    _failure = error;
    _stack = stack ?? StackTrace.current;
    _closing = true;
    _packets.clear();
    _space?.completeError(error, _stack);
    _space = null;
    _drained?.completeError(error, _stack);
    _drained = null;
    _dispose();
    _done.completeError(error, _stack);
  }

  void _dispose() {
    for (final sub in _subscriptions) {
      unawaited(sub.cancel());
    }
    _subscriptions.clear();
  }
}
