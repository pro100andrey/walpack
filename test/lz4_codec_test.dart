import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/walpack.dart';

void main() {
  group('Lz4BlockCodec', () {
    late Lz4BlockCodec codec;

    setUp(() {
      codec = Lz4BlockCodec();
    });

    test('roundtrips empty and small inputs (0..64 bytes)', () {
      expect(codec.encode(Uint8List(0)), isEmpty);
      expect(codec.decode(Uint8List(0), 0), isEmpty);

      for (var len = 1; len <= 64; len++) {
        final raw = Uint8List.fromList(
          List<int>.generate(len, (i) => (i * 11) & 0xFF),
        );
        final compressed = codec.encode(raw);
        final restored = codec.decode(compressed, raw.length);
        expect(restored, equals(raw), reason: 'len=$len');
      }
    });

    test('compresses and restores RLE overlapping matches (offset 1..4)', () {
      for (final period in [1, 2, 3, 4]) {
        final raw = Uint8List.fromList(
          List<int>.generate(10000, (i) => 0x41 + (i % period)),
        );
        final compressed = codec.encode(raw);
        expect(compressed.length, lessThan(200));
        final restored = codec.decode(compressed, raw.length);
        expect(restored, equals(raw));
      }
    });

    test('roundtrips structured realistic design graph data', () {
      final raw = Uint8List(128 * 1024);
      final bd = ByteData.sublistView(raw);
      for (var i = 0; i < raw.length ~/ 16; i++) {
        bd
          ..setUint32(i * 16, i % 32, .little)
          ..setFloat32(i * 16 + 4, (i % 200) * 1.5, .little)
          ..setUint32(i * 16 + 8, 0xFF2B6CB0, .little)
          ..setUint32(i * 16 + 12, i & ~0x3, .little);
      }

      final compressed = codec.encode(raw);
      expect(compressed.length, lessThan((raw.length * 60) ~/ 100));
      final restored = codec.decode(compressed, raw.length);
      expect(restored, equals(raw));
    });

    test(
      'roundtrips incompressible random data and sliced Uint8List views',
      () {
        final rng = Random(42);
        final backing = Uint8List.fromList(
          List<int>.generate(70000, (_) => rng.nextInt(256)),
        );
        final slice = Uint8List.sublistView(backing, 313, 66000);
        final compressed = codec.encode(slice);
        final restored = codec.decode(compressed, slice.length);
        expect(restored, equals(slice));
      },
    );

    test('long match extension (> 270 bytes) encodes and decodes cleanly', () {
      final pattern = List<int>.generate(16, (i) => (i * 13 + 7) & 0xFF);
      final raw = Uint8List.fromList(
        List<int>.generate(50000, (i) => pattern[i % pattern.length]),
      );
      final compressed = codec.encode(raw);
      expect(compressed.length, lessThan(400));
      final restored = codec.decode(compressed, raw.length);
      expect(restored, equals(raw));
    });

    test(
      'overlapping periodic matches across offsets 2..165 decode cleanly',
      () {
        for (final period in [2, 3, 5, 7, 15, 16, 165]) {
          for (final size in [64, 513, 65536]) {
            final raw = Uint8List.fromList(
              List<int>.generate(size, (i) => ((i % period) * 19 + 3) & 0xFF),
            );
            final compressed = codec.encode(raw);
            final restored = codec.decode(compressed, raw.length);
            expect(restored, equals(raw), reason: 'period=$period size=$size');
          }
        }
      },
    );

    test('hash table base reset across repeated calls remains consistent', () {
      final chunk = Uint8List.fromList(
        List<int>.generate(4096, (i) => (i >> 2) & 0xFF),
      );
      for (var i = 0; i < 200; i++) {
        final c = codec.encode(chunk);
        final d = codec.decode(c, chunk.length);
        expect(d, equals(chunk));
      }
    });

    test('throws WalPackCodecException on malformed or truncated blocks', () {
      expect(
        () => codec.decode(Uint8List.fromList([0x10, 0x00]), 0),
        throwsA(isA<WalPackCodecException>()),
      );
      expect(
        () => codec.decode(Uint8List(0), 10),
        throwsA(isA<WalPackCodecException>()),
      );
      // Zero match offset
      expect(
        () => codec.decode(
          Uint8List.fromList([0x40, 1, 2, 3, 4, 0, 0, 0x00]),
          20,
        ),
        throwsA(isA<WalPackCodecException>()),
      );
      // Match offset exceeding output written so far
      expect(
        () => codec.decode(
          Uint8List.fromList([0x20, 1, 2, 99, 0, 0x00]),
          20,
        ),
        throwsA(isA<WalPackCodecException>()),
      );
      // Output length shorter than expectedRawLength
      final raw = Uint8List.fromList(List<int>.filled(30, 0x55));
      final valid = codec.encode(raw);
      expect(
        () => codec.decode(valid, 31),
        throwsA(isA<WalPackCodecException>()),
      );
    });
  });
}
