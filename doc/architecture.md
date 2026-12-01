# `walpack` Architecture

`walpack` is a pure-Dart, single-file binary container engine designed around strict layer separation so every component remains small, auditable, fast in AOT, and portable across Dart VM, Flutter, CLI, Web, and WASM.

---

## 1. Layer Stack

```text
+-------------------------------------------------------------------+
| Domain Layer (editors, asset packs, caches, local databases)      |
|   Encodes chunks, graphs, and delta ops directly via pro_binary   |
+-------------------------------------------------------------------+
| WalPack Engine (`lib/src/engine/`)                                |
|   WalPack facade, CommitBuilder, Compactor, WalScanner,           |
|   SortedKeyIndex, SecondaryIndexStore, ReadCache, Options         |
+-------------------------------------------------------------------+
| Wire Format & Integrity (`lib/src/format/`, `lib/src/integrity/`) |
|   Superblock (64B), Sorted Base TOC, Ordinal Base Index,          |
|   Scatter-Gather WAL Frames, CRC32-C (slicing-by-8), XXH32        |
+-------------------------------------------------------------------+
| Codecs & Backends (`lib/src/codec/`, `lib/src/backend/`)          |
|   CodecRegistry (O(1) array), Lz4BlockCodec, ZLibChunkCodec,      |
|   StorageBackend (IoStorageBackend, MemoryStorageBackend, Fault)  |
+-------------------------------------------------------------------+
| `pro_binary` (`BinaryWriter`, `BinaryReader`, `BinaryWriterPool`) |
|   Zero-copy views, VarInt/VarString, random-access backpatching   |
+-------------------------------------------------------------------+
```

---

## 2. Design Principles

### Immutable Snapshot + Append-Only WAL ($O(1)$ Saves)
`walpack` separates immutable snapshot data from append-only delta frames:
- **Lazy Cold Open:** Opening a container reads only the 64-byte Superblock, the compact Base TOC (+ optional Base Index), and WAL frame headers/metadata sections. Large chunks and WAL blobs (`> 64 KiB`) are skipped until requested via `readChunk()` / `readChunks()`.
- **$O(1)$ Commits:** Every save appends a single self-contained, CRC32-C-sealed `CommitFrame` sequentially to EOF without rewriting existing snapshot bytes.

### Scatter-Gather Zero-Copy & Algebraic CRC32-C
During `buildCommitFrameSegments`:
1. Frame metadata writes placeholder `dataRelOffset` values and backpatches exact payload offsets in place with `pro_binary`'s random-access `setUint32`.
2. Large chunk/blob buffers attach via `BinaryWriter.writeView(...)` + `takeChunks()`, avoiding extra concatenation copies.
3. Instead of rescanning chunk payloads to compute the WAL frame trailer checksum, `crc32cCombine` algebraically folds each put's precomputed `payloadCrc32` into the running frame CRC in $O(\log n)$ GF(2) steps.
4. Single-op transactions (`appendOp` / `appendOpWith`) take `buildSingleOpFrameBytes`, skipping `CommitBuilder` allocations and encoding straight into one pooled `BinaryWriter`.

### Sorted TOC, Base Index & LSM-in-RAM Overlay
- `compact()` always writes Base TOC keys sorted in ascending UTF-16 lexicographic order, enabling `SortedKeyIndex.fromSnapshotKeys` to reuse the key list directly on open without re-sorting.
- Secondary indexes (`int` and UTF-8 `String`) compact into a pre-sorted ordinal-keyed Base Index (`Superblock.indexCrc32`), avoiding duplicated primary key strings on disk.
- Live WAL mutations write into compact pending overlays (`SortedKeyIndex` + `SecondaryIndexStore`) that periodically fold into sorted base arrays (`_mergeThreshold = 256`) and immediately prune index names when all keys leave an index.

### Read-Coalescing, LRU Cache & Native I/O (`IoStorageBackend`)
- **`readChunks(keys)`** (and `readPrefix`, `readRange`, `readIntIndex`, `readStringIndex`): deduplicates keys, resolves cache hits, sorts misses by file offset, and merges nearby spans (gap `<= 4 KiB`, span `<= 256 KiB`) into single contiguous `readAt()` transfers under one shared lock while preserving query key order.
- **`readCacheBytes`:** Optional byte-bounded LRU cache storing isolated unmodifiable views, automatically invalidated on writes, `sync()`, and `compact()`. Cache hits avoid both storage reads and file locks.
- **`IoStorageBackend`:**
  - Opens file descriptors lazily on first locked I/O and tracks `_knownPos` to skip redundant `setPosition` syscalls.
  - `close()` skips redundant `flush()` when `_hasUnflushedWrites == false`.
  - `IoMode.hybrid` (default) executes `<= 256 KiB` transfers and descriptor open/close synchronously on the calling isolate to eliminate Dart VM thread-pool hops while keeping larger I/O and `flush()` async (`IoMode.sync` and `IoMode.async` are also available).
  - Coalesces small adjacent write segments (`<= 4 KiB` up to `16 KiB`) into a reusable staging buffer while passing larger buffers directly.
  - Streams unchanged snapshot chunks during compaction through `FastCopyStorageBackend.copyRangeTo` (512 KiB buffer) without decompression or recompression.

