import 'dart:typed_data';

const bool _isJs = identical(0, 0.0);

const _prime1 = 0x9E3779B1;
const _prime2 = 0x85EBCA77;
const _prime3 = 0xC2B2AE3D;
const _prime4 = 0x27D4EB2F;
const _prime5 = 0x165667B1;

/// Computes the 32-bit XXH32 digest of `data[start .. end]` with [seed].
///
/// Pure Dart implementation compatible with Native VM, WASM, and JavaScript.
int xxh32(
  Uint8List data, {
  int start = 0,
  int? end,
  int seed = 0,
}) {
  final stop = end ?? data.length;
  RangeError.checkValidRange(start, stop, data.length);

  final length = stop - start;
  var i = start;
  var h32 = 0;

  if (length >= 16) {
    final bd = ByteData.sublistView(data);
    var v1 = (seed + _prime1 + _prime2) & 0xFFFFFFFF;
    var v2 = (seed + _prime2) & 0xFFFFFFFF;
    var v3 = seed & 0xFFFFFFFF;
    var v4 = (seed - _prime1) & 0xFFFFFFFF;

    final limit = stop - 15;
    while (i < limit) {
      v1 = _round(v1, bd.getUint32(i, .little));
      v2 = _round(v2, bd.getUint32(i + 4, .little));
      v3 = _round(v3, bd.getUint32(i + 8, .little));
      v4 = _round(v4, bd.getUint32(i + 12, .little));
      i += 16;
    }

    h32 =
        (_rotl32(v1, 1) + _rotl32(v2, 7) + _rotl32(v3, 12) + _rotl32(v4, 18)) &
        0xFFFFFFFF;
    h32 = (h32 + length) & 0xFFFFFFFF;

    while (i + 4 <= stop) {
      h32 = (h32 + _mul32(bd.getUint32(i, .little), _prime3)) & 0xFFFFFFFF;
      h32 = _mul32(_rotl32(h32, 17), _prime4);
      i += 4;
    }
  } else {
    h32 = (seed + _prime5 + length) & 0xFFFFFFFF;
    while (i + 4 <= stop) {
      h32 = (h32 + _mul32(_readU32Le(data, i), _prime3)) & 0xFFFFFFFF;
      h32 = _mul32(_rotl32(h32, 17), _prime4);
      i += 4;
    }
  }

  while (i < stop) {
    h32 = (h32 + _mul32(data[i], _prime5)) & 0xFFFFFFFF;
    h32 = _mul32(_rotl32(h32, 11), _prime1);
    i++;
  }

  h32 = _mul32(h32 ^ (h32 >>> 15), _prime2);
  h32 = _mul32(h32 ^ (h32 >>> 13), _prime3);
  h32 ^= h32 >>> 16;

  return (h32 & 0xFFFFFFFF) >>> 0;
}

@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
int _readU32Le(Uint8List data, int i) =>
    data[i] | (data[i + 1] << 8) | (data[i + 2] << 16) | (data[i + 3] << 24);

@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
int _rotl32(int value, int count) =>
    ((value << count) | ((value & 0xFFFFFFFF) >>> (32 - count))) & 0xFFFFFFFF;

@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
int _round(int acc, int input) {
  final mixed = (acc + _mul32(input, _prime2)) & 0xFFFFFFFF;
  return _mul32(_rotl32(mixed, 13), _prime1);
}

@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
int _mul32(int a, int b) {
  if (_isJs) {
    final lo = (a & 0xFFFF) * b;
    final hi = (((a >>> 16) * b) & 0xFFFF) << 16;
    return (lo + hi) & 0xFFFFFFFF;
  }
  return (a * b) & 0xFFFFFFFF;
}
