# Performance & Tuning Guide

`walpack` is engineered in pure Dart for high throughput in AOT without C/FFI overhead. Below are verified AOT measurements from the benchmark suites in [`benchmark/`](../benchmark/) together with practical configuration advice.

---

## 1. Benchmark Results (Dart AOT, Linux x86_64)

Measured with `dart compile exe` on the included benchmark suites (`benchmark/integrity_bench.dart`, `benchmark/codec_bench.dart`, and `benchmark/walpack_bench.dart` using `Directory.systemTemp`):

### Integrity Primitives (`benchmark/integrity_bench.dart`)

| Operation | Latency | Throughput |
| --- | --- | --- |
| **CRC32-C (slicing-by-8)** — 4 KiB | `3.46 µs/op` | `1,128.1 MiB/s` |
| **CRC32-C (slicing-by-8)** — 64 KiB | `55.58 µs/op` | `1,124.5 MiB/s` |
| **CRC32-C (slicing-by-8)** — 1 MiB | `889.42 µs/op` | `1,124.3 MiB/s` |
| **XXH32 (32-bit stripe loop)** — 4 KiB | `1.27 µs/op` | `3,070.4 MiB/s` |
| **XXH32 (32-bit stripe loop)** — 64 KiB | `23.60 µs/op` | `2,648.5 MiB/s` |
| **XXH32 (32-bit stripe loop)** — 1 MiB | `322.84 µs/op` | `3,097.5 MiB/s` |

### Compression Codecs (`benchmark/codec_bench.dart`)

| Codec & Payload | Encode | Decode | Ratio |
| --- | --- | --- | --- |
| **LZ4 Block (pure Dart)** — 64 KiB | `242.18 µs` (`258.1 MiB/s`) | `47.17 µs` (`1,325.0 MiB/s`) | `1.83x` |
| **ZLib (native `dart:io`)** — 64 KiB | `1,102.90 µs` (`56.7 MiB/s`) | `79.79 µs` (`783.3 MiB/s`) | `2.86x` |
| **LZ4 Block (pure Dart)** — 512 KiB | `2,146.12 µs` (`233.0 MiB/s`) | `651.24 µs` (`767.8 MiB/s`) | `1.91x` |
| **ZLib (native `dart:io`)** — 512 KiB | `10,741.25 µs` (`46.5 MiB/s`) | `877.42 µs` (`569.9 MiB/s`) | `3.03x` |

### End-to-End Container (`benchmark/walpack_bench.dart`)

| Operation | Latency | Throughput / Notes |
| --- | --- | --- |
| **Cold open `50.0 MiB` disk pack** (50 × 1 MiB blobs + 10 WAL ops) | **`0.171 ms`** | Instant TOC + WAL index load |
| **Lazy disk chunk read** (1 MiB, CRC32-C verified) | **`1,103.0 µs`** | **`906.6 MiB/s`** |
| **In-memory 64 KiB LZ4 read** + CRC32-C verify | **`13.23 µs`** | Zero disk I/O |
| **WAL 64B op append** (`MemoryStorageBackend`) | **`2.06 µs/op`** | ~485k tx/s |
| **WAL 64B op append** (Disk, `flush: false`, `NoLockStrategy`) | **`4.50 µs/op`** | ~222k tx/s |
| **WAL 64B op append** (Disk, `flush: false`, `AdjacentLockStrategy`) | `13.95 µs/op` | ~71.7k tx/s |
| **WAL 64B op append** (Disk, `flush: true` / `fsync`) | `34.4 µs/op` | Durable OS flush |
| **Multi-handle `sync()`** (up-to-date check) | **`7.08 µs/op`** | Zero data reopen |
| **Multi-handle `sync()`** (append + incremental tail sync) | `22.49 µs/op` | Incremental WAL seek |
| **CoW `compact()`** (25 MiB pass-through stream + `fsync` + `rename`) | **`32.02 ms`** | **`780.8 MiB/s`** |

---

