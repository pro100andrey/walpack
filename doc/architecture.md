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

### 2. Scatter-Gather Zero-Copy Write Path via `pro_binary`
During commit serialization (`buildCommitFrameSegments`):
1. Fixed-size metadata fields reserve `dataRelOffset` placeholders, then backpatch exact payload offsets using `pro_binary`'s random-access `setUint32` in a single pass.
2. Large chunk/blob payloads are attached using `BinaryWriter.writeView(...)` + `takeChunks()` — borrowed `Uint8List` buffers are never flattened into an extra intermediate allocation.
3. On native disk (`IoStorageBackend`), small header/index segments (`<= 4 KiB`) are coalesced into a single syscall buffer while payloads `> 4 KiB` write directly from their source view.

### 3. Multi-Process Coordination (`AsyncMutex` + `LockStrategy`)
Sharing a single `.wpk` file across independent OS processes (e.g. GUI Editor + CLI + MCP agent) requires surviving `rename()` inode swaps during compaction:
- **In-process:** `AsyncMutex` serializes operations per `WalPack` handle, and native file-lock strategies additionally share an isolate-wide mutex per canonical lock path so multiple handles within one isolate obey strict FIFO ordering under POSIX `fcntl`.
- **Cross-process:**
  - `TempDirLockStrategy` (default for `openFile`) creates a tiny 0-byte lock file in `$XDG_RUNTIME_DIR/walpack_locks/` (or `Directory.systemTemp`). The project directory contains **only** the single `.wpk` container file, and the lock inode never changes when `compact()` replaces the container file via `rename()`.
  - `AdjacentLockStrategy` places `<file>.lock` alongside the container for shared/network filesystems.
  - `NoLockStrategy` removes locking overhead for single-owner in-memory/Web containers.

### 4. Incremental `sync()` and Optimistic Concurrency Control (OCC)
Each handle remembers `(generation, walEndOffset, lastSeq)`:
- On `sync()` (or `commit(expectedSeq: ...)`), if `generation` matches on disk, `walpack` seeks directly to `walEndOffset` and parses **only** newly appended bytes (`SyncAppended`).
- If another process compacted the file (`generation != diskGeneration`), `walpack` reopens the new inode (`reopen()`) and reloads the compacted snapshot cleanly (`SyncCompacted`).
- Callers passing `expectedSeq` receive `CommitConflict(missingFrames, wasCompacted)` without losing external edits or corrupting the file.

### 5. Deterministic Fault Injection & Custom Backends
All disk I/O passes through `StorageBackend`. Custom targets (such as Web OPFS / IndexedDB, encrypted virtual blocks, or `MemoryStorageBackend` + `FaultInjectionBackend`) require only implementing 8 simple methods.
