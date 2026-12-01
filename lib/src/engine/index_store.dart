import '../format/secondary_index.dart';

const _mergeThreshold = 256;

/// Mutation-path merge trigger: grows with the base so bulk inserts cost
/// amortized O(1) per key instead of O(N / 256). Queries still merge once the
/// overlay exceeds [_mergeThreshold], so read cost stays bounded.
int _putThreshold(int baseLen) {
  final scaled = baseLen >> 2;
  return scaled > _mergeThreshold ? scaled : _mergeThreshold;
}

/// Returns the smallest index `i` in `0..list.length` such that `list[i]` is
/// not less than [target] under [compare].
int _lowerBound<T>(List<T> list, T target, int Function(T a, T b) compare) {
  var low = 0;
  var high = list.length;
  while (low < high) {
    final mid = (low + high) >>> 1;
    if (compare(list[mid], target) < 0) {
      low = mid + 1;
    } else {
      high = mid;
    }
  }
  return low;
}

/// Returns the first index `i` in `0..list.length` such that
/// `compare(list[i], target) > 0`.
int _upperBound<T>(List<T> list, T target, int Function(T a, T b) compare) {
  var low = 0;
  var high = list.length;
  while (low < high) {
    final mid = (low + high) >>> 1;
    if (compare(list[mid], target) <= 0) {
      low = mid + 1;
    } else {
      high = mid;
    }
  }
  return low;
}

int _compareInts(int a, int b) => a.compareTo(b);
int _compareStrings(String a, String b) => a.compareTo(b);

/// Ordered primary-key index supporting O(log N + K) prefix and range lookups
/// via binary search on compacted keys plus a small pending overlay for live
/// WAL mutations.
final class SortedKeyIndex {
  SortedKeyIndex._(this._baseKeys);

  /// Creates an empty [SortedKeyIndex].
  factory SortedKeyIndex.empty() => SortedKeyIndex._(const []);

  /// Creates a [SortedKeyIndex] from snapshot [keys], reusing the list directly
  /// without sorting when already in strict ascending lexicographic order.
  factory SortedKeyIndex.fromSnapshotKeys(List<String> keys) {
    if (keys.isEmpty) {
      return SortedKeyIndex.empty();
    }
    var sorted = true;
    for (var i = 1; i < keys.length; i++) {
      if (keys[i - 1].compareTo(keys[i]) >= 0) {
        sorted = false;
        break;
      }
    }
    if (sorted) {
      return SortedKeyIndex._(keys);
    }
    final copy = List<String>.of(keys)..sort();
    return SortedKeyIndex._(copy);
  }

  List<String> _baseKeys;
  final Set<String> _pendingAdded = {};
  final Set<String> _deletedKeys = {};

  int _indexInBase(String key) {
    final idx = _lowerBound(_baseKeys, key, _compareStrings);
    if (idx < _baseKeys.length && _baseKeys[idx] == key) {
      return idx;
    }
    return -1;
  }

  /// Inserts or un-deletes [key].
  void add(String key) {
    if (_indexInBase(key) >= 0) {
      _deletedKeys.remove(key);
      _pendingAdded.remove(key);
      return;
    }
    _deletedKeys.remove(key);
    _pendingAdded.add(key);
    if (_pendingAdded.length + _deletedKeys.length >=
        _putThreshold(_baseKeys.length)) {
      _compactPending();
    }
  }

  /// Marks [key] removed.
  void remove(String key) {
    _pendingAdded.remove(key);
    if (_indexInBase(key) >= 0) {
      _deletedKeys.add(key);
      if (_pendingAdded.length + _deletedKeys.length >=
          _putThreshold(_baseKeys.length)) {
        _compactPending();
      }
    }
  }