## 2. Reproducing Benchmarks Locally

```bash
dart compile exe benchmark/integrity_bench.dart -o /tmp/wpk_integrity && /tmp/wpk_integrity && rm -f /tmp/wpk_integrity
dart compile exe benchmark/codec_bench.dart -o /tmp/wpk_codec && /tmp/wpk_codec && rm -f /tmp/wpk_codec
dart compile exe benchmark/walpack_bench.dart -o /tmp/wpk_bench && /tmp/wpk_bench && rm -f /tmp/wpk_bench
```

---

## 3. Practical Tuning Levers

1. **Choose `LockStrategy` deliberately:**
   - Default `AdjacentLockStrategy` protects multi-process access regardless of each process's environment (one `<file>.lock` next to the container). `TempDirLockStrategy` keeps the directory single-file but requires every peer to share the same `lockDirectory`.
   - Use `NoLockStrategy()` when a single isolate/process exclusively owns the container (eliminates OS `FileLock` syscalls).
2. **Batch writes or defer `flush` when throughput dominates:**
   - Group multiple puts, deletes, and ops into one `commit((tx) { ... })` so only one `CommitFrame` header/trailer and one `flush()` are paid.
   - For high-frequency telemetry or local undo streams, use `flushOnCommit: false` and flush on checkpoint/close (`dirty` tracking skips `flush()` on clean closes).
3. **Use `readChunks` / `readPrefix` / `readRange` / `readIntIndex` for multi-chunk loads:**
   - Fetches multiple keys sorted by file offset and coalesced into contiguous spans (`<= 4 KiB` gap, `<= 256 KiB` span) under one lock acquisition.
4. **Enable `readCacheBytes` for repeated hot reads:**
   - Cache hits skip decompression, CRC verification, locks, and disk reads while returning unmodifiable `Uint8List` views.
5. **Toggle `verifyChecksumOnRead` only when OS/filesystem checksums suffice:**
   - For multi-megabyte uncached media/blob reads (`codecIdNone`), skipping per-read CRC32-C removes CPU checksum bandwidth while still keeping full WAL/TOC verification on open and `verifyIntegrity()`.
6. **Codec selection (`codecIdLz4` vs `codecIdZlib` vs `codecIdNone`):**
   - `codecIdLz4` (default above `minCompressBytes: 256`) delivers fast encode (`~258 MiB/s`) and very fast decode (`~1,325 MiB/s`), falling back to `none` whenever data is incompressible.
   - Use `codecIdNone` for PNG/JPEG/WebP/WOFF2/encrypted assets, and reserve `ZLibChunkCodec` (`codecIdZlib`) for cold archival snapshots where compression ratio matters more than CPU latency.
7. **`IoMode` tuning (`package:walpack/walpack_io.dart`):**
   - `IoMode.hybrid` (default) handles `<= 256 KiB` reads/writes synchronously on the calling isolate to avoid Dart VM thread-pool hops while keeping large transfers async. Switch to `IoMode.async` if you must avoid any synchronous isolate blocking even for small reads/writes on a UI isolate.

---

## 4. Architectural Characteristics & Memory Model

| Property | Behavior in `walpack` |
| --- | --- |
| **Single-File Storage** | Base Snapshot, sorted Base TOC, Base Index, and append-only WAL reside inside one `.wpk` file. |
| **Lazy Payload Loading** | Opening reads only the Superblock, TOC/Base Index, and WAL metadata; chunk/blob bytes stay on disk until `readChunk()` or `readChunks()`. |
| **In-Memory Indexing** | Primary key TOC and secondary `int`/`String` index tables are held in RAM for $O(\log N + K)$ binary-search prefix/range queries without disk roundtrips. |
| **WAL Append + CoW Compaction** | Mutations append sequentially in $O(1)$ without touching snapshot bytes; `compact()` reclaims deleted/overwritten space and writes compacted sorted TOC & Base Index sections via temp file + `flush()` + `rename()`. |
