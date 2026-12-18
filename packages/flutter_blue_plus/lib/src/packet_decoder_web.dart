import 'dart:typed_data';

Stream<T> decodeValues<T>(Stream<List<int>> source, T Function(Uint8List) decode, int limit) {
  return source.map((value) => decode(Uint8List.fromList(value)));
}
