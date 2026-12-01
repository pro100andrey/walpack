import 'dart:collection' show UnmodifiableMapView;
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:pro_binary/pro_binary.dart';

import '../errors.dart';
import 'limits.dart';
import 'safe_uint64.dart';
import 'toc.dart';

/// Optional secondary index attributes attached to a single chunk commit.
@immutable
final class ChunkIndexData {
  /// Creates a [ChunkIndexData].
  const ChunkIndexData({
    this.intIndexes = const {},
    this.stringIndexes = const {},
  });

  /// Empty index attributes.
  static const empty = ChunkIndexData();

  /// Map of 64-bit signed integer index names to indexed values for this chunk.
  final Map<String, int> intIndexes;

  /// Map of UTF-8 string index names to indexed values for this chunk.
  final Map<String, String> stringIndexes;

  /// Returns `true` if no secondary index values are attached to this chunk.
  bool get isEmpty => intIndexes.isEmpty && stringIndexes.isEmpty;

  @override
  String toString() =>
      'ChunkIndexData(ints: ${intIndexes.length}, '
      'strings: ${stringIndexes.length})';
}

/// Decoded Base Index section loaded during container open or verification.
@immutable
final class DecodedBaseIndex {
  /// Creates a [DecodedBaseIndex].
  const DecodedBaseIndex({
    required this.intIndexes,
    required this.stringIndexes,
    required this.chunkIndexes,
  });

  /// Pre-sorted integer indexes (`indexName -> (sortedValues, matchingKeys)`).
  final Map<String, ({List<int> values, List<String> keys})> intIndexes;

  /// Pre-sorted string indexes (`indexName -> (sortedValues, matchingKeys)`).
  final Map<String, ({List<String> values, List<String> keys})> stringIndexes;

  /// Per-chunk index ownership map used to clean up stale entries on overwrite
  /// or delete.
  final Map<String, ChunkIndexData> chunkIndexes;
}

/// Sorted Base Index payload for a single compacted integer index.
typedef EncodedIntBaseIndex = ({
  String name,
  List<int> values,
  List<int> ordinals,
});

/// Sorted Base Index payload for a single compacted string index.
typedef EncodedStringBaseIndex = ({
  String name,
  List<String> values,
  List<int> ordinals,
});

/// Encodes pre-sorted [intIndexes] and [stringIndexes] using 32-bit Base TOC
/// chunk ordinals into a binary Base Index buffer.
Uint8List encodeBaseIndex({
  required List<EncodedIntBaseIndex> intIndexes,
  required List<EncodedStringBaseIndex> stringIndexes,
  BinaryWriter? writer,
}) {
  if (intIndexes.isEmpty && stringIndexes.isEmpty) {
    return Uint8List(0);
  }

  var estimatedBytes = 16;
  for (final idx in intIndexes) {
    estimatedBytes += 16 + idx.name.length + idx.values.length * 12;
  }
  for (final idx in stringIndexes) {
    estimatedBytes += 16 + idx.name.length + idx.values.length * 24;
  }

  final w = writer ?? BinaryWriter(initialBufferSize: estimatedBytes);
  final start = w.bytesWritten;

  w.writeVarUint(intIndexes.length);
  for (final idx in intIndexes) {
    final len = idx.values.length;
    w
      ..writeVarString(idx.name)
      ..writeVarUint(len);
    for (var i = 0; i < len; i++) {
      writeSafeInt64(w, idx.values[i]);
      w.writeUint32(idx.ordinals[i], .little);
    }
  }

  w.writeVarUint(stringIndexes.length);
  for (final idx in stringIndexes) {
    final len = idx.values.length;
    w
      ..writeVarString(idx.name)
      ..writeVarUint(len);
    for (var i = 0; i < len; i++) {
      w
        ..writeVarString(idx.values[i])
        ..writeUint32(idx.ordinals[i], .little);
    }
  }

  final total = w.bytesWritten - start;
  final out = Uint8List(total)..setRange(0, total, w.toBytes(), start);
  if (writer == null) {
    w.reset();
  }
  return out;
}