  void _compactPending() {
    if (_pendingAdded.isEmpty && _deletedKeys.isEmpty) {
      return;
    }
    final sortedPending = _pendingAdded.toList()..sort();
    final merged = <String>[];
    var i = 0;
    var j = 0;
    final baseLen = _baseKeys.length;
    final pendLen = sortedPending.length;

    while (i < baseLen && j < pendLen) {
      final b = _baseKeys[i];
      if (_deletedKeys.contains(b)) {
        i++;
        continue;
      }
      final p = sortedPending[j];
      final cmp = b.compareTo(p);
      if (cmp < 0) {
        merged.add(b);
        i++;
      } else if (cmp > 0) {
        merged.add(p);
        j++;
      } else {
        merged.add(b);
        i++;
        j++;
      }
    }
    while (i < baseLen) {
      final b = _baseKeys[i++];
      if (!_deletedKeys.contains(b)) {
        merged.add(b);
      }
    }
    while (j < pendLen) {
      merged.add(sortedPending[j++]);
    }

    _baseKeys = merged;
    _pendingAdded.clear();
    _deletedKeys.clear();
  }

  /// Returns all live keys starting with [prefix] in sorted order.
  List<String> keysWithPrefix(String prefix, {int? limit}) {
    if (prefix.isEmpty) {
      return keysInRange(limit: limit);
    }
    final end = prefixUpperBound(prefix);
    return keysInRange(
      start: prefix,
      end: end,
      limit: limit,
    );
  }

  /// Returns all live keys within `[start, end)` (configurable inclusiveness)
  /// in sorted order.
  List<String> keysInRange({
    String? start,
    String? end,
    bool includeStart = true,
    bool includeEnd = false,
    int? limit,
  }) {
    if (limit != null && limit <= 0) {
      return const [];
    }
    if (_pendingAdded.length + _deletedKeys.length >= _mergeThreshold) {
      _compactPending();
    }

    var baseStart = 0;
    if (start != null) {
      baseStart = includeStart
          ? _lowerBound(_baseKeys, start, _compareStrings)
          : _upperBound(_baseKeys, start, _compareStrings);
    }
    var baseEnd = _baseKeys.length;
    if (end != null) {
      baseEnd = includeEnd
          ? _upperBound(_baseKeys, end, _compareStrings)
          : _lowerBound(_baseKeys, end, _compareStrings);
    }
    if (baseEnd < baseStart) {
      baseEnd = baseStart;
    }

    if (_pendingAdded.isEmpty && _deletedKeys.isEmpty) {
      var count = baseEnd - baseStart;
      if (count <= 0) {
        return const [];
      }
      if (limit != null && count > limit) {
        count = limit;
      }
      return List<String>.unmodifiable(
        _baseKeys.sublist(baseStart, baseStart + count),
      );
    }

    final pendingMatches = <String>[];
    for (final k in _pendingAdded) {
      if (start != null) {
        final c = k.compareTo(start);
        if (includeStart ? c < 0 : c <= 0) {
          continue;
        }
      }
      if (end != null) {
        final c = k.compareTo(end);
        if (includeEnd ? c > 0 : c >= 0) {
          continue;
        }
      }
      pendingMatches.add(k);
    }
    pendingMatches.sort();

    final result = <String>[];
    var i = baseStart;
    var j = 0;
    final pendLen = pendingMatches.length;

    while (i < baseEnd && j < pendLen) {
      final b = _baseKeys[i];
      if (_deletedKeys.contains(b)) {
        i++;
        continue;
      }
      final p = pendingMatches[j];
      final cmp = b.compareTo(p);
      if (cmp <= 0) {
        result.add(b);
        i++;
        if (cmp == 0) {
          j++;
        }
      } else {
        result.add(p);
        j++;
      }
      if (limit != null && result.length >= limit) {
        return List<String>.unmodifiable(result);
      }
    }
    while (i < baseEnd) {
      final b = _baseKeys[i++];
      if (_deletedKeys.contains(b)) {
        continue;
      }
      result.add(b);
      if (limit != null && result.length >= limit) {
        return List<String>.unmodifiable(result);
      }
    }
    while (j < pendLen) {
      result.add(pendingMatches[j++]);
      if (limit != null && result.length >= limit) {
        break;
      }
    }
    return List<String>.unmodifiable(result);
  }
}

sealed class _SortedFieldIndex<V> {
  _SortedFieldIndex({
    required List<V> baseValues,
    required List<String> baseKeys,
  }) : _baseValues = baseValues,
       _baseKeys = baseKeys;

  List<V> _baseValues;
  List<String> _baseKeys;

