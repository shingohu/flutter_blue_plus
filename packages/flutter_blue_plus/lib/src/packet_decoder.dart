import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

// A single worker per subscription keeps decoder state and FIFO ordering.
// Only bytes and decoded values cross isolates. Platform channels stay on root.
void _worker<T>((SendPort, T Function(Uint8List)) config) {
  final (output, decode) = config;
  final input = ReceivePort();
  output.send(input.sendPort);
  input.listen((message) {
    try {
      output.send((decode(message as Uint8List),));
    } catch (error, stack) {
      output.send((error.toString(), stack.toString()));
    }
  });
}

Stream<T> decodeValues<T>(Stream<List<int>> source, T Function(Uint8List) decode, int limit) {
  final waiting = <Uint8List>[];
  Isolate? worker;
  SendPort? input;
  ReceivePort? port;
  StreamSubscription<dynamic>? responses;
  StreamSubscription<List<int>>? subscription;
  late final StreamController<T> output;
  var pending = 0;
  var stopping = false;
  var ended = false;

  Future<void> stop() async {
    if (stopping) return;
    stopping = true;
    port?.close();
    worker?.kill(priority: Isolate.immediate);
    waiting.clear();
    await subscription?.cancel();
  }

  void finish([Object? error, StackTrace? stack]) {
    if (stopping) return;
    if (error != null) output.addError(error, stack);
    unawaited(stop());
    unawaited(output.close());
  }

  void receive(dynamic message) {
    if (stopping) return;
    if (message is SendPort) {
      input = message;
      for (final bytes in waiting) {
        message.send(bytes);
      }
      waiting.clear();
      return;
    }
    if (message is (T,)) {
      output.add(message.$1);
    } else if (message is (String, String)) {
      output.addError(RemoteError(message.$1, message.$2), StackTrace.fromString(message.$2));
    } else {
      finish(StateError('BLE decoder exited unexpectedly: $message'));
      return;
    }
    pending--;
    if (ended && pending == 0) finish();
  }

  Future<void> start() async {
    try {
      final inbox = port = ReceivePort();
      responses = inbox.listen(receive);
      subscription = source.listen(
          (value) {
            if (stopping) return;
            if (pending == limit) {
              finish(StateError('BLE decoder exceeded $limit pending packets'));
              return;
            }
            pending++;
            if (input == null) {
              waiting.add(Uint8List.fromList(value));
            } else {
              // SendPort snapshots mutable bytes before returning.
              input!.send(value is Uint8List ? value : Uint8List.fromList(value));
            }
          },
          onError: finish,
          onDone: () {
            ended = true;
            if (pending == 0) finish();
          });
      worker = await Isolate.spawn(_worker<T>, (inbox.sendPort, decode),
          onError: inbox.sendPort, onExit: inbox.sendPort, debugName: 'BLE packet decoder');
      if (stopping) worker?.kill(priority: Isolate.immediate);
    } catch (error, stack) {
      finish(error, stack);
    }
  }

  output = StreamController<T>(
    onListen: start,
    onPause: () => responses?.pause(),
    onResume: () => responses?.resume(),
    onCancel: stop,
  );
  return output.stream;
}
