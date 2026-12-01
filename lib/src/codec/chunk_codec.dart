import 'dart:typed_data';

import '../errors.dart';
import '../io/platform_codecs_stub.dart'
    if (dart.library.io) '../io/platform_codecs_io.dart';
import 'lz4_block_codec.dart';

/// Codec identifier for uncompressed payloads (`0`).
const codecIdNone = 0;

/// Codec identifier for ZLib/Deflate payloads (`1`, native IO platforms).
const codecIdZlib = 1;

/// Codec identifier for LZ4 block payloads (`2`, pure Dart).
const codecIdLz4 = 2;

/// First user-defined custom codec identifier (`128..255`).
const codecIdCustomMin = 128;

/// Abstraction for compressing and decompressing chunk and operation payloads.
///
/// Codecs are identified by an 8-bit unsigned [id] stored in chunk metadata and
/// WAL operation headers. Built-in IDs are `0..127`; custom codecs should use
/// IDs in `128..255`.
abstract interface class ChunkCodec {
  /// Unique 8-bit codec identifier (`0..255`).
  int get id;

  /// Human-readable codec name for diagnostics.
  String get name;

  /// Compresses raw bytes [input].
  Uint8List encode(Uint8List input);

  /// Decompresses [input] back to [expectedRawLength] bytes.
  Uint8List decode(Uint8List input, int expectedRawLength);
}

/// Identity codec ([codecIdNone]) that returns views directly without copying.
final class NoneChunkCodec implements ChunkCodec {
  /// Creates a [NoneChunkCodec].
  const NoneChunkCodec();

  @override
  int get id => codecIdNone;

  @override
  String get name => 'none';

  @override
  Uint8List encode(Uint8List input) => input;

  @override
  Uint8List decode(Uint8List input, int expectedRawLength) {
    if (input.length != expectedRawLength) {
      throw WalPackCodecException(
        'Raw length mismatch for uncompressed chunk: '
        'got ${input.length}, expected $expectedRawLength',
      );
    }
    return input;
  }
}

/// Fixed-time (`O(1)`) lookup table of registered [ChunkCodec]s keyed by byte
/// ID.
final class CodecRegistry {
  /// Creates a [CodecRegistry] containing [codecs].
  ///
  /// [NoneChunkCodec] (`id == 0`) is always guaranteed to be registered unless
  /// explicitly overridden.
  CodecRegistry([Iterable<ChunkCodec> codecs = const []])
    : _byId = List<ChunkCodec?>.filled(256, null) {
    _byId[codecIdNone] = const NoneChunkCodec();
    for (final codec in codecs) {
      register(codec);
    }
  }

  /// Creates the pure-Dart cross-platform codec set (`none` + `lz4`).
  ///
  /// Safe across Native VM, WASM, and JavaScript web targets.
  factory CodecRegistry.core() =>
      CodecRegistry([const NoneChunkCodec(), Lz4BlockCodec()]);

  /// Creates the standard codec set for the current runtime platform.
  ///
  /// Includes `none`, `lz4`, and `zlib` on native `dart:io` platforms, or
  /// `none` + `lz4` on Web targets.
  factory CodecRegistry.standard() => CodecRegistry(platformStandardCodecs());

  final List<ChunkCodec?> _byId;

  /// Registers [codec], replacing any previous codec with the same
  /// [ChunkCodec.id].
  void register(ChunkCodec codec) {
    RangeError.checkValueInInterval(codec.id, 0, 255, 'codec.id');
    _byId[codec.id] = codec;
  }

  /// Returns the registered [ChunkCodec] for [codecId], or `null` if missing.
  @pragma('vm:prefer-inline')
  ChunkCodec? operator [](int codecId) =>
      codecId >= 0 && codecId < 256 ? _byId[codecId] : null;

  /// Returns the registered [ChunkCodec] for [codecId] or throws
  /// [WalPackCodecException] if no codec is registered for that ID.
  @pragma('vm:prefer-inline')
  ChunkCodec require(int codecId) {
    final codec = this[codecId];
    if (codec == null) {
      throw WalPackCodecException('No codec registered for id=$codecId');
    }
    return codec;
  }
}