  final Set<String> _deletedKeys = {};
  final Map<String, V> _pendingByKey = {};

  int _compare(V a, V b);

  void put(String key, V value) {
    if (_baseKeys.isNotEmpty) {
      _deletedKeys.add(key);
    }
    _pendingByKey[key] = value;
    if (_pendingByKey.length + _deletedKeys.length >=
        _putThreshold(_baseKeys.length)) {
      _compactPending();
    }
  }

  void remove(String key) {
    _pendingByKey.remove(key);
    if (_baseKeys.isNotEmpty) {
      _deletedKeys.add(key);
      if (_pendingByKey.length + _deletedKeys.length >=
          _putThreshold(_baseKeys.length)) {
        _compactPending();
      }
    }
  }

  int _comparePair(V v1, String k1, V v2, String k2) {
    final c = _compare(v1, v2);
    if (c != 0) {
      return c;
    }
    return k1.compareTo(k2);
  }

  void _compactPending() {
    if (_pendingByKey.isEmpty && _deletedKeys.isEmpty) {
      return;
    }
    final pendEntries = _pendingByKey.entries.toList()
      ..sort((a, b) => _comparePair(a.value, a.key, b.value, b.key));

    final mergedVals = <V>[];
    final mergedKeys = <String>[];
    var i = 0;
    var j = 0;
    final baseLen = _baseKeys.length;
    final pendLen = pendEntries.length;

    while (i < baseLen && j < pendLen) {
      final bk = _baseKeys[i];
      if (_deletedKeys.contains(bk)) {
        i++;
        continue;
      }
      final bv = _baseValues[i];
      final pe = pendEntries[j];
      if (_comparePair(bv, bk, pe.value, pe.key) <= 0) {
        mergedVals.add(bv);
        mergedKeys.add(bk);
        i++;
      } else {
        mergedVals.add(pe.value);
        mergedKeys.add(pe.key);
        j++;
      }
    }
    while (i < baseLen) {
      final bk = _baseKeys[i];
      if (!_deletedKeys.contains(bk)) {
        mergedVals.add(_baseValues[i]);
        mergedKeys.add(bk);
      }
      i++;
    }
    while (j < pendLen) {
      final pe = pendEntries[j++];
      mergedVals.add(pe.value);
      mergedKeys.add(pe.key);
    }

    _baseValues = mergedVals;
    _baseKeys = mergedKeys;
    _deletedKeys.clear();
    _pendingByKey.clear();
  }

  List<String> query({
    V? min,
    V? max,
    bool includeMin = true,
    bool includeMax = true,
    int? limit,
  }) {
    if (limit != null && limit <= 0) {
      return const [];
    }
    if (_pendingByKey.length + _deletedKeys.length >= _mergeThreshold) {
      _compactPending();
    }

    var start = 0;
    if (min != null) {
      start = includeMin
          ? _lowerBound(_baseValues, min, _compare)
          : _upperBound(_baseValues, min, _compare);
    }
    var end = _baseValues.length;
    if (max != null) {
      end = includeMax
          ? _upperBound(_baseValues, max, _compare)
          : _lowerBound(_baseValues, max, _compare);
    }
    if (end < start) {
      end = start;
    }

    if (_pendingByKey.isEmpty && _deletedKeys.isEmpty) {
      var count = end - start;
      if (count <= 0) {
        return const [];
      }
      if (limit != null && count > limit) {
        count = limit;
      }
      return List<String>.unmodifiable(_baseKeys.sublist(start, start + count));
    }

    final pendingMatches = <MapEntry<String, V>>[];
    for (final entry in _pendingByKey.entries) {
      final v = entry.value;
      if (min != null) {
        final c = _compare(v, min);
        if (includeMin ? c < 0 : c <= 0) {
          continue;
        }
      }
      if (max != null) {
        final c = _compare(v, max);
        if (includeMax ? c > 0 : c >= 0) {
          continue;
        }
      }
      pendingMatches.add(entry);
    }
    pendingMatches.sort((a, b) => _comparePair(a.value, a.key, b.value, b.key));

    final result = <String>[];
    var i = start;
    var j = 0;
    final pendLen = pendingMatches.length;

    while (i < end && j < pendLen) {
      final bk = _baseKeys[i];
      if (_deletedKeys.contains(bk)) {
        i++;
        continue;
      }
      final bv = _baseValues[i];
      final pe = pendingMatches[j];
      if (_comparePair(bv, bk, pe.value, pe.key) <= 0) {
        result.add(bk);
        i++;
      } else {
        result.add(pe.key);
        j++;
      }
      if (limit != null && result.length >= limit) {
        return List<String>.unmodifiable(result);
      }
    }
    while (i < end) {
      final bk = _baseKeys[i++];
      if (_deletedKeys.contains(bk)) {
        continue;
      }
      result.add(bk);
      if (limit != null && result.length >= limit) {
        return List<String>.unmodifiable(result);
      }
    }
    while (j < pendLen) {
      result.add(pendingMatches[j++].key);
      if (limit != null && result.length >= limit) {
        break;
      }
    }
    return List<String>.unmodifiable(result);
  }