---

## 3. Multi-Process Coordination (`AsyncMutex` & `GenerationAwareLockStrategy`)

Sharing one `.wpk` file across multiple processes (e.g., GUI editor + background CLI/MCP agent) must remain safe even when `compact()` swaps the container inode via `rename()`:

- **Intra-isolate (`AsyncMutex` + `_SharedLockSlot`):** Serializes concurrent operations on a handle and coordinates multiple handles in the same isolate via a canonical-path registry before touching OS `FileLock`s.
  - **POSIX `fcntl` warning:** OS `fcntl` byte-range locks are process-wide per `(pid, inode)`. Always keep all access to a container file on **one owner isolate per process** (or separate OS processes), because closing any duplicate descriptor in the same OS process drops `fcntl` locks held by that process.
- **`AdjacentLockStrategy` (default for `openFile`):** Places `<canonicalPath>.lock` beside the container file (symlinks resolved). The location depends **only on the container path**, so every peer locks the same file regardless of `TMPDIR`, user, sandbox, or service environment, and the lock inode never changes across compactions. Read-only handles open an existing lock file without write access.
- **`TempDirLockStrategy` (opt-in):** Places a hash-named lock file in `lockDirectory` (default `Directory.systemTemp/walpack_locks/`) to keep the container directory strictly single-file. **All peers must resolve the same lock directory**; processes with different `TMPDIR` values would lock different files and silently lose mutual exclusion, so pass an explicit shared `lockDirectory`.
- **Generation Tracking (`GenerationAwareLockStrategy`):** Lock files persist the 8-byte `generation` at offset `0` using a non-blocking `lockSync` fast path (falling back to async `raf.lock` only on contention).
- **Windows File Handles (`keepHandleOpen`):** Defaults to `false` on Windows (`true` on POSIX) so `IoStorageBackend` releases the OS descriptor between calls and external `compact()` `rename()` calls do not hit sharing violations. Because such a backend (a `TransientHandleStorageBackend`) always sees the newest file, every read re-checks the lock-file generation and re-syncs after an external compaction instead of resolving stale offsets.
- **`NoLockStrategy`:** Zero-lock fast path for in-memory, Web/WASM, or strictly single-owner exclusive disk containers.

---

## 4. Incremental `sync()`, `WalPackLimits`, and Crash Recovery

- **Incremental `sync()`:** Each handle tracks `(generation, walEndOffset, lastSeq)`. Under `GenerationAwareLockStrategy`, `sync()` checks the lock-file generation without reopening data descriptors when unchanged, seeks straight to `walEndOffset`, and applies only trailing WAL frames (`SyncAppended` / `SyncUpToDate`). If `fileLength < _walEndOffset` unexpectedly, `_syncLocked` forces a descriptor reopen before failing.
- **Bounded Decoding (`WalPackLimits`):** Caps Base TOC sizes, entry counts, key/value lengths, WAL header sizes, frame payload sizes, raw chunk lengths, Base Index sizes, and bounded streaming `ZLibChunkCodec` output (protecting against decompression bombs) before large allocations occur.
- **Write-time limits:** A commit whose encoded frame would exceed `maxFramePayloadBytes` / `maxIndexHeaderBytes` is rejected with `ArgumentError` before any byte is written, so no acknowledged commit can be discarded by the scanner on the next open.
- **Rollback & Recovery:** Failed `writeSegmentsAt` / `flush` calls inside a live commit trigger immediate best-effort `truncate(_walEndOffset)` rollback. Unclean tails left after sudden power loss are bounded-scanned and truncated cleanly on writable open.
- **Torn tail vs. mid-WAL corruption:** A failing frame is treated as a torn tail only if no intact later frame exists (the scanner searches the remaining bytes for a CRC-valid header with a plausible following `seq`). Damage followed by intact frames, CRC-valid frames that cannot be decoded (unknown flags/type, values outside the JS 53-bit range on Web), and frames above the reader's limits are reported as corruption: writable opens throw `WalPackCorruptException` instead of truncating, while `readOnly` opens serve the intact prefix and expose the damage via `WalPack.walCorruption`.
- **Directory durability:** On POSIX, `IoStorageBackend` fsyncs the parent directory (via a tiny libc FFI binding, best-effort) after creating a container and after the compaction `rename()`, so neither a new container nor a compaction can be rolled back by power loss after success was reported. Compaction also preserves the container's permission bits, replaces the real file behind a symlink, and sweeps `*.compact.<pid>.<n>.tmp` files orphaned by crashes.

---

## 5. Custom `StorageBackend`

Targeting Web OPFS, IndexedDB, encrypted block stores, or test fault injection only requires implementing the 8 methods of [`StorageBackend`](../lib/src/backend/storage_backend.dart) (and optionally `FastCopyStorageBackend` for pass-through compaction). Wrapping any backend in `FaultInjectionBackend` provides deterministic crash simulation (`failAfterBytesInNextWrite`, `failOnFlush`, `failBeforeAtomicSwap`).
