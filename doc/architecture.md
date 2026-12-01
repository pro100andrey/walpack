# `walpack` Architecture

`walpack` is a pure-Dart, single-file container engine designed around a clean separation of concerns so every layer stays small, testable, and portable across Dart VM, AOT CLI binaries, Flutter Desktop/Mobile, and Web/WASM.

## Layer Stack

```text
+-------------------------------------------------------------------+
| Domain Layer (e.g. picaso_storage, app caches, asset packs)       |
|   Encodes pages, node graphs, tokens, ops via pro_binary          |
+-------------------------------------------------------------------+
| WalPack Engine (`lib/src/engine/`)                                |
|   WalPack facade, CommitBuilder, Compactor, WalScanner, Options   |
+-------------------------------------------------------------------+
| Wire Format & Integrity (`lib/src/format/`, `lib/src/integrity/`) |
|   Superblock (64B), Base TOC, Scatter-Gather WAL Frames,          |
|   CRC32-C (slicing-by-8), XXH32, ContentHash                      |
+-------------------------------------------------------------------+
| Codecs & Backends (`lib/src/codec/`, `lib/src/backend/`)          |
|   CodecRegistry (O(1) array), Lz4BlockCodec, ZLibChunkCodec,      |
|   StorageBackend (IoStorageBackend, MemoryStorageBackend, Fault)  |
+-------------------------------------------------------------------+
| `pro_binary` (`BinaryWriter`, `BinaryReader`, `BinaryWriterPool`) |
|   Zero-copy views, VarInt/VarString, random-access backpatching   |
+-------------------------------------------------------------------+
```

## Key Design Decisions

### 1. Immutable Snapshot + Append-Only WAL (O(1) Saves)
Instead of rewriting a multi-megabyte file on every edit or running full SQL B-Tree page writes:
- **Large reads stay lazy:** Opening a 50+ MiB container reads only the 64-byte Superblock, the compact Base TOC, and WAL frame headers/metadata sections. Large asset/page payloads (`> 64 KiB`) are skipped via `seek` until requested by `readChunk(key)`.
- **Incremental writes stay O(1):** Every commit appends one self-contained, CRC32-C-sealed `CommitFrame` to EOF. Unrelated snapshot pages are never touched.

### 2. Scatter-Gather Zero-Copy & Fast Paths (`pro_binary` + `IoMode`)
During multi-item transaction serialization (`buildCommitFrameSegments`):
1. Fixed-size metadata fields reserve `dataRelOffset` placeholders, then backpatch exact payload offsets using `pro_binary`'s random-access `setUint32` in a single pass.
2. Large chunk/blob payloads are attached using `BinaryWriter.writeView(...)` + `takeChunks()` — borrowed `Uint8List` buffers are never flattened into an extra intermediate allocation. Instead of scanning chunk payloads a second time for the frame trailer checksum, `crc32cCombine` algebraically folds each chunk's precomputed `payloadCrc32` into the frame CRC accumulator in $O(\log n)$ GF(2) steps.
3. For single-delta appends (`appendOp` / `appendOpWith`), `buildSingleOpFrameBytes` bypasses `CommitBuilder` map/list allocations and encodes directly into one pooled `BinaryWriter` buffer.
4. On native disk (`IoStorageBackend`):
   - `_knownPos` tracks the file descriptor cursor to elide redundant `setPosition` syscalls during sequential WAL appends and streamed reads.
   - `IoStorageBackend.open` opens lazily on the first locked access, avoiding wasted open/reopen pairs, while `close()` skips `flush()` when no buffered writes occurred.
   - `IoMode.hybrid` (default) executes small/medium reads and writes (`<= 256 KiB`) plus synchronous descriptor opens/closes on the calling isolate to avoid Dart VM I/O thread-pool roundtrips while delegating large transfers and `flush()` cleanly (or opt into `IoMode.sync` / `IoMode.async`).
   - Small adjacent write segments (`<= 4 KiB`) coalesce into a staging buffer while large payloads write directly from their source view.
   - `FastCopyStorageBackend.copyRangeTo` streams unchanged chunks during compaction through a reusable 512 KiB pass-through buffer.
   - Optional `readCacheBytes` adds an LRU read cache (unmodifiable views invalidated on writes, `sync()`, and `compact()`), and `readChunks(keys)` fetches batches sorted by offset and coalesced into contiguous spans (`<= 4 KiB` gap / `<= 256 KiB` span) under one shared lock.
