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
  - [Documentation \& Examples](#documentation--examples)
  - [Testing](#testing)
  - [License](#license)

## Key Features

- **Single Portable File (`WLPK` v1):** Keeps user projects strictly clean (1 file on disk) by pairing an immutable chunked Base Snapshot + TOC with an Append-Only WAL tail.
- **Instant Lazy Cold Open (`~1.2 ms` on 50 MiB):** Reads only the 64-byte Superblock, Base TOC, and WAL metadata index; multi-megabyte chunks and assets stay unread on disk until `readChunk()` is called.
- **$O(1)$ Append Saves:** Small edits append a single CRC32-C-sealed `CommitFrame` to the WAL tail without rewriting existing snapshot pages.
- **Scatter-Gather Zero-Copy via `pro_binary`:** Uses `BinaryWriter.writeView`, `takeChunks()`, and pooled writers (`BinaryWriterPool`) to serialize headers + large payloads without extra intermediate copies.
- **Crash-Safe by Construction:** Slicing-by-8 CRC32-C (`~885 MiB/s`) seals every Superblock, Base TOC, frame header, frame payload, and chunk. Interrupted writes leave a torn tail that automatically heals back to the last complete frame on reopen.
- **Copy-on-Write Compaction:** `compact()` streams unchanged compressed chunks in bounded 64 KiB slices (no decompression/recompression), `fsync`s a temp file, and swaps atomically via OS `rename()`.
- **Multi-Process Safe:** Coordinates across concurrent processes and in-isolate handles using `TempDirLockStrategy` (clean single-file directory, survives `rename()` inode swaps), `AdjacentLockStrategy`, incremental `sync()`, and Optimistic Concurrency Control (`expectedSeq` -> `CommitConflict`).
- **Pure-Dart + Cross-Platform:** Core `package:walpack/walpack.dart` works cleanly on Native VM, AOT CLI, Flutter Desktop/Mobile, and Web/Dart2JS/WASM (`None` + pure-Dart `Lz4BlockCodec` + `XXH32` + `CRC32-C`, plus native `ZLibChunkCodec` via conditional IO import).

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
| **CRC32-C (pure Dart, slicing-by-8)** — 64 KiB / 1 MiB | `70.96 µs` / `1.13 ms` | **`880.8 MiB/s`** / **`885.0 MiB/s`** |
| **XXH32 (pure Dart)** — 64 KiB / 1 MiB | `34.54 µs` / `583.78 µs` | **`1,809.5 MiB/s`** / **`1,713.0 MiB/s`** |
| **LZ4 Block (pure Dart, 64 KiB)** encode / decode | `273.14 µs` / `148.10 µs` | **`228.8 MiB/s`** / **`422.0 MiB/s`** (`1.90x`) |
| **ZLib (native IO, 64 KiB)** encode / decode | `1,158.09 µs` / `78.93 µs` | `54.0 MiB/s` / `791.9 MiB/s` (`2.86x`) |
| **Cold open 50.0 MiB disk pack** (50 blobs + 10 WAL ops) | **`1.240 ms`** | Instant TOC + WAL index |
| **Lazy disk chunk read** (1 MiB, verified CRC32-C) | `2.99 ms` | **`334.7 MiB/s`** |
| **In-memory 64 KiB LZ4 read** + CRC32-C verify | **`108.62 µs`** | — |
| **WAL 64B op append** (in-memory) | **`4.14 µs/op`** | ~241k tx/s |
| **WAL 64B op append** (disk, `TempDirLockStrategy`) | `243.9 µs/op` | — |
| **Multi-handle `sync()`** (up-to-date / incremental append) | `229.0 µs` / `563.5 µs` | — |
| **CoW `compact()`** (25 MiB raw pass-through + rename) | `70.85 ms` | **`352.8 MiB/s`** |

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
