# Getting Started with `walpack`

`walpack` is a pure-Dart, single-file binary container library built on [`pro_binary`](https://pub.dev/packages/pro_binary). It combines an immutable chunked snapshot with an append-only CRC32-C Write-Ahead Log (WAL) so applications get instant cold opens, lazy chunk loading, $O(1)$ saves, binary-search primary/secondary indexes, and multi-process synchronization with no bundled native libraries.

---

## 1. Installation & Imports

Add `walpack` to your `pubspec.yaml`:

```yaml
dependencies:
  walpack: ^0.2.0
```

Import the core cross-platform library everywhere (VM, Flutter, CLI, Web, WASM):

```dart
import 'package:walpack/walpack.dart';
```

`package:walpack/walpack.dart` re-exports `BinaryWriter`, `BinaryReader`, `BinaryWriterPool`, `LengthEncoding`, and all `pro_binary` extensions so typed schemas compose directly without an extra import.

On native `dart:io` platforms, import `walpack_io.dart` when configuring native backends, I/O modes, or file lock strategies explicitly:

```dart
import 'package:walpack/walpack_io.dart';
```

---

## 2. Opening a Container

```dart
final pack = await WalPack.openFile(
  'project.wpk',
  options: const WalPackOptions(
    appId: 'PICO',           // Optional 4-char ASCII tag written on creation
    expectedAppId: 'PICO',   // Optional validation check when reopening
    defaultCodecId: codecIdLz4,
    minCompressBytes: 256,
    readCacheBytes: 2 * 1024 * 1024, // Optional 2 MiB LRU read cache
  ),
);
```

- Missing parent directories and files are created automatically when `createIfMissing: true` (default).
- For in-memory or Web/WASM containers, call `WalPack.inMemory()` with `options: WalPackOptions(codecs: CodecRegistry.core())`.
- Always call `await pack.close()` when finished so buffered writes (if `flushOnCommit: false`) are flushed and lock handles are cleanly released.

---

## 3. Atomic Transactions: Chunks, Blobs, Ops, and `pro_binary`

Every `commit()` writes one CRC32-C-sealed `CommitFrame` to the WAL tail:

```dart
await pack.commit((tx) {
  // 1. Typed chunk serialized directly into a pooled BinaryWriter
  tx.putChunkWith(
    'page/home',
    (w) {
      w
        ..writeVarString('Home Screen')
        ..writeVarUint(42)
        ..writeFloat64(1440);
    },
    intIndexes: const {'order': 1, 'nodeCount': 42},
    stringIndexes: const {'kind': 'page/main'},
  );

  // 2. Content-addressed blob deduplication
  final hash = ContentHash.compute(pngBytes).toHex();
  tx.putBlobIfAbsent(
    'asset/$hash',
    pngBytes,
    codecId: codecIdNone, // Already compressed image
  );

  // 3. Delta WAL operation for undo/history or incremental sync
  tx.appendOpWith(
    opType: 1,
    encode: (w) => w.writeVarString('rename:home'),
  );
});
```

Compression falls back to `codecIdNone` automatically whenever compressing does not strictly shrink the payload, or when payload size is below `minCompressBytes`.

### Reading Chunks & Zero-Builder Ops

```dart
// Lazy decode using pro_binary BinaryReader
final home = await pack.readChunkWith('page/home', (r) => (
  title: r.readVarString(),
  nodeCount: r.readVarUint(),
  width: r.readFloat64(),
));

// Single-op fast path (skips CommitBuilder allocation)
await pack.appendOp(opType: 2, payload: deltaBytes);

// Read incremental WAL ops after a sequence number
final ops = await pack.readOps(afterSeq: 1);
```

---

## 4. Primary Key & Secondary Index Queries

`walpack` maintains an in-memory sorted key index and optional `int` / `String` secondary indexes synchronized across snapshots and live WAL frames:

```dart
// O(log N + K) prefix and range key queries
final pageKeys = pack.keysWithPrefix('page/', limit: 50);
final rangeKeys = pack.keysInRange(start: 'row/010', end: 'row/050');

// O(log N + K) secondary index queries
final heavyPages = pack.queryIntIndex('nodeCount', min: 20, max: 100);
final namedPages = pack.queryStringIndex('kind', prefix: 'page/');

// Read-coalesced batch fetches (sorted by file offset under one lock)
final loadedPages = await pack.readPrefix('page/');
final batch = await pack.readChunks(['page/home', 'asset/logo']);
final queried = await pack.readIntIndex('order', min: 1, max: 10);
```

See [`doc/performance.md`](performance.md) for how read-coalescing and `readCacheBytes` optimize batch throughput.

---

## 5. Multi-Process `sync()` & Optimistic Concurrency Control

Two handles or independent OS processes can share the same `.wpk` file safely:

```dart
// Catch up with external writers without reloading the Base Snapshot
switch (await pack.sync()) {
  case SyncUpToDate():
    break;
  case SyncAppended(:final frames):
    applyExternalDeltas(frames);
  case SyncCompacted(:final generation, :final seq):
    reloadSnapshotState(generation, seq);
}

// Optimistic Concurrency Control (OCC)
final result = await pack.commit(
  expectedSeq: knownSeq,
  (tx) => tx.putChunk('doc/state', updatedBytes),
);
switch (result) {
  case CommitCommitted(:final seq):
    knownSeq = seq;
  case CommitConflict(:final actualSeq, :final missingFrames, :final wasCompacted):
    rebaseState(actualSeq, missingFrames, wasCompacted);
  case CommitNoOp():
    break;
}
```

See [`doc/architecture.md`](architecture.md#3-multi-process-coordination-asyncmutex--generationawarelockstrategy) for the default `AdjacentLockStrategy` vs opt-in `TempDirLockStrategy` and POSIX `fcntl` / Windows handle guidelines.

---

## 6. Copy-on-Write Compaction & History Retention

Overwritten chunks and old WAL frames are reclaimed cleanly via Copy-on-Write (`atomicReplace` + `fsync` + OS `rename()`):

```dart
// Automatic compaction policy
final autoPack = await WalPack.openFile(
  'data.wpk',
  options: const WalPackOptions(
    compactionPolicy: CompactionPolicy.auto(
      minWalBytes: 2 * 1024 * 1024,
      maxWalRatio: 0.25,
      maxWalFrames: 512,
    ),
  ),
);

// Manual compaction with optional chunk pruning and trailing op retention
final stats = await autoPack.compact(
  retainOpsAfterSeq: autoPack.lastSeq - 100,
  rewrite: (b) => b.deleteChunk('cache/stale'),
);
```

---

## 7. Verification, Crash Recovery & Testing

- **Torn Tail Recovery:** By default (`autoRecoverTornTail: true`), partial or interrupted frames at EOF are automatically truncated back to the last CRC32-C verified frame on writable `openFile()`/`open()`.
- **Mid-WAL Corruption:** Damage that is followed by intact frames is never truncated: writable opens throw `WalPackCorruptException`; open with `readOnly: true` to read the intact prefix (`pack.walCorruption` describes the damage).
- **Transaction rules:** `commit()` callbacks must be synchronous (async callbacks throw `ArgumentError`), oversized transactions are rejected before writing, and payload buffers must not be mutated until the returned future completes. A failing automatic compaction never fails the durable commit; check `CommitCommitted.autoCompactionError`.
- **Full Audit:** Call `await pack.verifyIntegrity()` to scan the Superblock, Base TOC, Base Index, every live chunk CRC32-C, and every WAL frame payload checksum.
- **Typed Errors:** All format, I/O lock, version, app ID, state, and codec errors inherit from `sealed class WalPackException`.
- **Deterministic Fault Testing:** Wrap any `StorageBackend` in `FaultInjectionBackend` to inject torn writes, flush/truncate/read failures, or compaction crashes before or after the swap in unit tests (`example/custom_backend_example.dart`). Use `MemoryStorageBackend(trackDurability: true)` plus `simulateCrash()` to drop everything not made durable by `flush()`.
