import 'dart:typed_data';

/// Castagnoli CRC32-C polynomial (reversed).
const _crc32cPoly = 0x82F63B78;

/// Initial running CRC32-C accumulator value (pre-inversion).
const crc32cInitial = 0xFFFFFFFF;

/// Minimum slice length for wrapping with [ByteData.sublistView] in the
/// slicing-by-8 loop so tiny header checks remain zero-allocation.
const _byteDataThreshold = 32;

/// Lazily initialized 8x256 lookup tables for slicing-by-8 CRC32-C.
final List<Uint32List> _tables = _buildTables();

List<Uint32List> _buildTables() {
  final tables = List<Uint32List>.generate(
    8,
    (_) => Uint32List(256),
    growable: false,
  );
  final t0 = tables[0];

  for (var i = 0; i < 256; i++) {
    var crc = i;
    for (var bit = 0; bit < 8; bit++) {
      if ((crc & 1) != 0) {
        crc = (crc >>> 1) ^ _crc32cPoly;
      } else {
        crc >>>= 1;
      }
    }
    t0[i] = crc & 0xFFFFFFFF;
  }

  for (var t = 1; t < 8; t++) {
    final prev = tables[t - 1];
    final curr = tables[t];
    for (var i = 0; i < 256; i++) {
      final p = prev[i];
      curr[i] = (t0[p & 0xFF] ^ (p >>> 8)) & 0xFFFFFFFF;
    }
  }

  return tables;
}

/// Computes the CRC32-C (Castagnoli) checksum of `data[start .. end]`.
///
/// Uses slicing-by-8 lookup combined with unaligned 32-bit word loads on larger
/// buffers for high AOT throughput.
@pragma('vm:prefer-inline')
int crc32c(Uint8List data, [int start = 0, int? end]) =>
    crc32cFinalize(crc32cUpdate(crc32cInitial, data, start, end));

/// Updates an incremental CRC32-C [crc] accumulator over `data[start .. end]`.
///
/// Pass [crc32cInitial] for the first chunk and pass the returned accumulator
/// into [crc32cFinalize] once all chunks have been fed.
int crc32cUpdate(int crc, Uint8List data, [int start = 0, int? end]) {
  final stop = end ?? data.length;
  RangeError.checkValidRange(start, stop, data.length);

  var acc = crc & 0xFFFFFFFF;
  var i = start;

  final t0 = _tables[0];
  final t1 = _tables[1];
  final t2 = _tables[2];
  final t3 = _tables[3];
  final t4 = _tables[4];
  final t5 = _tables[5];
  final t6 = _tables[6];
  final t7 = _tables[7];

  final length = stop - start;
  if (length >= _byteDataThreshold) {
    final bd = ByteData.sublistView(data);
    final fastEnd = stop - 7;
    while (i < fastEnd) {
      final lo = bd.getUint32(i, .little) ^ acc;
      final hi = bd.getUint32(i + 4, .little);

      acc =
          t7[lo & 0xFF] ^
          t6[(lo >>> 8) & 0xFF] ^
          t5[(lo >>> 16) & 0xFF] ^
          t4[(lo >>> 24) & 0xFF] ^
          t3[hi & 0xFF] ^
          t2[(hi >>> 8) & 0xFF] ^
          t1[(hi >>> 16) & 0xFF] ^
          t0[(hi >>> 24) & 0xFF];
      i += 8;
    }
  } else {
    final fastEnd = stop - 7;
    while (i < fastEnd) {
      final lo =
          (data[i] |
              (data[i + 1] << 8) |
              (data[i + 2] << 16) |
              (data[i + 3] << 24)) ^
          acc;
      final hi =
          data[i + 4] |
          (data[i + 5] << 8) |
          (data[i + 6] << 16) |
          (data[i + 7] << 24);

      acc =
          t7[lo & 0xFF] ^
          t6[(lo >>> 8) & 0xFF] ^
          t5[(lo >>> 16) & 0xFF] ^
          t4[(lo >>> 24) & 0xFF] ^
          t3[hi & 0xFF] ^
          t2[(hi >>> 8) & 0xFF] ^
          t1[(hi >>> 16) & 0xFF] ^
          t0[(hi >>> 24) & 0xFF];
      i += 8;
    }
  }

  // Scalar tail (0..7 bytes).
  while (i < stop) {
    acc = (t0[(acc ^ data[i]) & 0xFF] ^ (acc >>> 8)) & 0xFFFFFFFF;
    i++;
  }

  return acc & 0xFFFFFFFF;
}

/// Finalizes a running CRC32-C accumulator into an unsigned 32-bit digest.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
int crc32cFinalize(int crc) => ((crc ^ 0xFFFFFFFF) & 0xFFFFFFFF) >>> 0;

final List<Uint32List> _combineMatrices = _buildCombineMatrices();

@pragma('vm:prefer-inline')
int _gf2MatrixTimes(Uint32List mat, int vec) {
  var sum = 0;
  var v = vec >>> 0;
  var idx = 0;
  while (v != 0) {
    if ((v & 1) != 0) {
      sum ^= mat[idx];
    }
    v >>>= 1;
    idx++;
  }
  return sum >>> 0;
}

Uint32List _gf2MatrixSquare(Uint32List mat) {
  final square = Uint32List(32);
  for (var n = 0; n < 32; n++) {
    square[n] = _gf2MatrixTimes(mat, mat[n]);
  }
  return square;
}

List<Uint32List> _buildCombineMatrices() {
  // Base matrix transforms CRC state by 1 zero bit under reflected CRC32-C.
  final odd1 = Uint32List(32);
  odd1[0] = _crc32cPoly;
  for (var n = 1; n < 32; n++) {
    odd1[n] = (1 << (n - 1)) >>> 0;
  }
  final even2 = _gf2MatrixSquare(odd1); // 2 bits
  final even4 = _gf2MatrixSquare(even2); // 4 bits
  final byte1 = _gf2MatrixSquare(even4); // 8 bits = 1 byte

  // Matrices[k] shifts CRC state by 2^k zero bytes (up to 2^39 = 512 GiB).
  final matrices = List<Uint32List>.filled(40, byte1);
  for (var k = 1; k < 40; k++) {
    matrices[k] = _gf2MatrixSquare(matrices[k - 1]);
  }
  return matrices;
}

/// Algebraically combines two finalized CRC32-C digests: given
/// `crc1 = crc32c(chunk1)` and `crc2 = crc32c(chunk2)`, returns
/// `crc32c(chunk1 + chunk2)` in O(log(len2)) GF(2) steps without re-scanning.
int crc32cCombine(int crc1, int crc2, int len2) {
  if (len2 <= 0) {
    return crc1 >>> 0;
  }
  var c1 = crc1 >>> 0;
  final c2 = crc2 >>> 0;
  var rem = len2;
  final mats = _combineMatrices;
  var bit = 0;
  while (rem > 0) {
    if ((rem & 1) != 0) {
      c1 = _gf2MatrixTimes(mats[bit], c1);
    }
    rem = rem ~/ 2;
    bit++;
  }
  return (c1 ^ c2) >>> 0;
}