/// Decodes and validates a CRC-verified Base Index section against
/// [tocEntries].
DecodedBaseIndex decodeBaseIndex(
  Uint8List bytes, {
  required List<ChunkMeta> tocEntries,
  WalPackLimits limits = const WalPackLimits.standard(),
}) {
  if (bytes.isEmpty) {
    return const DecodedBaseIndex(
      intIndexes: {},
      stringIndexes: {},
      chunkIndexes: {},
    );
  }
  if (bytes.length > limits.maxBaseIndexBytes) {
    throw WalPackCorruptException(
      'Base Index length (${bytes.length}) exceeds maxBaseIndexBytes '
      '(${limits.maxBaseIndexBytes})',
    );
  }

  final r = BinaryReader(bytes);
  final tocCount = tocEntries.length;
  final intIndexes = <String, ({List<int> values, List<String> keys})>{};
  final stringIndexes = <String, ({List<String> values, List<String> keys})>{};
  final chunkInts = List<Map<String, int>?>.filled(tocCount, null);
  final chunkStrings = List<Map<String, String>?>.filled(tocCount, null);

  try {
    final intCount = r.readVarUint();
    if (intCount < 0 || intCount > limits.maxEntryCount) {
      throw WalPackCorruptException('Invalid Base Index intCount: $intCount');
    }

    for (var idxPos = 0; idxPos < intCount; idxPos++) {
      final name = readBoundedVarString(r, limits.maxKeyLength);
      if (intIndexes.containsKey(name)) {
        throw WalPackCorruptException(
          'Duplicate integer index "$name" in Base Index',
        );
      }
      final count = r.readVarUint();
      if (count < 0 || count > limits.maxEntryCount) {
        throw WalPackCorruptException(
          'Index "$name" entryCount ($count) exceeds maxEntryCount '
          '(${limits.maxEntryCount})',
        );
      }
      final values = <int>[];
      final keys = <String>[];
      int? prevVal;
      String? prevKey;
      for (var i = 0; i < count; i++) {
        final val = readSafeInt64(r);
        final ord = r.readUint32(.little);
        if (ord >= tocCount) {
          throw WalPackCorruptException(
            'Index "$name" ordinal ($ord) exceeds TOC count ($tocCount)',
          );
        }
        final key = tocEntries[ord].key;
        if (prevVal != null) {
          if (val < prevVal ||
              (val == prevVal && key.compareTo(prevKey!) <= 0)) {
            throw WalPackCorruptException(
              'Index "$name" is not sorted at position $i',
            );
          }
        }
        prevVal = val;
        prevKey = key;
        values.add(val);
        keys.add(key);
        final perChunk = chunkInts[ord] ??= <String, int>{};
        if (perChunk.containsKey(name)) {
          throw WalPackCorruptException(
            'Duplicate chunk ordinal $ord in index "$name"',
          );
        }
        perChunk[name] = val;
      }
      intIndexes[name] = (values: values, keys: keys);
    }

    final strCount = r.readVarUint();
    if (strCount < 0 || strCount > limits.maxEntryCount) {
      throw WalPackCorruptException(
        'Invalid Base Index stringCount: $strCount',
      );
    }

    for (var idxPos = 0; idxPos < strCount; idxPos++) {
      final name = readBoundedVarString(r, limits.maxKeyLength);
      if (stringIndexes.containsKey(name)) {
        throw WalPackCorruptException(
          'Duplicate string index "$name" in Base Index',
        );
      }
      final count = r.readVarUint();
      if (count < 0 || count > limits.maxEntryCount) {
        throw WalPackCorruptException(
          'Index "$name" entryCount ($count) exceeds maxEntryCount '
          '(${limits.maxEntryCount})',
        );
      }
      final values = <String>[];
      final keys = <String>[];
      String? prevVal;
      String? prevKey;
      for (var i = 0; i < count; i++) {
        final val = readBoundedVarString(
          r,
          limits.maxKeyLength,
          allowEmpty: true,
        );
        final ord = r.readUint32(.little);
        if (ord >= tocCount) {
          throw WalPackCorruptException(
            'Index "$name" ordinal ($ord) exceeds TOC count ($tocCount)',
          );
        }
        final key = tocEntries[ord].key;
        if (prevVal != null) {
          final cmp = val.compareTo(prevVal);
          if (cmp < 0 || (cmp == 0 && key.compareTo(prevKey!) <= 0)) {
            throw WalPackCorruptException(
              'String index "$name" is not sorted at position $i',
            );
          }
        }
        prevVal = val;
        prevKey = key;
        values.add(val);
        keys.add(key);
        final perChunk = chunkStrings[ord] ??= <String, String>{};
        if (perChunk.containsKey(name)) {
          throw WalPackCorruptException(
            'Duplicate chunk ordinal $ord in string index "$name"',
          );
        }
        perChunk[name] = val;
      }
      stringIndexes[name] = (values: values, keys: keys);
    }

    if (r.availableBytes != 0) {
      throw WalPackCorruptException(
        'Unexpected trailing ${r.availableBytes} bytes in Base Index',
      );
    }
  } on WalPackCorruptException {
    rethrow;
  } on FormatException catch (error) {
    throw WalPackCorruptException('Malformed UTF-8 in Base Index', error);
  } on Object catch (error) {
    throw WalPackCorruptException('Truncated or malformed Base Index', error);
  }

  final chunkIndexes = <String, ChunkIndexData>{};
  for (var ord = 0; ord < tocCount; ord++) {
    final ints = chunkInts[ord];
    final strs = chunkStrings[ord];
    if (ints == null && strs == null) {
      continue;
    }
    chunkIndexes[tocEntries[ord].key] = ChunkIndexData(
      intIndexes: ints == null
          ? const {}
          : UnmodifiableMapView<String, int>(ints),
      stringIndexes: strs == null
          ? const {}
          : UnmodifiableMapView<String, String>(strs),
    );
  }

  return DecodedBaseIndex(
    intIndexes: intIndexes,
    stringIndexes: stringIndexes,
    chunkIndexes: chunkIndexes,
  );
}