  /// Creates an independent shallow copy for transactional compaction rebuilds.
  _SortedFieldIndex<V> clone();

  ({List<V> values, List<int> ordinals}) exportForOrdinals(
    Map<String, int> keyToOrdinal,
  ) {
    _compactPending();
    final values = <V>[];
    final ordinals = <int>[];
    for (var i = 0; i < _baseKeys.length; i++) {
      final ord = keyToOrdinal[_baseKeys[i]];
      if (ord != null) {
        values.add(_baseValues[i]);
        ordinals.add(ord);
      }
    }
    return (values: values, ordinals: ordinals);
  }
}

final class _SortedIntIndex extends _SortedFieldIndex<int> {
  _SortedIntIndex({required super.baseValues, required super.baseKeys});

  @override
  int _compare(int a, int b) => _compareInts(a, b);

  @override
  _SortedIntIndex clone() {
    _compactPending();
    return _SortedIntIndex(
      baseValues: List<int>.of(_baseValues),
      baseKeys: List<String>.of(_baseKeys),
    );
  }
}

final class _SortedStringIndex extends _SortedFieldIndex<String> {
  _SortedStringIndex({required super.baseValues, required super.baseKeys});

  @override
  int _compare(String a, String b) => _compareStrings(a, b);

  @override
  _SortedStringIndex clone() {
    _compactPending();
    return _SortedStringIndex(
      baseValues: List<String>.of(_baseValues),
      baseKeys: List<String>.of(_baseKeys),
    );
  }
}

/// Manages all secondary integer and string indexes in memory, keeping them
/// synchronized with WAL frames and compacted snapshots.
final class SecondaryIndexStore {
  SecondaryIndexStore._({
    required Map<String, _SortedIntIndex> intIndexes,
    required Map<String, _SortedStringIndex> stringIndexes,
    required Map<String, int> intCounts,
    required Map<String, int> stringCounts,
    required Map<String, ChunkIndexData> chunkIndexes,
  }) : _intIndexes = intIndexes,
       _stringIndexes = stringIndexes,
       _intCounts = intCounts,
       _stringCounts = stringCounts,
       _chunkIndexes = chunkIndexes;

  /// Creates an empty [SecondaryIndexStore].
  factory SecondaryIndexStore.empty() => SecondaryIndexStore._(
    intIndexes: {},
    stringIndexes: {},
    intCounts: {},
    stringCounts: {},
    chunkIndexes: {},
  );

