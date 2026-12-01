import 'dart:typed_data';

import '../errors.dart';
import 'chunk_codec.dart';

const bool _isJs = identical(0, 0.0);

const _minMatch = 4;
const _lastLiterals = 5;
const _mfLimit = 12;
const _hashLog = 14;
const int _hashSize = 1 << _hashLog;
const int _hashShift = 32 - _hashLog;
const _incompressibleSkipShift = 6;
const _maxDistance = 65535;
const _hashPrime = 2654435761;
const _maxBaseOffset = 0x3FFFFFFF;

/// Pure-Dart LZ4 block compressor and decompressor implementing [ChunkCodec].
///
/// Uses the standard LZ4 block format (no frame header), making compressed
/// payloads interoperable with any standard LZ4 block implementation while
/// guaranteeing 100% pure-Dart portability across Native VM, WASM, and Web.
///
/// The compressor keeps a reusable 16K-entry hash table with monotonic base
/// offsets so repeated calls do not pay hash-table zeroing costs.
final class Lz4BlockCodec implements ChunkCodec {
  /// Creates a stateful [Lz4BlockCodec] instance.
  ///
  /// Each instance maintains a small reusable 64 KiB hash table for zero-clear
  /// compression; callers can share an instance within an isolate.
  Lz4BlockCodec() : _hashTable = Int32List(_hashSize);

  final Int32List _hashTable;
  var _baseOffset = 1;

  @override
  int get id => codecIdLz4;

  @override
  String get name => 'lz4';

  /// Compresses [input] into standard LZ4 block format.
  @override
  Uint8List encode(Uint8List input) {
    final len = input.length;
    if (len == 0) {
      return Uint8List(0);
    }

    final maxOut = len + (len ~/ 255) + 16;
    final out = Uint8List(maxOut);

    if (len < _mfLimit + 1) {
      final op = _emitLastLiterals(out, 0, input, 0, len);
      return Uint8List.sublistView(out, 0, op);
    }

    if (_baseOffset + len >= _maxBaseOffset) {
      _hashTable.fillRange(0, _hashSize, 0);
      _baseOffset = 1;
    }

    final base = _baseOffset;
    final table = _hashTable;
    final limit = len - _mfLimit;
    final matchLimit = len - _lastLiterals;

    var anchor = 0;
    var ip = 0;
    var op = 0;

    table[_hash4(input, 0)] = base;
    ip = 1;
    var forwardH = _hash4(input, ip);

    while (true) {
      var matchIdx = 0;
      var findMatchAttempts = 1 << _incompressibleSkipShift;
      var nextIp = ip;
      var nextH = forwardH;

      var exhausted = false;
      while (true) {
        ip = nextIp;
        final h = nextH;
        final step = findMatchAttempts >> _incompressibleSkipShift;
        findMatchAttempts++;
        nextIp = ip + step;
        if (nextIp > limit) {
          exhausted = true;
          break;
        }
        nextH = _hash4(input, nextIp);

        final stored = table[h];
        table[h] = base + ip;
        matchIdx = stored - base;
        if (matchIdx >= 0 &&
            ip - matchIdx <= _maxDistance &&
            input[matchIdx] == input[ip] &&
            input[matchIdx + 1] == input[ip + 1] &&
            input[matchIdx + 2] == input[ip + 2] &&
            input[matchIdx + 3] == input[ip + 3]) {
          break;
        }
      }

      if (exhausted) {
        break;
      }

      while (ip > anchor &&
          matchIdx > 0 &&
          input[ip - 1] == input[matchIdx - 1]) {
        ip--;
        matchIdx--;
      }

      // Inner loop for back-to-back matches.
      while (true) {
        final litLen = ip - anchor;
        final tokenPos = op++;
        var token = (litLen >= 15 ? 15 : litLen) << 4;

        if (litLen >= 15) {
          var rem = litLen - 15;
          while (rem >= 255) {
            out[op++] = 255;
            rem -= 255;
          }
          out[op++] = rem;
        }

        if (litLen > 0) {
          if (litLen <= 8) {
            for (var k = 0; k < litLen; k++) {
              out[op + k] = input[anchor + k];
            }
          } else {
            out.setRange(op, op + litLen, input, anchor);
          }
          op += litLen;
        }

        // Write 16-bit LE match offset.
        final distance = ip - matchIdx;
        out[op++] = distance & 0xFF;
        out[op++] = (distance >> 8) & 0xFF;

        // Extend match forward.
        ip += _minMatch;
        matchIdx += _minMatch;
        final matchStart = ip;
        while (ip < matchLimit && input[ip] == input[matchIdx]) {
          ip++;
          matchIdx++;
        }
        final matchExtra = ip - matchStart;

        if (matchExtra >= 15) {
          token |= 15;
          var rem = matchExtra - 15;
          while (rem >= 255) {
            out[op++] = 255;
            rem -= 255;
          }
          out[op++] = rem;
        } else {
          token |= matchExtra;
        }
        out[tokenPos] = token;

        anchor = ip;

        if (ip > limit) {
          _baseOffset = base + len + 1;
          final finalOp = _emitLastLiterals(
            out,
            op,
            input,
            anchor,
            len - anchor,
          );
          return _trimOutput(out, finalOp);
        }

        table[_hash4(input, ip - 2)] = base + ip - 2;

        // Check immediate next match at current anchor.
        final hNow = _hash4(input, ip);
        final storedNow = table[hNow];
        table[hNow] = base + ip;
        final cand = storedNow - base;
        if (cand >= 0 &&
            ip - cand <= _maxDistance &&
            input[cand] == input[ip] &&
            input[cand + 1] == input[ip + 1] &&
            input[cand + 2] == input[ip + 2] &&
            input[cand + 3] == input[ip + 3]) {
          matchIdx = cand;
          continue;
        }

        ip++;
        forwardH = _hash4(input, ip);
        break;
      }
    }

    _baseOffset = base + len + 1;
    final finalOp = _emitLastLiterals(out, op, input, anchor, len - anchor);
    return _trimOutput(out, finalOp);
  }

