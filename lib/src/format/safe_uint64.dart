import 'dart:typed_data';

import 'package:pro_binary/pro_binary.dart';

const bool _isJs = identical(0, 0.0);
const _twoPow32 = 4294967296;

/// Writes a non-negative 64-bit unsigned integer in little-endian byte order.
///
/// Uses native `writeUint64` on Dart VM / WASM and splits into two 32-bit
/// writes on JavaScript targets where `ByteData.setUint64` is unsupported.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
void writeSafeUint64(BinaryWriter writer, int value) {
  if (value < 0) {
    throw RangeError.value(value, 'value', 'Must be non-negative');
  }
  if (_isJs) {
    final lo = value % _twoPow32;
    final hi = (value - lo) ~/ _twoPow32;
    writer
      ..writeUint32(lo, .little)
      ..writeUint32(hi, .little);
    return;
  }
  writer.writeUint64(value, .little);
}

/// Reads an unsigned 64-bit integer in little-endian byte order.
///
/// Mirrors [writeSafeUint64] so the wire format is identical across Native VM,
/// WASM, and JavaScript.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
int readSafeUint64(BinaryReader reader) {
  if (_isJs) {
    final lo = reader.readUint32(.little);
    final hi = reader.readUint32(.little);
    return lo + hi * _twoPow32;
  }
  return reader.readUint64(.little);
}

/// Writes a 32-bit unsigned integer at a previously written [position] in LE.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
void backpatchUint32Le(BinaryWriter writer, int position, int value) {
  writer.setUint32(position, value, Endian.little);
}
