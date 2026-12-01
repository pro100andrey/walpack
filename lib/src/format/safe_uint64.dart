import 'dart:typed_data';

import 'package:pro_binary/pro_binary.dart';

import '../errors.dart';

const bool _isJs = identical(0, 0.0);
const _twoPow32 = 4294967296;
const _jsMaxSafeInt = 9007199254740991;
const _jsMinSafeInt = -9007199254740991;

/// Writes a signed 64-bit integer in little-endian byte order.
///
/// Uses native `writeInt64` on Dart VM / WASM and splits into two 32-bit
/// writes on JavaScript targets (validating IEEE-754 safe-integer precision).
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
void writeSafeInt64(BinaryWriter writer, int value) {
  if (_isJs) {
    if (value < _jsMinSafeInt || value > _jsMaxSafeInt) {
      throw RangeError.range(
        value,
        _jsMinSafeInt,
        _jsMaxSafeInt,
        'value',
        'Signed integer exceeds JS safe 53-bit integer precision',
      );
    }
    final lo = value % _twoPow32;
    final hi = (value - lo) ~/ _twoPow32;
    writer
      ..writeUint32(lo, .little)
      ..writeInt32(hi, .little);
    return;
  }
  writer.writeInt64(value, .little);
}

/// Reads a signed 64-bit integer in little-endian byte order.
///
/// Mirrors [writeSafeInt64] across Native VM, WASM, and JavaScript.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
int readSafeInt64(BinaryReader reader) {
  if (_isJs) {
    final lo = reader.readUint32(.little);
    final hi = reader.readInt32(.little);
    if (hi < -2097152 || hi > 2097151 || (hi == -2097152 && lo == 0)) {
      throw const WalPackCorruptException(
        'Signed 64-bit integer exceeds JS 53-bit safe range',
      );
    }
    return lo + hi * _twoPow32;
  }
  return reader.readInt64(.little);
}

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
    if (value > _jsMaxSafeInt) {
      throw RangeError.range(
        value,
        0,
        _jsMaxSafeInt,
        'value',
        'Unsigned integer exceeds JS safe 53-bit integer precision',
      );
    }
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
    if (hi > 2097151) {
      throw const WalPackCorruptException(
        'Unsigned 64-bit integer exceeds JS 53-bit safe range',
      );
    }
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

/// Reads a `VarString` while enforcing [maxLength] BEFORE allocating or
/// decoding a multi-megabyte UTF-8 buffer.
String readBoundedVarString(
  BinaryReader reader,
  int maxLength, {
  bool allowEmpty = false,
}) {
  final byteLen = reader.readVarUint();
  if (byteLen < 0 ||
      (!allowEmpty && byteLen == 0) ||
      byteLen > maxLength * 4 ||
      byteLen > reader.availableBytes) {
    throw WalPackCorruptException(
      'String byte length ($byteLen) exceeds limit or buffer bounds',
    );
  }
  if (byteLen == 0) {
    return '';
  }
  final value = reader.readString(byteLen);
  if ((!allowEmpty && value.isEmpty) || value.length > maxLength) {
    throw WalPackCorruptException(
      'Invalid string length (${value.length}, max: $maxLength)',
    );
  }
  return value;
}
