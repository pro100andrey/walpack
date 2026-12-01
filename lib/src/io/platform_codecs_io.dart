import 'dart:io';
import 'dart:typed_data';

import '../codec/chunk_codec.dart';
import '../codec/lz4_block_codec.dart';
import '../errors.dart';

/// ZLib/Deflate [ChunkCodec] ([codecIdZlib]) backed by `dart:io`'s
/// [ZLibCodec].
final class ZLibChunkCodec implements ChunkCodec {
  /// Creates a [ZLibChunkCodec] with compression [level] (`-1..9`, default
  /// `6`).
  ZLibChunkCodec({this.level = ZLibOption.defaultLevel})
    : _codec = ZLibCodec(level: level),
      _decoder = ZLibDecoder();

  /// Deflate compression level.
  final int level;

  final ZLibCodec _codec;
  final ZLibDecoder _decoder;

  @override
  int get id => codecIdZlib;

  @override
  String get name => 'zlib';

  @override
  Uint8List encode(Uint8List input) {
    final encoded = _codec.encode(input);
    return encoded is Uint8List ? encoded : Uint8List.fromList(encoded);
  }

  @override
  Uint8List decode(Uint8List input, int expectedRawLength) {
    RangeError.checkNotNegative(expectedRawLength, 'expectedRawLength');
    final sink = _BoundedBytesSink(expectedRawLength);
    try {
      _decoder.startChunkedConversion(sink)
        ..add(input)
        ..close();
    } on WalPackCodecException {
      rethrow;
    } on Object catch (error) {
      throw WalPackCodecException('ZLib decode failed', error);
    }
    if (sink.offset != expectedRawLength) {
      throw WalPackCodecException(
        'ZLib decoded length mismatch: got ${sink.offset}, '
        'expected $expectedRawLength',
      );
    }
    return sink.buffer;
  }
}

final class _BoundedBytesSink implements Sink<List<int>> {
  _BoundedBytesSink(int capacity) : buffer = Uint8List(capacity);

  final Uint8List buffer;
  var offset = 0;

  @override
  void add(List<int> data) {
    if (data.isEmpty) {
      return;
    }
    final nextOffset = offset + data.length;
    if (nextOffset > buffer.length) {
      throw WalPackCodecException(
        'ZLib decoded output exceeds expectedRawLength (${buffer.length})',
      );
    }
    buffer.setRange(offset, nextOffset, data);
    offset = nextOffset;
  }

  @override
  void close() {}
}

/// Standard codecs on native `dart:io` platforms (`none` + `zlib` + `lz4`).
List<ChunkCodec> platformStandardCodecs() => [
  const NoneChunkCodec(),
  ZLibChunkCodec(),
  Lz4BlockCodec(),
];
