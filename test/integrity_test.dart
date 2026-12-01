import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/walpack.dart';

Uint8List _ascii(String text) => Uint8List.fromList(utf8.encode(text));

void main() {
  group('CRC32-C (Castagnoli)', () {
    test('matches standard RFC 3720 test vectors', () {
      expect(crc32c(Uint8List(0)), 0x00000000);
      expect(crc32c(_ascii('123456789')), 0xE3069283);

      // 32 zero bytes -> 0x8A9136AA
      expect(crc32c(Uint8List(32)), 0x8A9136AA);

      // 32 bytes of 0xFF -> 0x62A8AB43
      expect(crc32c(Uint8List(32)..fillRange(0, 32, 0xFF)), 0x62A8AB43);
    });

    test('slicing-by-8 and scalar tail agree across all alignments', () {
      final full = Uint8List.fromList(
        List<int>.generate(129, (i) => (i * 37 + 13) & 0xFF),
      );
      for (var len = 0; len <= 64; len++) {
        final slice = Uint8List.sublistView(full, 0, len);
        final viaWhole = crc32c(slice);

        // Compare against byte-by-byte incremental updates.
        var acc = crc32cInitial;
        for (var i = 0; i < len; i++) {
          acc = crc32cUpdate(acc, full, i, i + 1);
        }
        expect(crc32cFinalize(acc), viaWhole, reason: 'length=$len');
      }
    });

    test('incremental update matches single-pass on arbitrary splits', () {
      final data = Uint8List.fromList(
        List<int>.generate(4099, (i) => (i * 19 + 5) & 0xFF),
      );
      final expected = crc32c(data);

      var acc = crc32cInitial;
      acc = crc32cUpdate(acc, data, 0, 7);
      acc = crc32cUpdate(acc, data, 7, 65);
      acc = crc32cUpdate(acc, data, 65, 1029);
      acc = crc32cUpdate(acc, data, 1029, data.length);
      expect(crc32cFinalize(acc), expected);
    });

    test('crc32cCombine matches single-pass across sizes and chains', () {
      final data = Uint8List.fromList(
        List<int>.generate(70000, (i) => (i * 53 + 11) & 0xFF),
      );
      final splits = [0, 1, 7, 64, 4096, 65536];
      for (final split in splits) {
        final a = Uint8List.sublistView(data, 0, split);
        final b = Uint8List.sublistView(data, split);
        final combined = crc32cCombine(crc32c(a), crc32c(b), b.length);
        expect(combined, crc32c(data), reason: 'split=$split');
      }

      // Multi-segment algebraic chain.
      final p1 = Uint8List.sublistView(data, 0, 13);
      final p2 = Uint8List.sublistView(data, 13, 1025);
      final p3 = Uint8List.sublistView(data, 1025, 17389);
      final p4 = Uint8List.sublistView(data, 17389);
      var c = crc32cCombine(crc32c(p1), crc32c(p2), p2.length);
      c = crc32cCombine(c, crc32c(p3), p3.length);
      c = crc32cCombine(c, crc32c(p4), p4.length);
      expect(c, crc32c(data));
    });
  });

  group('XXH32', () {
    test('matches xxhsum reference vectors across lengths 0..36', () {
      expect(xxh32(Uint8List(0)), 0x02CC5D05);
      expect(xxh32(Uint8List(0), seed: 0x9E3779B1), 0x36B78AE7);
      expect(xxh32(_ascii('a')), 0x550D7456);
      expect(xxh32(_ascii('abc')), 0x32D153FF);
      expect(xxh32(_ascii('123456789')), 0x937BAD67);
      expect(xxh32(_ascii('0123456789abcdef')), 0xC2C45B69);
      expect(xxh32(_ascii('0123456789abcdefghijklmnopqrstuvwxyz')), 0x9AA38E7E);
    });
  });

  group('ContentHash', () {
    test('computes deterministic fingerprint and reuses CRC32-C', () {
      final bytes = _ascii('Picaso Design Node Graph Payload v2');
      final hash1 = ContentHash.compute(bytes);
      final hash2 = ContentHash.compute(bytes, knownCrc32c: crc32c(bytes));

      expect(hash1, equals(hash2));
      expect(hash1.hashCode, equals(hash2.hashCode));
      expect(hash1.lo, equals(crc32c(bytes)));
      expect(hash1.toHex().length, 16);
      expect(hash1.isZero, isFalse);
      expect(ContentHash.zero.isZero, isTrue);
    });
  });
}
