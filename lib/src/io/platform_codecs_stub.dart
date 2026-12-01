import '../codec/chunk_codec.dart';
import '../codec/lz4_block_codec.dart';

/// Standard pure-Dart codecs on non-`dart:io` platforms (Web/WASM).
List<ChunkCodec> platformStandardCodecs() => [
  const NoneChunkCodec(),
  Lz4BlockCodec(),
];
