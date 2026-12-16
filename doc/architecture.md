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
|   WalPack facade, ContainerState, ContainerLoader, ChunkReader,   |
|   Verifier, CommitBuilder, Compactor, WalScanner, IndexStore      |
+-------------------------------------------------------------------+
| Wire Format & Integrity (`lib/src/format/`, `lib/src/integrity/`) |
|   Superblock (128B), Sorted Base TOC, Ordinal Base Index,         |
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
- **Lazy Cold Open:** Opening a container reads only the 128-byte Superblock, the compact Base TOC (+ optional Base Index), and WAL frame headers/metadata sections (verifying `metaCrc32` on every frame). Large chunks and WAL blobs (`> 64 KiB`) are skipped until requested via `readChunk()` / `readChunks()`.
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
- Live WAL mutations go into an in-memory overlay (a small pending buffer plus a sorted delta) that queries merge on the fly, so bulk inserts and interleaved write+query workloads never rebuild the sorted base; empty index names are pruned immediately.

### Read-Coalescing, LRU Cache & Native I/O (`IoStorageBackend`)
- **`readChunks(keys)`** (and `readPrefix`, `readRange`, `readIntIndex`, `readStringIndex`): deduplicates keys, resolves cache hits, sorts misses by file offset, and merges nearby spans (gap `<= 4 KiB`, span `<= 256 KiB`) into single contiguous `readAt()` transfers under one shared lock while preserving query key order.
- **`readCacheBytes` & `AsyncRwLock`:** Optional byte-bounded LRU cache storing isolated unmodifiable views, automatically invalidated on writes, `sync()`, and `compact()`. `WalPack` coordinates intra-isolate concurrency with a FIFO writer-preferring `AsyncRwLock`, allowing concurrent reads and lock-free cache hits even while `verifyIntegrity()` scans storage.
- **`IoStorageBackend`:**
  - Serializes `RandomAccessFile` operations internally, so concurrent calls (e.g. shared readers) are safe.
  - Opens file descriptors lazily on first locked I/O and tracks `_knownPos` to skip redundant `setPosition` syscalls.
  - `close()` skips redundant `flush()` when `_hasUnflushedWrites == false`.
  - `IoMode.hybrid` (default) executes `<= 256 KiB` transfers and descriptor open/close synchronously on the calling isolate to eliminate Dart VM thread-pool hops while keeping larger I/O and `flush()` async (`IoMode.sync` and `IoMode.async` are also available).
  - On macOS/iOS, `flush()` issues `fcntl(F_FULLFSYNC)` (plain `fsync` does not flush the drive cache there) on a background isolate.
  - Coalesces small adjacent write segments (`<= 4 KiB` up to `16 KiB`) into a reusable staging buffer while passing larger buffers directly.
  - Streams unchanged snapshot chunks during compaction through `FastCopyStorageBackend.copyRangeTo` (512 KiB buffer) without decompression or recompression.

---

## 3. Multi-Process Coordination (`AsyncRwLock` & `SnapshotIdentityLockStrategy`)

Sharing one `.wpk` file across multiple processes (e.g., GUI editor + background CLI/MCP agent) must remain safe even when `compact()` swaps the container inode via `rename()`:

- **Intra-isolate (`AsyncRwLock` + `_SharedLockSlot`):** Allows concurrent readers while serializing writers on a handle, and coordinates multiple handles in the same isolate via a canonical-path registry before touching OS `FileLock`s.
  - **POSIX `fcntl` warning:** OS `fcntl` byte-range locks are process-wide per `(pid, inode)`. Always keep all access to a container file on **one owner isolate per process** (or separate OS processes), because closing any duplicate descriptor in the same OS process drops `fcntl` locks held by that process.