  /// Initializes a [SecondaryIndexStore] from a decoded [DecodedBaseIndex]
  /// without re-sorting base index arrays.
  factory SecondaryIndexStore.fromBaseIndex(DecodedBaseIndex base) {
    final ints = <String, _SortedIntIndex>{};
    final intCounts = <String, int>{};
    for (final entry in base.intIndexes.entries) {
      if (entry.value.keys.isEmpty) {
        continue;
      }
      ints[entry.key] = _SortedIntIndex(
        baseValues: List<int>.of(entry.value.values),
        baseKeys: List<String>.of(entry.value.keys),
      );
      intCounts[entry.key] = entry.value.keys.length;
    }
    final strs = <String, _SortedStringIndex>{};
    final stringCounts = <String, int>{};
    for (final entry in base.stringIndexes.entries) {
      if (entry.value.keys.isEmpty) {
        continue;
      }
      strs[entry.key] = _SortedStringIndex(
        baseValues: List<String>.of(entry.value.values),
        baseKeys: List<String>.of(entry.value.keys),
      );
      stringCounts[entry.key] = entry.value.keys.length;
    }
    return SecondaryIndexStore._(
      intIndexes: ints,
      stringIndexes: strs,
      intCounts: intCounts,
      stringCounts: stringCounts,
      chunkIndexes: Map<String, ChunkIndexData>.of(base.chunkIndexes),
    );
  }

  final Map<String, _SortedIntIndex> _intIndexes;
  final Map<String, _SortedStringIndex> _stringIndexes;
  final Map<String, int> _intCounts;
  final Map<String, int> _stringCounts;
  final Map<String, ChunkIndexData> _chunkIndexes;

  /// Returns `true` if no secondary indexes currently hold any entries.
  bool get isEmpty => _chunkIndexes.isEmpty;

  /// Creates an independent copy safe for speculative mutation during
  /// compaction.
  SecondaryIndexStore clone() => SecondaryIndexStore._(
    intIndexes: {
      for (final entry in _intIndexes.entries) entry.key: entry.value.clone(),
    },
    stringIndexes: {
      for (final entry in _stringIndexes.entries)
        entry.key: entry.value.clone(),
    },
    intCounts: Map<String, int>.of(_intCounts),
    stringCounts: Map<String, int>.of(_stringCounts),
    chunkIndexes: Map<String, ChunkIndexData>.of(_chunkIndexes),
  );

  /// All registered integer index names.
  Iterable<String> get intIndexNames => _intIndexes.keys;

  /// All registered string index names.
  Iterable<String> get stringIndexNames => _stringIndexes.keys;

  /// Returns the current secondary index data owned by [key], or
  /// [ChunkIndexData.empty] if unindexed.
  ChunkIndexData indexForChunk(String key) =>
      _chunkIndexes[key] ?? ChunkIndexData.empty;

  /// Updates indexes for chunk [key] after a `putChunk` commit/replay.
  void applyChunkPut(String key, ChunkIndexData next) {
    final prev = _chunkIndexes[key];
    if (prev != null) {
      _removeDiff(key, prev, next);
    }
    if (next.isEmpty) {
      _chunkIndexes.remove(key);
      return;
    }

    for (final entry in next.intIndexes.entries) {
      final hadKey = prev != null && prev.intIndexes.containsKey(entry.key);
      if (hadKey && prev.intIndexes[entry.key] == entry.value) {
        continue;
      }
      _intIndexes
          .putIfAbsent(
            entry.key,
            () => _SortedIntIndex(baseValues: const [], baseKeys: const []),
          )
          .put(key, entry.value);
      if (!hadKey) {
        _intCounts[entry.key] = (_intCounts[entry.key] ?? 0) + 1;
      }
    }
    for (final entry in next.stringIndexes.entries) {
      final hadKey = prev != null && prev.stringIndexes.containsKey(entry.key);
      if (hadKey && prev.stringIndexes[entry.key] == entry.value) {
        continue;
      }
      _stringIndexes
          .putIfAbsent(
            entry.key,
            () => _SortedStringIndex(baseValues: const [], baseKeys: const []),
          )
          .put(key, entry.value);
      if (!hadKey) {
        _stringCounts[entry.key] = (_stringCounts[entry.key] ?? 0) + 1;
      }
    }
    _chunkIndexes[key] = next;
  }

  /// Removes any secondary index entries owned by deleted chunk [key].
  void applyChunkDelete(String key) {
    final prev = _chunkIndexes.remove(key);
    if (prev == null) {
      return;
    }
    for (final name in prev.intIndexes.keys) {
      _removeIntKey(name, key);
    }
    for (final name in prev.stringIndexes.keys) {
      _removeStringKey(name, key);
    }
  }

