import '../format/secondary_index.dart';

const _pendingThreshold = 256;
const _minBaseMergeThreshold = 2048;

/// Base-tier compaction trigger: scales with the base array so neither bulk
/// writes nor interleaved write+query workloads incur O(N) base rebuilds every
/// 256 mutations.
int _baseMergeThreshold(int baseLen) {
  final scaled = baseLen >> 2;
  return scaled > _minBaseMergeThreshold ? scaled : _minBaseMergeThreshold;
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
  List<String> _deltaKeys = const [];
  final Set<String> _pendingAdded = {};
  final Set<String> _deletedKeys = {};
  List<String>? _sortedPendingCache;

  int _indexInSorted(List<String> list, String key) {
    final idx = _lowerBound(list, key, _compareStrings);
    if (idx < list.length && list[idx] == key) {
      return idx;
    }
    return -1;
  }

  /// Inserts or un-deletes [key].
  void add(String key) {
    _deletedKeys.remove(key);
    if (_indexInSorted(_baseKeys, key) >= 0 ||
        _indexInSorted(_deltaKeys, key) >= 0) {
      if (_pendingAdded.remove(key)) {
        _sortedPendingCache = null;
      }
      return;
    }
    if (_pendingAdded.add(key)) {
      _sortedPendingCache = null;
    }
    if (_pendingAdded.length >= _pendingThreshold) {
      _flushPendingToDelta();
    }
  }

  /// Marks [key] removed.
  void remove(String key) {
    if (_pendingAdded.remove(key)) {
      _sortedPendingCache = null;
    }
    if (_indexInSorted(_baseKeys, key) >= 0 ||
        _indexInSorted(_deltaKeys, key) >= 0) {
      _deletedKeys.add(key);
      if (_deltaKeys.length + _deletedKeys.length >=
          _baseMergeThreshold(_baseKeys.length)) {
        _compactAll();
      }
    }
  }

  void _flushPendingToDelta() {
    if (_pendingAdded.isEmpty) {
      return;
    }
    final sortedPending =
        _sortedPendingCache ?? (_pendingAdded.toList()..sort());
    _sortedPendingCache = null;
    if (_deltaKeys.isEmpty) {
      _deltaKeys = sortedPending;
    } else {
      final merged = <String>[];
      var i = 0;
      var j = 0;
      final dLen = _deltaKeys.length;
      final pLen = sortedPending.length;
      while (i < dLen && j < pLen) {
        final d = _deltaKeys[i];
        if (_deletedKeys.contains(d)) {
          _deletedKeys.remove(d);
          i++;
          continue;
        }
        final p = sortedPending[j];
        final cmp = d.compareTo(p);
        if (cmp < 0) {
          merged.add(d);
          i++;
        } else if (cmp > 0) {
          merged.add(p);
          j++;
        } else {
          merged.add(d);
          i++;
          j++;
        }
      }
      while (i < dLen) {
        final d = _deltaKeys[i++];
        if (_deletedKeys.contains(d)) {
          _deletedKeys.remove(d);
        } else {
          merged.add(d);
        }
      }
      while (j < pLen) {
        merged.add(sortedPending[j++]);
      }
      _deltaKeys = merged;
    }
    _pendingAdded.clear();

    if (_deltaKeys.length + _deletedKeys.length >=
        _baseMergeThreshold(_baseKeys.length)) {
      _compactAll();
    }
  }

  void _compactAll() {
    if (_pendingAdded.isEmpty && _deltaKeys.isEmpty && _deletedKeys.isEmpty) {
      return;
    }
    if (_pendingAdded.isNotEmpty) {
      final sortedPending = _pendingAdded.toList()..sort();
      if (_deltaKeys.isEmpty) {
        _deltaKeys = sortedPending;
      } else {
        final tmp = <String>[];
        var i = 0;
        var j = 0;
        while (i < _deltaKeys.length && j < sortedPending.length) {
          final d = _deltaKeys[i];
          if (_deletedKeys.contains(d)) {
            i++;
            continue;
          }
          final p = sortedPending[j];
          final cmp = d.compareTo(p);
          if (cmp < 0) {
            tmp.add(d);
            i++;
          } else if (cmp > 0) {
            tmp.add(p);
            j++;
          } else {
            tmp.add(d);
            i++;
            j++;
          }
        }
        while (i < _deltaKeys.length) {
          final d = _deltaKeys[i++];
          if (!_deletedKeys.contains(d)) {
            tmp.add(d);
          }
        }
        while (j < sortedPending.length) {
          tmp.add(sortedPending[j++]);
        }
        _deltaKeys = tmp;
      }
      _pendingAdded.clear();
    }

    final merged = <String>[];
    var i = 0;
    var j = 0;
    final baseLen = _baseKeys.length;
    final deltaLen = _deltaKeys.length;

    while (i < baseLen && j < deltaLen) {
      final b = _baseKeys[i];
      if (_deletedKeys.contains(b)) {
        i++;
        continue;
      }
      final d = _deltaKeys[j];
      if (_deletedKeys.contains(d)) {
        j++;
        continue;
      }
      final cmp = b.compareTo(d);
      if (cmp < 0) {
        merged.add(b);
        i++;
      } else if (cmp > 0) {
        merged.add(d);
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
    while (j < deltaLen) {
      final d = _deltaKeys[j++];
      if (!_deletedKeys.contains(d)) {
        merged.add(d);
      }
    }

    _baseKeys = merged;
    _deltaKeys = const [];
    _pendingAdded.clear();
    _deletedKeys.clear();
    _sortedPendingCache = null;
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
    if (_pendingAdded.isNotEmpty && _deltaKeys.isEmpty) {
      _flushPendingToDelta();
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

    if (_deltaKeys.isEmpty && _deletedKeys.isEmpty && _pendingAdded.isEmpty) {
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

    var deltaStart = 0;
    if (start != null) {
      deltaStart = includeStart
          ? _lowerBound(_deltaKeys, start, _compareStrings)
          : _upperBound(_deltaKeys, start, _compareStrings);
    }
    var deltaEnd = _deltaKeys.length;
    if (end != null) {
      deltaEnd = includeEnd
          ? _upperBound(_deltaKeys, end, _compareStrings)
          : _lowerBound(_deltaKeys, end, _compareStrings);
    }
    if (deltaEnd < deltaStart) {
      deltaEnd = deltaStart;
    }

    final pend = _pendingAdded.isEmpty
        ? const <String>[]
        : (_sortedPendingCache ??= (_pendingAdded.toList()..sort()));
    var pendStart = 0;
    if (start != null && pend.isNotEmpty) {
      pendStart = includeStart
          ? _lowerBound(pend, start, _compareStrings)
          : _upperBound(pend, start, _compareStrings);
    }
    var pendEnd = pend.length;
    if (end != null && pend.isNotEmpty) {
      pendEnd = includeEnd
          ? _upperBound(pend, end, _compareStrings)
          : _lowerBound(pend, end, _compareStrings);
    }
    if (pendEnd < pendStart) {
      pendEnd = pendStart;
    }

    final result = <String>[];
    var i = baseStart;
    var j = deltaStart;
    var k = pendStart;

    while (true) {
      while (i < baseEnd && _deletedKeys.contains(_baseKeys[i])) {
        i++;
      }
      while (j < deltaEnd && _deletedKeys.contains(_deltaKeys[j])) {
        j++;
      }
      final hasB = i < baseEnd;
      final hasD = j < deltaEnd;
      final hasP = k < pendEnd;
      if (!hasB && !hasD && !hasP) {
        break;
      }

      late String minKey;
      var found = false;
      if (hasB) {
        minKey = _baseKeys[i];
        found = true;
      }
      if (hasD && (!found || _deltaKeys[j].compareTo(minKey) < 0)) {
        minKey = _deltaKeys[j];
        found = true;
      }
      if (hasP && (!found || pend[k].compareTo(minKey) < 0)) {
        minKey = pend[k];
      }

      if (hasB && _baseKeys[i] == minKey) {
        i++;
      }
      if (hasD && _deltaKeys[j] == minKey) {
        j++;
      }
      if (hasP && pend[k] == minKey) {
        k++;
      }
      result.add(minKey);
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

  List<V> _deltaValues = const [];
  List<String> _deltaKeys = const [];

  final Set<String> _baseDeleted = {};
  final Set<String> _deltaDeleted = {};
  final Map<String, V> _pendingByKey = {};
  List<MapEntry<String, V>>? _sortedPendingCache;

  int _compare(V a, V b);

  void put(String key, V value) {
    if (_baseKeys.isNotEmpty) {
      _baseDeleted.add(key);
    }
    if (_deltaKeys.isNotEmpty) {
      _deltaDeleted.add(key);
    }
    _pendingByKey[key] = value;
    _sortedPendingCache = null;
    if (_pendingByKey.length >= _pendingThreshold) {
      _flushPendingToDelta();
    }
  }

  void remove(String key) {
    if (_pendingByKey.remove(key) != null) {
      _sortedPendingCache = null;
    }
    if (_baseKeys.isNotEmpty) {
      _baseDeleted.add(key);
    }
    if (_deltaKeys.isNotEmpty) {
      _deltaDeleted.add(key);
    }
    if (_deltaKeys.length + _baseDeleted.length >=
        _baseMergeThreshold(_baseKeys.length)) {
      _compactAll();
    }
  }

  int _comparePair(V v1, String k1, V v2, String k2) {
    final c = _compare(v1, v2);
    if (c != 0) {
      return c;
    }
    return k1.compareTo(k2);
  }

  int _lowerBoundEntry(List<MapEntry<String, V>> list, V target) {
    var low = 0;
    var high = list.length;
    while (low < high) {
      final mid = (low + high) >>> 1;
      if (_compare(list[mid].value, target) < 0) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  int _upperBoundEntry(List<MapEntry<String, V>> list, V target) {
    var low = 0;
    var high = list.length;
    while (low < high) {
      final mid = (low + high) >>> 1;
      if (_compare(list[mid].value, target) <= 0) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  void _flushPendingToDelta() {
    if (_pendingByKey.isEmpty) {
      return;
    }
    final pendEntries =
        _sortedPendingCache ??
        (_pendingByKey.entries.toList()
          ..sort((a, b) => _comparePair(a.value, a.key, b.value, b.key)));
    _sortedPendingCache = null;

    final mergedVals = <V>[];
    final mergedKeys = <String>[];
    var i = 0;
    var j = 0;
    final dLen = _deltaKeys.length;
    final pLen = pendEntries.length;

    while (i < dLen && j < pLen) {
      final dk = _deltaKeys[i];
      if (_deltaDeleted.contains(dk)) {
        i++;
        continue;
      }
      final dv = _deltaValues[i];
      final pe = pendEntries[j];
      if (_comparePair(dv, dk, pe.value, pe.key) <= 0) {
        mergedVals.add(dv);
        mergedKeys.add(dk);
        i++;
      } else {
        mergedVals.add(pe.value);
        mergedKeys.add(pe.key);
        j++;
      }
    }
    while (i < dLen) {
      final dk = _deltaKeys[i];
      if (!_deltaDeleted.contains(dk)) {
        mergedVals.add(_deltaValues[i]);
        mergedKeys.add(dk);
      }
      i++;
    }
    while (j < pLen) {
      final pe = pendEntries[j++];
      mergedVals.add(pe.value);
      mergedKeys.add(pe.key);
    }

    _deltaValues = mergedVals;
    _deltaKeys = mergedKeys;
    _deltaDeleted.clear();
    _pendingByKey.clear();

    if (_deltaKeys.length + _baseDeleted.length >=
        _baseMergeThreshold(_baseKeys.length)) {
      _compactAll();
    }
  }

  void _compactAll() {
    if (_pendingByKey.isEmpty &&
        _deltaKeys.isEmpty &&
        _baseDeleted.isEmpty &&
        _deltaDeleted.isEmpty) {
      return;
    }
    if (_pendingByKey.isNotEmpty) {
      // Merge pending into delta first without recursively calling _compactAll.
      final pendEntries = _pendingByKey.entries.toList()
        ..sort((a, b) => _comparePair(a.value, a.key, b.value, b.key));
      final dvOut = <V>[];
      final dkOut = <String>[];
      var i = 0;
      var j = 0;
      while (i < _deltaKeys.length && j < pendEntries.length) {
        final dk = _deltaKeys[i];
        if (_deltaDeleted.contains(dk)) {
          i++;
          continue;
        }
        final dv = _deltaValues[i];
        final pe = pendEntries[j];
        if (_comparePair(dv, dk, pe.value, pe.key) <= 0) {
          dvOut.add(dv);
          dkOut.add(dk);
          i++;
        } else {
          dvOut.add(pe.value);
          dkOut.add(pe.key);
          j++;
        }
      }
      while (i < _deltaKeys.length) {
        final dk = _deltaKeys[i];
        if (!_deltaDeleted.contains(dk)) {
          dvOut.add(_deltaValues[i]);
          dkOut.add(dk);
        }
        i++;
      }
      while (j < pendEntries.length) {
        final pe = pendEntries[j++];
        dvOut.add(pe.value);
        dkOut.add(pe.key);
      }
      _deltaValues = dvOut;
      _deltaKeys = dkOut;
      _deltaDeleted.clear();
      _pendingByKey.clear();
    }

    final mergedVals = <V>[];
    final mergedKeys = <String>[];
    var i = 0;
    var j = 0;
    final baseLen = _baseKeys.length;
    final deltaLen = _deltaKeys.length;

    while (i < baseLen && j < deltaLen) {
      final bk = _baseKeys[i];
      if (_baseDeleted.contains(bk)) {
        i++;
        continue;
      }
      final dk = _deltaKeys[j];
      if (_deltaDeleted.contains(dk)) {
        j++;
        continue;
      }
      final bv = _baseValues[i];
      final dv = _deltaValues[j];
      if (_comparePair(bv, bk, dv, dk) <= 0) {
        mergedVals.add(bv);
        mergedKeys.add(bk);
        i++;
      } else {
        mergedVals.add(dv);
        mergedKeys.add(dk);
        j++;
      }
    }
    while (i < baseLen) {
      final bk = _baseKeys[i];
      if (!_baseDeleted.contains(bk)) {
        mergedVals.add(_baseValues[i]);
        mergedKeys.add(bk);
      }
      i++;
    }
    while (j < deltaLen) {
      final dk = _deltaKeys[j];
      if (!_deltaDeleted.contains(dk)) {
        mergedVals.add(_deltaValues[j]);
        mergedKeys.add(dk);
      }
      j++;
    }

    _baseValues = mergedVals;
    _baseKeys = mergedKeys;
    _deltaValues = const [];
    _deltaKeys = const [];
    _baseDeleted.clear();
    _deltaDeleted.clear();
    _pendingByKey.clear();
    _sortedPendingCache = null;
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
    if (_pendingByKey.isNotEmpty && _deltaKeys.isEmpty) {
      _flushPendingToDelta();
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

    if (_deltaKeys.isEmpty && _baseDeleted.isEmpty && _pendingByKey.isEmpty) {
      var count = end - start;
      if (count <= 0) {
        return const [];
      }
      if (limit != null && count > limit) {
        count = limit;
      }
      return List<String>.unmodifiable(_baseKeys.sublist(start, start + count));
    }

    var dStart = 0;
    if (min != null) {
      dStart = includeMin
          ? _lowerBound(_deltaValues, min, _compare)
          : _upperBound(_deltaValues, min, _compare);
    }
    var dEnd = _deltaValues.length;
    if (max != null) {
      dEnd = includeMax
          ? _upperBound(_deltaValues, max, _compare)
          : _lowerBound(_deltaValues, max, _compare);
    }
    if (dEnd < dStart) {
      dEnd = dStart;
    }

    final pend = _pendingByKey.isEmpty
        ? List<MapEntry<String, V>>.empty()
        : (_sortedPendingCache ??= (_pendingByKey.entries.toList()
            ..sort((a, b) => _comparePair(a.value, a.key, b.value, b.key))));
    var pStart = 0;
    if (min != null && pend.isNotEmpty) {
      pStart = includeMin
          ? _lowerBoundEntry(pend, min)
          : _upperBoundEntry(pend, min);
    }
    var pEnd = pend.length;
    if (max != null && pend.isNotEmpty) {
      pEnd = includeMax
          ? _upperBoundEntry(pend, max)
          : _lowerBoundEntry(pend, max);
    }
    if (pEnd < pStart) {
      pEnd = pStart;
    }

    final result = <String>[];
    var i = start;
    var j = dStart;
    var k = pStart;

    while (true) {
      while (i < end && _baseDeleted.contains(_baseKeys[i])) {
        i++;
      }
      while (j < dEnd && _deltaDeleted.contains(_deltaKeys[j])) {
        j++;
      }
      final hasB = i < end;
      final hasD = j < dEnd;
      final hasP = k < pEnd;
      if (!hasB && !hasD && !hasP) {
        break;
      }

      var pick = 0; // 1 = base, 2 = delta, 3 = pending
      late V bestVal;
      late String bestKey;
      if (hasB) {
        pick = 1;
        bestVal = _baseValues[i];
        bestKey = _baseKeys[i];
      }
      if (hasD &&
          (pick == 0 ||
              _comparePair(_deltaValues[j], _deltaKeys[j], bestVal, bestKey) <
                  0)) {
        pick = 2;
        bestVal = _deltaValues[j];
        bestKey = _deltaKeys[j];
      }
      if (hasP &&
          (pick == 0 ||
              _comparePair(pend[k].value, pend[k].key, bestVal, bestKey) < 0)) {
        pick = 3;
        bestVal = pend[k].value;
        bestKey = pend[k].key;
      }

      if (pick == 1) {
        i++;
      } else if (pick == 2) {
        j++;
      } else {
        k++;
      }
      result.add(bestKey);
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
    _compactAll();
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
    _compactAll();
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
    _compactAll();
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
