import 'dart:typed_data';

import '../errors.dart';
import 'chunk_codec.dart';

const bool _isJs = identical(0, 0.0);

const _minMatch = 4;
const _lastLiterals = 5;
const _mfLimit = 12;
const _hashLog = 12;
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
/// Performance features:
/// - L1-cache-resident 16 KiB hash table (`Int32List(4096)`) with monotonic
///   base offsets to eliminate per-call hash-table zeroing.
/// - 32-bit word hashing and 64-bit native match comparison / copy loops
///   (with safe 32-bit fallbacks on JS).
/// - Fast-loop LZ4 block decoder with safe bounds-checked tail handling.
final class Lz4BlockCodec implements ChunkCodec {
  /// Creates a stateful [Lz4BlockCodec] instance.
  ///
  /// Each instance maintains a 16 KiB reusable hash table for zero-clear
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

    final srcBd = ByteData.sublistView(input);
    final base = _baseOffset;
    final table = _hashTable;
    final limit = len - _mfLimit;
    final matchLimit = len - _lastLiterals;

    var anchor = 0;
    var ip = 0;
    var op = 0;

    table[_hashU32(srcBd.getUint32(0, .little))] = base;
    ip = 1;
    var forwardH = _hashU32(srcBd.getUint32(ip, .little));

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
        nextH = _hashU32(srcBd.getUint32(nextIp, .little));

        final stored = table[h];
        table[h] = base + ip;
        matchIdx = stored - base;
        if (matchIdx >= 0 &&
            ip - matchIdx <= _maxDistance &&
            srcBd.getUint32(matchIdx, .little) ==
                srcBd.getUint32(ip, .little)) {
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

        // Extend match forward (8-byte steps on native, 4-byte steps on JS).
        ip += _minMatch;
        matchIdx += _minMatch;
        final matchStart = ip;
        if (_isJs) {
          while (ip + 4 <= matchLimit &&
              srcBd.getUint32(ip, .little) ==
                  srcBd.getUint32(matchIdx, .little)) {
            ip += 4;
            matchIdx += 4;
          }
        } else {
          while (ip + 8 <= matchLimit &&
              srcBd.getUint64(ip, .little) ==
                  srcBd.getUint64(matchIdx, .little)) {
            ip += 8;
            matchIdx += 8;
          }
        }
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

        table[_hashU32(srcBd.getUint32(ip - 2, .little))] = base + ip - 2;

        // Check immediate next match at current anchor.
        final hNow = _hashU32(srcBd.getUint32(ip, .little));
        final storedNow = table[hNow];
        table[hNow] = base + ip;
        final cand = storedNow - base;
        if (cand >= 0 &&
            ip - cand <= _maxDistance &&
            srcBd.getUint32(cand, .little) == srcBd.getUint32(ip, .little)) {
          matchIdx = cand;
          continue;
        }

        ip++;
        forwardH = _hashU32(srcBd.getUint32(ip, .little));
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
      // Reference LZ4 encoders emit a single 0x00 token for empty input.
      if (input.length == 1 && input[0] == 0) {
        return Uint8List(0);
      }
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
    if (expectedRawLength > srcLen * 255) {
      throw WalPackCodecException(
        'LZ4 expectedRawLength ($expectedRawLength) exceeds maximum valid '
        'expansion for $srcLen compressed bytes',
      );
    }

    final out = Uint8List(expectedRawLength);
    final hasFastViews = !_isJs && srcLen >= 32 && expectedRawLength >= 48;
    final srcBd = hasFastViews ? ByteData.sublistView(input) : null;
    final dstBd = hasFastViews ? ByteData.sublistView(out) : null;
    final fastSrcLimit = srcLen - 18;
    final fastDstLimit = expectedRawLength - 40;

    var ip = 0;
    var op = 0;

    // Outer loop allows re-entering the 64-bit fast-loop after occasional
    // extended literal/match sequences in large blocks.
    while (true) {
      if (srcBd != null && dstBd != null) {
        while (ip <= fastSrcLimit && op <= fastDstLimit) {
          final token = input[ip++];
          final litLen = token >> 4;
          final matchLow = token & 0x0F;

          if (litLen < 15 && matchLow < 15) {
            dstBd.setUint64(op, srcBd.getUint64(ip, .little), .little);
            if (litLen > 8) {
              dstBd.setUint64(
                op + 8,
                srcBd.getUint64(ip + 8, .little),
                .little,
              );
            }
            ip += litLen;
            op += litLen;

            final offset = srcBd.getUint16(ip, .little);
            ip += 2;
            if (offset == 0 || offset > op) {
              throw WalPackCodecException('Invalid LZ4 match offset: $offset');
            }

            final matchLen = matchLow + _minMatch;
            if (offset >= 8) {
              var matchPos = op - offset;
              var dstPos = op;
              dstBd.setUint64(
                dstPos,
                dstBd.getUint64(matchPos, .little),
                .little,
              );
              if (matchLen > 8) {
                dstPos += 8;
                matchPos += 8;
                dstBd.setUint64(
                  dstPos,
                  dstBd.getUint64(matchPos, .little),
                  .little,
                );
                if (matchLen > 16) {
                  dstPos += 8;
                  matchPos += 8;
                  dstBd.setUint64(
                    dstPos,
                    dstBd.getUint64(matchPos, .little),
                    .little,
                  );
                }
              }
              op += matchLen;
            } else if (offset == 1) {
              out.fillRange(op, op + matchLen, out[op - 1]);
              op += matchLen;
            } else {
              var matchPos = op - offset;
              for (var k = 0; k < matchLen; k++) {
                out[op++] = out[matchPos++];
              }
            }
            continue;
          }

          // Rewind token for one bounds-checked generic sequence below.
          ip--;
          break;
        }
      }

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

      if (offset == 1) {
        out.fillRange(op, op + matchLen, out[op - 1]);
        op += matchLen;
      } else if (offset >= matchLen && matchLen > 8) {
        out.setRange(op, op + matchLen, out, op - offset);
        op += matchLen;
      } else if (matchLen >= 32 && offset >= 2) {
        final startOp = op;
        var copied = offset;
        if (offset >= 16) {
          out.setRange(startOp, startOp + offset, out, startOp - offset);
        } else {
          final src = startOp - offset;
          for (var k = 0; k < offset; k++) {
            out[startOp + k] = out[src + k];
          }
          while (copied < 16) {
            for (var k = 0; k < copied; k++) {
              out[startOp + copied + k] = out[startOp + k];
            }
            copied <<= 1;
          }
        }
        while (copied < matchLen) {
          final remaining = matchLen - copied;
          final chunk = copied < remaining ? copied : remaining;
          out.setRange(
            startOp + copied,
            startOp + copied + chunk,
            out,
            startOp,
          );
          copied += chunk;
        }
        op = startOp + matchLen;
      } else {
        var matchPos = op - offset;
        for (var k = 0; k < matchLen; k++) {
          out[op++] = out[matchPos++];
        }
      }
    }
  }

  @pragma('vm:prefer-inline')
  static int _hashU32(int seq) {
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