- **`AdjacentLockStrategy` (default for `openFile`):** Places `<canonicalPath>.lock` beside the container file (symlinks resolved). The location depends **only on the container path**, so every peer locks the same file regardless of `TMPDIR`, user, sandbox, or service environment, and the lock inode never changes across compactions. Read-only handles open an existing lock file without write access.
- **`TempDirLockStrategy` (opt-in):** Places a hash-named lock file in `lockDirectory` (default `Directory.systemTemp/walpack_locks/`) to keep the container directory strictly single-file. **All peers must resolve the same lock directory**; processes with different `TMPDIR` values would lock different files and silently lose mutual exclusion, so pass an explicit shared `lockDirectory`.
- **Two-Phase Generation & Identity Tracking (`SnapshotIdentityLockStrategy`):** Lock files persist a strict 32-byte `[committedGen, pendingGen, containerId, snapshotId]` tuple at offset `0` using a non-blocking `lockSync` fast path (falling back to a blocking or timed wait only on contention; other OS errors such as `ENOLCK` fail immediately). Before `rename()`, compaction records `[G, G+1, cid, 0]`; right after `rename()`, it records `[G+1, G+1, cid, newSid]`. Peers seeing `pendingGen != committedGen` or a changed identity unconditionally reopen and inspect the disk superblock, preventing stale-inode writes and ABA generation bugs even across mid-swap crashes or external file recreations.
- **Path Identity & Hybrid Live Watch (`PathIdentityStorageBackend`, `WatchableStorageBackend`):** `IoStorageBackend` tracks `(dev, ino, size, mtime, ctime)` via zero-allocation `statx(2)` (Linux/Android) and 64-bit `stat(2)` (Darwin) so external `mv`, `rm + create`, `cp`, `git restore`, and symlink retargets are caught even when `.lock` is untouched and `generation`/`lastSeq` repeat. `WalPack.watch()` pairs native `Directory.watch` events (ignoring compaction/backup/torn temps) with a coalescing fallback timer and transient `ENOENT` tolerance (`ignoreMissing: true`).
- **Windows File Handles (`keepHandleOpen`):** Defaults to `false` on Windows (`true` on POSIX) so `IoStorageBackend` releases the OS descriptor between calls and external `compact()` `rename()` calls do not hit sharing violations. Because such a backend (a `TransientHandleStorageBackend`) always sees the newest file, every read re-checks the lock-file generation and re-syncs after an external compaction instead of resolving stale offsets.
- **`NoLockStrategy`:** Zero-lock fast path for in-memory, Web/WASM, or strictly single-owner exclusive disk containers.

---

## 4. Incremental `sync()`, `WalPackLimits`, and Crash Recovery

- **Incremental `sync()` & External Replacement/Rollback:** Each handle tracks `(superblock, walEndOffset, lastSeq, epoch)`. `sync()` checks path identity and the 32-byte lock state without reopening data descriptors when unchanged, seeks straight to `walEndOffset`, and applies only trailing WAL frames (`SyncAppended` / `SyncUpToDate`). On inode replacement, superblock change, valid WAL rollback (`fileLength < walEndOffset`), or same-length WAL tail divergence, `_syncLocked` reloads cleanly and reports `SyncCompacted(wasReplaced: ...)` (while real truncation corruption still throws `WalPackCorruptException`).
- **Bounded Decoding (`WalPackLimits`):** Caps Base TOC sizes, entry counts, key/value lengths, WAL header sizes, frame payload sizes, raw chunk lengths, Base Index sizes, and bounded streaming `ZLibChunkCodec` output (protecting against decompression bombs) before large allocations occur.
- **Write-time & compaction limits:** `commit()` enforces `maxEntryCount`, `maxFramePayloadBytes`, and `maxIndexHeaderBytes` before writing, and `compact()` validates `maxEntryCount`, `maxTocBytes`, and `maxBaseIndexBytes` before `atomicReplace`, so no acknowledged commit or compaction can produce an unopenable container.
- **Rollback, Recovery & Post-Swap Resilience:** Failed `writeSegmentsAt` / `flush` calls inside a live commit trigger immediate best-effort `truncate(_walEndOffset)` rollback. If a failure happens after `rename()` during compaction, `WalPack` immediately reopens and reloads from disk (or poisons the handle if reload also fails) so stale offsets can never overwrite the new file.
- **Torn tail vs. corruption:** A failing frame is truncated as a torn tail only if no intact frame follows it (frames of newer, unsupported types count as intact, so an older reader never truncates them). A complete final frame (intact header and `COMT` trailer) that fails its CRC — power loss or bit rot — is copied to `<path>.torn.<seq>` before truncation (`WalPackStats.quarantinedTailPath`). Damage followed by intact frames, and frames above the reader's limits, are `WalPackCorruptException`: writable opens refuse to truncate, `readOnly` opens expose `WalPack.walCorruption`. Unsupported features (unknown `incompatFlags` or frame types, reserved chunk flags, JS 53-bit overflow) throw `WalPackUnsupportedException`, also without truncating.
- **Directory durability & permissions:** On POSIX, `IoStorageBackend` creates compaction, quarantine, and backup temp files as `0600` (`O_CREAT | O_EXCL`, never following symlinks) before writing data, preserves the container's permission bits, replaces the real file behind a symlink, sweeps `*.compact.<pid>.<n>.tmp` orphans only when `<pid>` is dead and the file has been idle for 10 minutes, and fsyncs both the file and its parent directory.

---

## 5. Custom `StorageBackend`

Targeting Web OPFS, IndexedDB, encrypted block stores, or test fault injection only requires implementing the 8 methods of [`StorageBackend`](../lib/src/backend/storage_backend.dart) (and optionally `FastCopyStorageBackend` for pass-through compaction). Wrapping any backend in `FaultInjectionBackend` provides deterministic crash simulation (`failAfterBytesInNextWrite`, `failOnFlush`, `failBeforeAtomicSwap`).