  /// Decompresses an LZ4 block [input] whose uncompressed size is
  /// [expectedRawLength].
  ///
  /// Validates all length prefixes, match offsets, and output bounds; throws
  /// [WalPackCodecException] on any malformed or truncated input.
  @override
  Uint8List decode(Uint8List input, int expectedRawLength) {
    if (expectedRawLength < 0) {
      throw ArgumentError.value(
        expectedRawLength,
        'expectedRawLength',
        'Must be non-negative',
      );
    }

    if (expectedRawLength == 0) {
      if (input.isNotEmpty) {
        throw const WalPackCodecException(
          'Unexpected non-empty LZ4 payload for empty raw length',
        );
      }
      return Uint8List(0);
    }

    final srcLen = input.length;
    if (srcLen == 0) {
      throw const WalPackCodecException('Empty LZ4 payload for non-empty raw');
    }

    final out = Uint8List(expectedRawLength);
    var ip = 0;
    var op = 0;

    while (true) {
      if (ip >= srcLen) {
        throw const WalPackCodecException('Truncated LZ4 block: missing token');
      }

      final token = input[ip++];
      var litLen = token >> 4;

      if (litLen == 15) {
        while (true) {
          if (ip >= srcLen) {
            throw const WalPackCodecException(
              'Truncated LZ4 literal length extension',
            );
          }
          final s = input[ip++];
          litLen += s;
          if (op + litLen > expectedRawLength) {
            throw const WalPackCodecException(
              'LZ4 literal length exceeds expected raw length',
            );
          }
          if (s != 255) {
            break;
          }
        }
      }

      if (litLen > expectedRawLength - op || litLen > srcLen - ip) {
        throw const WalPackCodecException(
          'LZ4 literal run exceeds input or output bounds',
        );
      }

      if (litLen > 0) {
        if (litLen <= 8) {
          for (var k = 0; k < litLen; k++) {
            out[op + k] = input[ip + k];
          }
        } else {
          out.setRange(op, op + litLen, input, ip);
        }
        ip += litLen;
        op += litLen;
      }

      // Check end of block (last sequence contains only literals).
      if (ip == srcLen) {
        if (op != expectedRawLength) {
          throw WalPackCodecException(
            'LZ4 decoded length mismatch: got $op, '
            'expected $expectedRawLength',
          );
        }
        return out;
      }

      if (ip + 2 > srcLen) {
        throw const WalPackCodecException('Truncated LZ4 match offset');
      }
      final offset = input[ip] | (input[ip + 1] << 8);
      ip += 2;

      if (offset == 0 || offset > op) {
        throw WalPackCodecException('Invalid LZ4 match offset: $offset');
      }

      var matchLen = (token & 0x0F) + _minMatch;
      if ((token & 0x0F) == 15) {
        while (true) {
          if (ip >= srcLen) {
            throw const WalPackCodecException(
              'Truncated LZ4 match length extension',
            );
          }
          final s = input[ip++];
          matchLen += s;
          if (matchLen > expectedRawLength - op) {
            throw const WalPackCodecException(
              'LZ4 match length exceeds expected raw length',
            );
          }
          if (s != 255) {
            break;
          }
        }
      }

      if (matchLen > expectedRawLength - op) {
        throw const WalPackCodecException(
          'LZ4 match copy exceeds expected raw length',
        );
      }

      if (offset >= matchLen && matchLen > 8) {
        // Non-overlapping match: native memmove/memcpy fast path.
        out.setRange(op, op + matchLen, out, op - offset);
        op += matchLen;
      } else {
        // Overlapping RLE or tiny match copy.
        var matchPos = op - offset;
        for (var k = 0; k < matchLen; k++) {
          out[op++] = out[matchPos++];
        }
      }
    }
  }

  @pragma('vm:prefer-inline')
  static int _hash4(Uint8List input, int ip) {
    final seq =
        input[ip] |
        (input[ip + 1] << 8) |
        (input[ip + 2] << 16) |
        (input[ip + 3] << 24);
    final product = _isJs
        ? ((((seq & 0xFFFF) * _hashPrime) +
                  ((((seq >>> 16) * _hashPrime) & 0xFFFF) << 16)) &
              0xFFFFFFFF)
        : ((seq * _hashPrime) & 0xFFFFFFFF);
    return (product >>> _hashShift) & (_hashSize - 1);
  }

  static int _emitLastLiterals(
    Uint8List out,
    int initialOp,
    Uint8List input,
    int anchor,
    int lastLitLen,
  ) {
    var op = initialOp;
    if (lastLitLen >= 15) {
      out[op++] = 15 << 4;
      var rem = lastLitLen - 15;
      while (rem >= 255) {
        out[op++] = 255;
        rem -= 255;
      }
      out[op++] = rem;
    } else {
      out[op++] = lastLitLen << 4;
    }

    if (lastLitLen > 0) {
      out.setRange(op, op + lastLitLen, input, anchor);
      op += lastLitLen;
    }

    return op;
  }

  static Uint8List _trimOutput(Uint8List out, int usedLength) =>
      usedLength <= (out.length * 3) ~/ 4
      ? out.sublist(0, usedLength)
      : Uint8List.sublistView(out, 0, usedLength);
}
