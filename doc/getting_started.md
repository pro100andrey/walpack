# Getting Started with `walpack`

`walpack` is a pure-Dart, single-file binary container library built on [`pro_binary`](https://pub.dev/packages/pro_binary). It combines an immutable chunked snapshot with an append-only CRC32-C Write-Ahead Log (WAL) so applications get instant cold opens, lazy chunk loading, $O(1)$ saves, binary-search primary/secondary indexes, and multi-process synchronization with no bundled native libraries.

---

## 1. Installation & Imports

Add `walpack` to your `pubspec.yaml`:

```yaml
dependencies:
  walpack: ^0.3.0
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
- For in-memory or Web/WASM containers, call `WalPack.inMemory()` (see [§9](#9-web--wasm)).
- Always call `await pack.close()` when finished so buffered writes (if `flushOnCommit: false`) are flushed and lock handles are cleanly released. There is no finalizer: a leaked handle keeps its lock until the process exits.
- Keep all handles to one file in **one isolate per process** (POSIX record locks are per process; a Flutter `compute()` isolate opening the same file can silently drop the main isolate's locks). Separate processes are fine.
- Set `lockTimeout` (e.g. `Duration(seconds: 5)`) so a hung peer process surfaces as `WalPackLockException` instead of blocking forever.
- Compaction is **manual by default** (`CompactionPolicy.manual()`): the WAL grows until you call `compact()`, and cold opens replay it. Apps should usually enable `CompactionPolicy.auto()` (§6).

### Buffer ownership

- Bytes passed to `putChunk` / `appendOp` that are uncompressed and larger than **4 KiB** are borrowed **zero-copy**: do not mutate them until the returned future completes (mutating a borrowed buffer before frame assembly throws `StateError` before anything is written). Small payloads (`<= 4 KiB`) are copied automatically, and `putChunkWith` / `appendOpWith` encode into their own buffer.
- Bytes returned by `readChunk`, `readChunks`, `readPrefix`, `readChunkRaw`, and `readOps` are **read-only views**; copy them (`Uint8List.fromList`) before mutating.
- When batching writes with `flushOnCommit: false`, call `await pack.flush()` whenever you need an explicit durability barrier (or pass `flush: true` on the final commit).
- If containers written on VM/WASM must also open in JavaScript (`dart2js`), set `webSafeIntegers: true` in `WalPackOptions` so `intIndexes` outside `±(2^53 - 1)` are rejected at write time. Set `computeContentHash: false` to skip XXH32 content hashing on write-heavy workloads that do not use `skipIfUnchanged`.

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

// Push-style updates (cheap polling: lock generation + file length)
final subscription = pack.watch().listen((change) => refreshUi(change));

// Read-modify-write with automatic retry on conflicts
await pack.commitWithRetry(
  () => pack.readChunk('counter'),
  (tx, current) => tx.putChunk(
    'counter',
    Uint8List.fromList([(current?.first ?? 0) + 1]),
  ),
);

// Manual Optimistic Concurrency Control (OCC)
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

// Convenience helpers on CommitResult:
final committed = (await pack.putChunk('k', bytes)).requireCommitted();
print(committed.seq);
final okOrNoOp = (await pack.commit((_) {}, expectedSeq: committed.seq))
    .throwIfConflict();
```

See [`doc/architecture.md`](architecture.md#3-multi-process-coordination-asyncrwlock--twophasegenerationlockstrategy) for the default `AdjacentLockStrategy` vs opt-in `TempDirLockStrategy` and POSIX `fcntl` / Windows handle guidelines.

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

- **Torn Tail Recovery & Quarantine:** By default (`autoRecoverTornTail: true`), partial or interrupted frames at EOF are automatically truncated back to the last CRC32-C verified frame on writable `openFile()`/`open()`. If the trailing frame has both an intact header and `COMT` trailer yet fails CRC32-C (possible out-of-order power-loss writeback or bit-rot), writable opens save the cut bytes to `<path>.torn.<seq>` and report them via `stats.quarantinedTailPath` and `stats.quarantinedTornBytes` before truncating so the database opens cleanly without silently discarding data.
- **Mid-WAL Corruption:** Damage that is followed by intact frames is never truncated: writable opens throw `WalPackCorruptException`; open with `readOnly: true` to read the intact prefix (`pack.walCorruption` describes the damage).
- **Transaction rules:** `commit()` callbacks must be synchronous (async callbacks throw `ArgumentError`), oversized transactions are rejected before writing, and payload buffers must not be mutated until the returned future completes. A failing automatic compaction never fails the durable commit; check `CommitCommitted.autoCompactionError`.
- **Full Audit:** Call `await pack.verifyIntegrity()` to scan the Superblock, Base TOC, Base Index, every live chunk CRC32-C, and every WAL frame payload checksum.
- **Typed Errors:** All runtime format, unsupported-feature (`WalPackUnsupportedException` / `WalPackUnsupportedVersionException`), I/O lock, app ID, state, and codec errors inherit from `sealed class WalPackException` (corruption names the file via `WalPackCorruptException.path`). Programming errors (bad arguments, unpaired UTF-16 surrogates, oversized transactions, async callbacks) throw `ArgumentError` / `RangeError` / `StateError`.
- **Deterministic Fault Testing:** Wrap any `StorageBackend` in `FaultInjectionBackend` to inject torn writes, flush/truncate/read failures, or compaction crashes before or after the swap in unit tests (`example/custom_backend_example.dart`). Use `MemoryStorageBackend(trackDurability: true)` plus `simulateCrash()` to drop everything not made durable by `flush()`.
- **Multi-handle tests without files:** `package:walpack/testing.dart` provides `SharedMemoryStorage`, so two `WalPack` handles can exercise `sync()`, `watch()`, conflicts, and peer compaction in plain unit tests (any platform).

---

## 8. Recipes

**Project file save / load with autosave.** Store each document part under a stable key and let unchanged parts cost nothing:

```dart
Future<void> autosave(WalPack pack, Map<String, Uint8List> parts) =>
    pack.commit((tx) {
      for (final MapEntry(:key, :value) in parts.entries) {
        tx.putChunk('doc/$key', value, skipIfUnchanged: true);
      }
    }); // CommitNoOp when nothing changed
```

**Delete a subtree atomically** (no race with concurrent writers):

```dart
await pack.commit((tx) => tx.deletePrefix('page/p1/'));
```

**Paginate large prefixes with bounded memory:**

```dart
String? cursor;
while (true) {
  final page = await pack.readPrefix('asset/', limit: 256, startAfter: cursor);
  if (page.isEmpty) break;
  process(page);
  cursor = page.keys.last;
}
```

**GUI + background agent.** Both open the same file with `openFile` (default `AdjacentLockStrategy`, or a `TempDirLockStrategy` with an explicit shared `lockDirectory`). The GUI subscribes to `pack.watch()`; the agent writes with `commitWithRetry`.

**Undo / change history via ops.** Append domain deltas with `appendOp(opType: ..., payload: ...)` alongside chunk puts, read them back with `readOps(afterSeq: ...)`, and keep recent history across compactions with `compact(retainOpsAfterSeq: pack.lastSeq - n)`.

**Schema versions.** `formatVersion` is walpack's on-disk format; keep your app's schema version in a chunk such as `meta/schema` and migrate in one transaction after opening (use `appId` to reject foreign files).

**Backups, "Save As", export.**

```dart
await pack.backupToFile('project.backup.wpk'); // walpack_io: atomic, consistent
final bytes = await pack.exportBytes();        // any platform
final copy = await WalPack.inMemory(initialBytes: bytes);
```

A read-only handle on a damaged file (`walCorruption != null`) exports only the intact prefix, so `backupToFile` / `exportBytes` double as salvage tools.

---

## 9. Web & WASM

`dart:io` is unavailable on the web, so `WalPack.openFile` throws `UnsupportedError` there. Options:

- **Volatile:** `WalPack.inMemory()` (LZ4 and CRC32-C work everywhere; zlib is VM-only and is omitted from `CodecRegistry.standard()` on the web).
- **Persist as a blob:** save `await pack.exportBytes()` to IndexedDB / a download and reopen with `WalPack.inMemory(initialBytes: bytes)`.
- **Persistent backend:** implement `StorageBackend` over the Origin Private File System (`FileSystemSyncAccessHandle` in a worker gives positional `read`/`write`/`truncate`/`flush`, which map one-to-one onto `readAt`, `writeSegmentsAt`, `truncate`, and `flush`; implement `atomicReplace` by writing a sibling file and swapping it in) and open it with `WalPack.open(backend: ...)`.