  void _removeDiff(String key, ChunkIndexData prev, ChunkIndexData next) {
    for (final name in prev.intIndexes.keys) {
      if (!next.intIndexes.containsKey(name)) {
        _removeIntKey(name, key);
      }
    }
    for (final name in prev.stringIndexes.keys) {
      if (!next.stringIndexes.containsKey(name)) {
        _removeStringKey(name, key);
      }
    }
  }

  void _removeIntKey(String name, String key) {
    final idx = _intIndexes[name];
    if (idx == null) {
      return;
    }
    idx.remove(key);
    final nextCount = (_intCounts[name] ?? 1) - 1;
    if (nextCount <= 0) {
      _intCounts.remove(name);
      _intIndexes.remove(name);
    } else {
      _intCounts[name] = nextCount;
    }
  }

  void _removeStringKey(String name, String key) {
    final idx = _stringIndexes[name];
    if (idx == null) {
      return;
    }
    idx.remove(key);
    final nextCount = (_stringCounts[name] ?? 1) - 1;
    if (nextCount <= 0) {
      _stringCounts.remove(name);
      _stringIndexes.remove(name);
    } else {
      _stringCounts[name] = nextCount;
    }
  }

  /// Queries keys matching integer index [name] within optional bounds.
  List<String> queryInt(
    String name, {
    int? min,
    int? max,
    bool includeMin = true,
    bool includeMax = true,
    int? limit,
  }) {
    final idx = _intIndexes[name];
    if (idx == null) {
      return const [];
    }
    return idx.query(
      min: min,
      max: max,
      includeMin: includeMin,
      includeMax: includeMax,
      limit: limit,
    );
  }

  /// Queries keys matching string index [name] by [prefix] or optional range.
  List<String> queryString(
    String name, {
    String? prefix,
    String? min,
    String? max,
    bool includeMin = true,
    bool includeMax = true,
    int? limit,
  }) {
    final idx = _stringIndexes[name];
    if (idx == null) {
      return const [];
    }
    if (prefix != null) {
      if (min != null || max != null) {
        throw ArgumentError(
          'Cannot combine prefix with min/max bounds in queryStringIndex',
        );
      }
      if (prefix.isEmpty) {
        return idx.query(limit: limit);
      }
      return idx.query(
        min: prefix,
        max: prefixUpperBound(prefix),
        includeMin: true,
        includeMax: false,
        limit: limit,
      );
    }
    return idx.query(
      min: min,
      max: max,
      includeMin: includeMin,
      includeMax: includeMax,
      limit: limit,
    );
  }

  /// Exports compacted sorted `(value, ordinal)` index tables for Base Index
  /// serialization during compaction.
  ({
    List<EncodedIntBaseIndex> intIndexes,
    List<EncodedStringBaseIndex> stringIndexes,
  })
  exportForCompaction(Map<String, int> keyToOrdinal) {
    final intOut = <EncodedIntBaseIndex>[];
    final sortedIntNames = _intIndexes.keys.toList()..sort();
    for (final name in sortedIntNames) {
      final exported = _intIndexes[name]!.exportForOrdinals(keyToOrdinal);
      if (exported.values.isNotEmpty) {
        intOut.add((
          name: name,
          values: exported.values,
          ordinals: exported.ordinals,
        ));
      }
    }

    final strOut = <EncodedStringBaseIndex>[];
    final sortedStrNames = _stringIndexes.keys.toList()..sort();
    for (final name in sortedStrNames) {
      final exported = _stringIndexes[name]!.exportForOrdinals(keyToOrdinal);
      if (exported.values.isNotEmpty) {
        strOut.add((
          name: name,
          values: exported.values,
          ordinals: exported.ordinals,
        ));
      }
    }

    return (intIndexes: intOut, stringIndexes: strOut);
  }
}

/// Smallest string greater than every string starting with [prefix], or
/// `null` if no such bound exists (prefix of only `U+FFFF` code units).
String? prefixUpperBound(String prefix) {
  final units = prefix.codeUnits.toList();
  for (var i = units.length - 1; i >= 0; i--) {
    if (units[i] < 0xFFFF) {
      units[i] = units[i] + 1;
      return String.fromCharCodes(units.sublist(0, i + 1));
    }
  }
  return null;
}