5. **Sorted Key Binary Search & Native Secondary Indexes (`SortedKeyIndex` + `SecondaryIndexStore`):**
   - `compact()` emits Base TOC entries sorted by primary key alongside a compact, ordinal-keyed, pre-sorted Base Index section (`int` and UTF-8 `String` indexes, protected by `Superblock.indexCrc32`).
   - Live WAL commits attach per-put index deltas in frame metadata (with zero overhead when unused) and update an in-memory sorted-base + pending-overlay LSM index, enabling $O(\log N + K)$ `keysWithPrefix`, `keysInRange`, `queryIntIndex`, `queryStringIndex`, `readPrefix`, `readRange`, `readIntIndex`, and `readStringIndex`.

### 3. Multi-Process Coordination (`AsyncMutex` + `GenerationAwareLockStrategy`)
Sharing a single `.wpk` file across independent OS processes (e.g. GUI Editor + CLI + MCP agent) requires surviving `rename()` inode swaps during compaction:
- **In-process:** `AsyncMutex` serializes operations per `WalPack` handle, and native file-lock strategies additionally share an isolate-wide mutex per canonical lock path so multiple handles within one isolate obey strict FIFO ordering under POSIX `fcntl`. Keep access on one owning isolate per process (or in separate OS processes) because closing any duplicate descriptor in a process releases POSIX `fcntl` locks held by that process.
- **Cross-process:**
  - `TempDirLockStrategy` (default for `openFile`) creates a tiny lock file in `$XDG_RUNTIME_DIR/walpack_locks/` (or `Directory.systemTemp`). The project directory contains **only** the single `.wpk` container file, and the lock inode never changes when `compact()` replaces the container file via `rename()`.
  - `AdjacentLockStrategy` places `<file>.lock` alongside the container for shared/network filesystems.
  - Both file-lock strategies implement `GenerationAwareLockStrategy`, storing the 8-byte compaction `generation` directly inside the lock file and using a non-blocking `lockSync` fast path (falling back to async `raf.lock` on contention).
  - On Windows (`keepHandleOpen: false` by default), `IoStorageBackend` closes data descriptors between operations so external `compact()` `rename()` calls do not hit sharing violations; callers still use `sync()` after external compactions.
  - `NoLockStrategy` removes locking overhead for single-owner in-memory/Web or exclusive disk containers.

### 4. Incremental `sync()`, `WalPackLimits`, and Recovery
Each handle remembers `(generation, walEndOffset, lastSeq)`:
- On `sync()` (or `commit(expectedSeq: ...)`), `GenerationAwareLockStrategy` readers inspect the lock-file generation without reopening data descriptors unless `generation` actually changed (`SyncCompacted`). When unchanged, `sync()` checks EOF length and seeks directly to `walEndOffset` (`SyncAppended` or `SyncUpToDate`). If `fileLength < _walEndOffset` unexpectedly, `_syncLocked` forces a descriptor reopen before declaring corruption.
- `WalPackLimits` caps TOC sizes, entry counts, key lengths, WAL metadata headers, frame payloads, and uncompressed chunk sizes (`WalPackLimits.standard()`), rejecting duplicate keys and out-of-range TOC chunk spans before large buffer allocations.
- Failed `writeSegmentsAt` / `flush` writes inside a live commit trigger immediate best-effort `truncate(_walEndOffset)` rollback so subsequent commits in the same process stay on clean byte boundaries, while pure `dart:io` relies on `flush()` prior to atomic `rename()` (without OS-specific `fsync(dirfd)` unless provided by a custom backend).
- Callers passing `expectedSeq` receive `CommitConflict(missingFrames, wasCompacted)` without losing external edits or corrupting the file.

### 5. Deterministic Fault Injection & Custom Backends
All disk I/O passes through `StorageBackend`. Custom targets (such as Web OPFS / IndexedDB, encrypted virtual blocks, or `MemoryStorageBackend` + `FaultInjectionBackend`) require only implementing 8 simple methods.
