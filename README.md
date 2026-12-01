# walpack

**High-performance, crash-safe, single-file binary container library for Dart.** Built on [`pro_binary`](https://pub.dev/packages/pro_binary), `walpack` combines an immutable chunked snapshot with an append-only CRC32-C Write-Ahead Log (WAL) for instant cold opens, lazy chunk loading, $O(1)$ saves, and multi-process live synchronization—with zero native C/FFI dependencies.

## Table of Contents

- [walpack](#walpack)
  - [Table of Contents](#table-of-contents)
  - [Key Features](#key-features)
  - [Architecture Overview](#architecture-overview)
  - [Installation](#installation)
  - [Quick Start](#quick-start)
  - [Recipes \& Patterns](#recipes--patterns)
    - [1. Typed `pro_binary` Chunks \& Content-Addressed Blobs](#1-typed-pro_binary-chunks--content-addressed-blobs)
    - [2. Multi-Process Live `sync()` \& Optimistic Concurrency](#2-multi-process-live-sync--optimistic-concurrency)
    - [3. Copy-on-Write Compaction \& Persistent History](#3-copy-on-write-compaction--persistent-history)
    - [4. In-Memory / Web \& Fault-Injection Backends](#4-in-memory--web--fault-injection-backends)
  - [Performance (Dart AOT, Linux x86\_64)](#performance-dart-aot-linux-x86_64)
  - [Production Safety \& Platform Notes](#production-safety--platform-notes)
  - [Documentation \& Examples](#documentation--examples)
  - [Testing](#testing)
  - [License](#license)

## Key Features

- **Single Portable File (`WLPK` v1):** Keeps user projects strictly clean (1 file on disk) by pairing an immutable chunked Base Snapshot + TOC with an Append-Only WAL tail.
- **Instant Lazy Cold Open (`0.151 ms` on 50 MiB):** Reads only the 64-byte Superblock, sorted Base TOC + optional Base Index, and WAL metadata index under a single descriptor open; multi-megabyte chunks stay unread on disk until `readChunk()` / `readChunks()` is called.
- **Native Binary Search & Secondary Indexes (`O(log N + K)`):** Sorted Base TOC + ordinal-keyed Base Index + WAL delta indexes power instant `keysWithPrefix()`, `keysInRange()`, `queryIntIndex()`, `queryStringIndex()`, and read-coalesced `readChunks()` / `readIntIndex()` / `readStringIndex()`—with zero overhead when unused.
- **$O(1)$ Append Saves & Zero-Builder Op Path:** Small edits append one CRC32-C-sealed `CommitFrame` to EOF without rewriting existing snapshot pages. `appendOp()` / `appendOpWith()` serialize directly via a pooled `BinaryWriter` (`1.93 µs/op` in memory, `4.76 µs/op` single-owner disk, `14.03 µs/op` with cross-process locking).
- **Scatter-Gather Zero-Copy + Algebraic CRC32-C (`crc32cCombine`):** Uses `BinaryWriter.writeView`, `takeChunks()`, `crc32cCombine` (avoids re-scanning chunk bytes for WAL frame trailers), optional `readCacheBytes` LRU cache, and `IoMode.hybrid` (sync fast path `<= 256 KiB`, tracked cursor `_knownPos`).
- **Crash-Safe & Bounded by Construction (`WalPackLimits`):** Slicing-by-8 CRC32-C seals every Superblock, Base TOC, frame header, frame payload, and chunk. Defensive limits (`WalPackLimits`) guard against oversized TOCs, headers, keys, duplicate keys, and out-of-bounds offsets, while failed commits roll back partial tail writes via `truncate()` and unmodified handles skip redundant `flush()` on `close()`.
- **High-Throughput Copy-on-Write Compaction (`880.0 MiB/s`):** `compact()` streams unchanged compressed chunks via `FastCopyStorageBackend.copyRangeTo` in bounded 512 KiB slices (no decompression/recompression), `fsync`s a temp file, and swaps atomically via OS `rename()`.
- **Multi-Process Safe:** Coordinates across concurrent processes and in-isolate handles using `GenerationAwareLockStrategy` (`TempDirLockStrategy` keeping project folders single-file, or `AdjacentLockStrategy`), $O(1)$ lock-generation `sync()`, and Optimistic Concurrency Control (`expectedSeq` -> `CommitConflict`).
- **Pure-Dart + Cross-Platform:** Core `package:walpack/walpack.dart` runs cleanly on Native VM, AOT CLI, Flutter Desktop/Mobile (including transient handle support on Windows via `keepHandleOpen: false`), and Web/Dart2JS/WASM (`None` + pure-Dart `Lz4BlockCodec` + `XXH32` + `CRC32-C`, plus native `ZLibChunkCodec` via conditional IO import).

## Architecture Overview

```text
Offset 0
+-------------------------------------------------------------------+
| Superblock (64B): magic "WLPK", gen, tocOffset, walStartOffset,   |
|                   baseSeq, appId, CRC32-C                         |
+-------------------------------------------------------------------+
| Immutable Chunk Region (64 .. tocOffset, 8-byte aligned)          |
+-------------------------------------------------------------------+
| Base TOC (ChunkMeta index compressed/raw offsets + CRC32-C)       |
+-------------------------------------------------------------------+
| Append-Only WAL Tail (walStartOffset .. EOF)                      |
|   [FrameHeader 24B] [Metadata-First Index + Blobs] [Trailer 8B]   |
+-------------------------------------------------------------------+
```

## Installation

Add `walpack` to your `pubspec.yaml`:

```yaml
dependencies:
  walpack: ^0.1.0
```

## Quick Start

```dart
import 'dart:convert';
import 'dart:typed_data';
import 'package:walpack/walpack.dart';

Future<void> main() async {
  final pack = await WalPack.openFile(
    'project.wpk',
    options: const WalPackOptions(appId: 'PICO'),
  );

  // Atomic commit: chunk put + typed pro_binary chunk + WAL delta op
  await pack.commit((tx) {
    tx
      ..putChunkWith('page/home', (w) {
        w
          ..writeVarString('Home Screen')
          ..writeVarUint(42);
      })
      ..putChunk('asset/raw', Uint8List.fromList(utf8.encode('hello')))
      ..appendOp(opType: 1, payload: Uint8List.fromList([1, 2, 3]));
  });

  final home = await pack.readChunkWith('page/home', (r) => (
        title: r.readVarString(),
        nodeCount: r.readVarUint(),
      ));
  print(home); // (title: Home Screen, nodeCount: 42)

  await pack.close();
}
```

## Recipes & Patterns

### 1. Typed `pro_binary` Chunks & Content-Addressed Blobs

`package:walpack/walpack.dart` re-exports `BinaryWriter`, `BinaryReader`, and `BinaryWriterPool` so typed codecs plug straight in:

```dart
await pack.commit((tx) {
  final inserted = tx.putBlobIfAbsent(
    'asset/${ContentHash.compute(pngBytes).toHex()}',
    pngBytes,
    codecId: codecIdNone, // skip compression for already-compressed PNG/WebP
  );
  if (inserted) {
    tx.putChunkWith(
      'page/main',
      (w) => scene.encode(w),
      codecId: codecIdLz4, // automatically falls back to none if incompressible
    );
  }
});
```

### 2. Multi-Process Live `sync()` & Optimistic Concurrency

Two independent handles or OS processes (e.g. GUI Editor + headless CLI/MCP worker) can safely share one `.wpk` file:

```dart
// Reader/agent handle catches up incrementally without reloading snapshot
switch (await agentPack.sync()) {
  case SyncUpToDate():
    break;
  case SyncAppended(:final frames):
    applyExternalDeltas(frames);
  case SyncCompacted(:final generation, :final seq):
    reloadSceneFromSnapshot(generation, seq);
}

// Optimistic commit with conflict detection
final res = await agentPack.commit(
  expectedSeq: knownSeq,
  (tx) => tx.appendOp(opType: 7, payload: deltaBytes),
);
if (res case CommitConflict(:final actualSeq, :final missingFrames)) {
  rebaseLocalState(missingFrames);
  // Retry using updated actualSeq
}
```

### 3. Copy-on-Write Compaction & Persistent History

```dart
// Auto-compaction policy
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

// Manual compaction with optional chunk pruning & trailing op retention
await autoPack.compact(
  retainOpsAfterSeq: autoPack.lastSeq - 100,
  rewrite: (b) => b.deleteChunk('cache/stale'),
);
```

### 4. In-Memory / Web & Fault-Injection Backends

Core `package:walpack/walpack.dart` has zero `dart:io` imports when targeting Web/Dart2JS/WASM:

```dart
final memPack = await WalPack.inMemory(
  options: WalPackOptions(codecs: CodecRegistry.core()),
);
```

For deterministic crash testing, wrap any backend in `FaultInjectionBackend`.

## Performance (Dart AOT, Linux x86_64)

Measured with `dart compile exe` on the included [performance suites](performance/):

| Benchmark | Latency | Throughput / Ratio |
| --- | --- | --- |
| **CRC32-C (pure Dart, slicing-by-8)** — 64 KiB / 1 MiB | `55.95 µs` / `873.61 µs` | **`1,117.1 MiB/s`** / **`1,144.7 MiB/s`** |
| **XXH32 (pure Dart, 32-bit stripe loops)** — 64 KiB / 1 MiB | `20.16 µs` / `322.71 µs` | **`3,099.5 MiB/s`** / **`3,098.7 MiB/s`** |
| **LZ4 Block (pure Dart, 64 KiB)** encode / decode | `252.11 µs` / `49.51 µs` | **`247.9 MiB/s`** / **`1,262.5 MiB/s`** (`1.83x`) |
| **LZ4 Block (pure Dart, 512 KiB)** encode / decode | `2.27 ms` / `678.25 µs` | **`220.5 MiB/s`** / **`737.2 MiB/s`** (`1.91x`) |
| **ZLib (native IO, 64 KiB)** encode / decode | `1,124.74 µs` / `80.12 µs` | `55.6 MiB/s` / `780.1 MiB/s` (`2.86x`) |
| **Cold open 50.0 MiB disk pack** (50 blobs + 10 WAL ops) | **`0.151 ms`** | Instant TOC + WAL index |
| **Lazy disk chunk read** (1 MiB, verified CRC32-C) | `1.19 ms` | **`840.2 MiB/s`** |
| **In-memory 64 KiB LZ4 read** + CRC32-C verify | **`15.64 µs`** | — |
| **WAL 64B op append** (in-memory) | **`1.93 µs/op`** | ~518k tx/s |
| **WAL 64B op append** (disk, `NoLockStrategy` / `TempDirLockStrategy`) | `4.76 µs/op` / `14.03 µs/op` | `29.3 µs/op` with `flush: true` |
| **Multi-handle `sync()`** (up-to-date / incremental append) | **`7.07 µs`** / **`22.94 µs`** | — |
| **CoW `compact()`** (25 MiB pass-through stream + `fsync` + `rename`) | **`28.41 ms`** | **`880.0 MiB/s`** |

## Production Safety & Platform Notes

- **Bounded Decoding (`WalPackLimits`):** Configure `WalPackOptions(limits: ...)` when processing untrusted files. Every TOC length, entry count, key length, duplicate key, chunk range, and WAL index/payload size is validated before large allocations.
- **ENOSPC / Write-Failure Rollback:** Failed `writeSegmentsAt` / `flush` calls inside a live `commit()` or `appendOp()` truncate back to the previous verified `walEndOffset` automatically so subsequent commits in the same process never write behind torn bytes.
- **Optional Read Cache (`readCacheBytes`) & Batch Reads (`readChunks`):** Set `readCacheBytes` (default `0`, disabled) for an in-memory LRU cache returning unmodifiable views (invalidated on commits, `sync()`, and `compact()`), or use `readChunks(keys)` to fetch multiple chunks sorted by offset under one lock.
- **POSIX `fcntl` & Isolates:** Because OS `fcntl` byte-range locks are process-wide (per `(pid, inode)`), use one owner isolate per `RandomAccessFile` or separate OS processes—closing any duplicate `RandomAccessFile` on the same file drops all `fcntl` locks for that process on Linux/macOS.
- **Windows File Handles (`keepHandleOpen`):** By default `IoStorageBackend` keeps descriptors closed between operations on Windows (`keepHandleOpen: false`) so external `compact()` `rename()` calls do not hit file sharing violations. Always call `sync()` before reading after an external compaction.
- **I/O Execution Mode (`IoMode`):** `IoStorageBackend` defaults to `IoMode.hybrid` (synchronous fast path for `<= 256 KiB` reads/writes, async for larger transfers and `flush()`), and supports explicit `IoMode.sync` or `IoMode.async`.
- **Power-Loss Directory `fsync`:** Pure `dart:io` exposes file `flush()`, not POSIX parent-directory `fsync(dirfd)`. File contents are flushed before atomic `rename()`, while directory entry persistence after sudden power cut follows OS filesystem journaling semantics unless a custom backend issues `fsync(dirfd)`.

## Documentation & Examples

- [Binary Format Specification (`WLPK` v1)](doc/format_spec.md)
- [Architecture & Concurrency Design](doc/architecture.md)
- [Basic Example](example/basic_example.dart)
- [Multi-Handle Sync & OCC Example](example/multiprocess_example.dart)
- [Web-Safe & Fault-Injection Example](example/custom_backend_example.dart)

## Testing

```bash
dart analyze --fatal-infos --fatal-warnings
dart test -r expanded
```

Includes RFC 3720 CRC32-C & `xxhsum` vector tests, RLE/fuzz LZ4 tests, byte-level crash-truncation fuzzing across every boundary, `FaultInjectionBackend` mid-write/mid-compact failure tests, and real multi-process OS `FileLock` concurrency + compaction tests.

## License

MIT License — see [LICENSE](LICENSE).
