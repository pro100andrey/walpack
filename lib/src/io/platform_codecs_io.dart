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
    : _codec = ZLibCodec(level: level);

  /// Deflate compression level.
  final int level;

  final ZLibCodec _codec;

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
    final List<int> decoded;
    try {
      decoded = _codec.decode(input);
    } on Object catch (error) {
      throw WalPackCodecException('ZLib decode failed', error);
    }
    if (decoded.length != expectedRawLength) {
      throw WalPackCodecException(
        'ZLib decoded length mismatch: got ${decoded.length}, '
        'expected $expectedRawLength',
      );
    }
    return decoded is Uint8List ? decoded : Uint8List.fromList(decoded);
  }
}

/// Standard codecs on native `dart:io` platforms (`none` + `zlib` + `lz4`).
List<ChunkCodec> platformStandardCodecs() => [
  const NoneChunkCodec(),
  ZLibChunkCodec(),
  Lz4BlockCodec(),
];
