## 0.4.0

External file replacement/rollback detection, hybrid native live `watch()`,
dynamic symlink lock rebinding, and 64-bit container/snapshot identity inside
`WLPK` v2 (`walPackFormatVersion = 2`).

- **Breaking:** `WLPK` v2 (`walPackFormatVersion = 2`) header & lock layout:
  - `containerId` (bytes `68..76`, preserved across `compact()`) and
    `snapshotId` (bytes `76..84`, rotated on every `compact()`) are now stored
    directly in the 128-byte `Superblock` (`compatFlags` stays `0` on unindexed
    containers). Existing `0.3.0` containers (zeroed `68..84`) still open
    cleanly and receive a permanent `containerId` on first `compact()`, while
    legacy 64-byte `WLPK` v1 files continue to throw
    `WalPackUnsupportedVersionException(1, 2)`; however, older `0.3.0` readers
    cannot open `0.4.0` containers.
  - Removed the legacy `Superblock.flags` alias.
  - Sidecar `.lock` files use a strict 32-byte layout
    `[committedGen, pendingGen, containerId, snapshotId]` (zero per-call
    allocations; shorter lock files are treated as uninitialized and healed to
    32 bytes on the next writable open/commit/compact).
- **Breaking:** Replaced `GenerationAwareLockStrategy` and
  `TwoPhaseGenerationLockStrategy` with a single `SnapshotIdentityLockStrategy`
  (`LockSnapshotState`).
- **Container & Snapshot Identity (`WalPackId`):**
  - Added lossless 64-bit `WalPackId` (`lo`, `hi` `uint32` halves for VM/WASM/JS
    parity) exported from `package:walpack/walpack.dart`.
  - Added `WalPack.containerId`, `WalPack.snapshotId`, and optional
    `WalPackStats.containerId` / `WalPackStats.snapshotId`.
- **External Replacement, Recreation & WAL Rollback Detection:**
  - Added `PathIdentityStorageBackend` (`PathIdentityStatus`,
    `acknowledgePathIdentity`) with zero-allocation `statx(2)` (Linux/Android)
    and 64-bit `stat(2)`/`lstat(2)` (Darwin) FFI checks (`FileStat` fallback on
    Windows / legacy kernels).
  - Eliminated phantom 0-byte `O_CREAT` file creation on `reopen()` and closed
    the 0-byte initialization race in `WalPack.open()` by creating new
    containers atomically inside `withExclusiveLock`.
  - `_syncLocked()` compares full `Superblock` metadata, detects WAL shrink
    rollbacks (`git restore` / backup copy) via `loadFullFromBackend()` instead
    of throwing a false `Container shrank unexpectedly`, and checks the tail
    frame header/trailer (`WalFrame.payloadCrc32`) to catch same-length in-place
    WAL branch divergence.
  - Revalidates POSIX reads whenever `_pendingFullReload` is set (after an
    `ENOENT` window or mid-copy failure) so cached/lazy reads never use stale
    offsets or cache entries.
  - `AdjacentLockStrategy` and `TempDirLockStrategy` dynamically re-resolve
    symlink targets (including ancestor directory and dangling symlinks) before
    acquiring locks, preventing split-brain locking after `ln -sfn` symlink
    retargeting with zero overhead on regular files.
  - Added `wasReplaced` flag (default `false`) on `SyncCompacted` and
    `CommitConflict`, and `expectedSeq` / `expectedContainerId` OCC guards on
    `WalPack.compact()`.
  - Fixed stale transient-handle (`keepHandleOpen: false` / `SharedMemoryStorage`)
    batch reads and `commitWithRetry` when replacements reuse `generation` and
    `lastSeq` via monotonic `ContainerState.epoch`.
  - Hardened `flush()` (with `flushOnCommit: false`) to fail with
    `WalPackNotFoundException` / `WalPackConflictException` on deleted or
    externally replaced files (while succeeding cleanly when a cooperating peer
    compacted the committed write), and hardened `close()` to skip flushing
    deleted/replaced files cleanly.
- **Hybrid Live `WalPack.watch()`:**
  - Added `WatchableStorageBackend` and native `Directory.watch` integration in
    `IoStorageBackend` (filtering strictly by target/symlink basename and
    ignoring compaction/backup/torn temp files) with automatic fallback to
    `interval` polling, burst coalescing without dropping trailing events, and
    `ignoreMissing` / `useFileSystemEvents` options.

## 0.3.0

New binary format (`WLPK` v2) and a second audit pass. Containers written by
0.2.x cannot be opened; see **Breaking**.

- **Breaking:** Binary format `WLPK` v2 (`walPackFormatVersion = 2`). 0.2.x
  (`WLPK` v1) containers are rejected with
  `WalPackUnsupportedVersionException`.
  - 128-byte superblock with `compatFlags` / `incompatFlags` and reserved
    zero bytes for forward-compatible evolution.
  - Frame metadata and every op payload carry their own CRC32-C, so metadata
    of large frames and op payloads are verified on read.
  - Skippable frame types (`frameType & 0x80`) and frame metadata extensions.
  - Lock files hold a `[committedGen, pendingGen]` pair (two-phase
    compaction swap).
- **Breaking:** `ChunkMeta.flags` bits `0xF000` are reserved; application
  flags are limited to `0..maxChunkFlags` (`0x0FFF`).
- **Breaking:** New `WalPackUnsupportedException` (superclass of
  `WalPackUnsupportedVersionException`) replaces `WalPackCorruptException` for
  unknown `incompatFlags`, reserved chunk flags, unknown non-skippable frame
  types, and 64-bit integers beyond JS 53-bit precision on Web.
- **Breaking:** Keys, index names, and string index values with unpaired
  UTF-16 surrogates throw `ArgumentError` (they were stored as `U+FFFD`,
  which could make a compacted container unopenable).
- **Breaking:** `putChunk`, `putChunkWith`, `appendOp`, and `appendOpWith`
  report validation errors as failed `Future`s instead of throwing
  synchronously.

Data safety:

- A crash or error around the compaction `rename()` no longer leaves peers
  writing to the replaced file or the handle using stale offsets; a handle
  that cannot reconcile with the disk is poisoned.
- `compact()` checks `maxEntryCount`, `maxTocBytes`, and `maxBaseIndexBytes`
  before replacing the file, and `commit()` checks `maxEntryCount`, so neither
  can produce a container that fails to open.
- Reusing a buffer within one transaction can no longer silently lose the
  commit: payloads up to 4 KiB are copied, and larger borrowed ones are
  re-checked and throw `StateError` before anything is written.
- A final frame that was completely written but fails its CRC (power loss can
  produce this as well as bit rot) is copied to `<path>.torn.<seq>` before the
  tail is truncated (`WalPackStats.quarantinedTailPath` /
  `quarantinedTornBytes`).
- A put or op too large to fit in a WAL frame even alone is rejected with
  `ArgumentError` when queued (it used to fail at frame build with a
  misleading "split the transaction" message).
- `readOps()` verifies op CRCs when `verifyChecksumOnRead` is on,
  `compact(retainOpsAfterSeq:)` verifies retained ops, and
  `verifyIntegrity()` rebuilds the live chunk map from disk.
- Decoding is stricter: `decodeToc` rejects every duplicate key (a repeat
  that was also the first out-of-order key slipped through),
  `decodeSuperblock` requires a printable ASCII `appId`, and a frame
  `seq >= 2^63` on the VM is reported as corrupt.
- `Lz4BlockCodec.decode` rejects claimed sizes above the LZ4 expansion bound
  before allocating.
- Every builder method throws `StateError` once the callback has returned,
  including `putBlobIfAbsent` and the `*With` variants (before `encode` runs).

Multi-process and I/O:

- `watch()` reports external changes even when a `commit()`, `compact()`,
  `sync()`, or read picked them up first.
- `readChunk()` / `readChunkWith()` on transient-handle backends (Windows
  default `keepHandleOpen: false`) revalidate before serving cached values.
- Torn or corrupt tails left on disk are not rescanned on every `sync()` /
  `watch()` tick and no longer inflate `stats.recoveredTornBytes`; a commit
  over a synced torn tail truncates the leftover bytes.
- Lock errors other than contention (`ENOLCK`, `EBADF`, `EOPNOTSUPP`, ...)
  fail immediately with `WalPackLockException` instead of waiting for
  `lockTimeout`.
- `IoStorageBackend` is safe for concurrent calls.
- POSIX: compaction, quarantine, and backup temp files are created `0600`
  (`O_CREAT | O_EXCL`, never following symlinks) before data is written;
  orphaned `*.compact.<pid>.<n>.tmp` files are swept only when `<pid>` is dead
  and the file has been idle for 10 minutes. macOS/iOS flush with
  `F_FULLFSYNC`.

Performance:

- Reads run concurrently (a reader-writer lock replaces the engine mutex),
  and compression and hashing run outside the exclusive lock.
- Key and secondary indexes no longer rebuild their base on queries
  interleaved with writes.

New APIs:

- `WalPack.flush()`; `commit(flush: true)` with nothing to write now flushes
  earlier buffered writes.
- `WalPackOptions.webSafeIntegers` (enforce JS 53-bit integer bounds on all
  platforms), `WalPackOptions.computeContentHash` (skip XXH32 hashing when
  `skipIfUnchanged` is not used), and `WalPackOptions.copyWith()`.
- `CommitResult.seq`, `CommitResult.requireCommitted()`, and
  `CommitResult.throwIfConflict()`.
- `MemoryStorageBackend.simulateCrash(keepUnflushedBytes:, random:)` for
  partial-tail crash simulation.
- `AtomicSwapLifecycleBackend`, `QuarantineStorageBackend`, and
  `TwoPhaseGenerationLockStrategy` interfaces for custom backends and locks.

Behavior changes:

- The default `maxFramePayloadBytes` is 257 MiB (was 256 MiB), so a chunk or
  op of exactly `maxChunkRawBytes` fits in a frame.

## 0.2.0

Audit fixes. Several items change behavior; see **Breaking**.

- **Breaking:** `WalPack.openFile` now defaults to `AdjacentLockStrategy`
  (`<path>.lock` next to the container). The old default,
  `TempDirLockStrategy`, chose its lock directory from `XDG_RUNTIME_DIR` /
  `TMPDIR`, so processes with different environments could lock different
  files and lose writes. `TempDirLockStrategy` no longer reads
  `XDG_RUNTIME_DIR`; pass a shared `lockDirectory` when using it. Do not mix
  0.1.x and 0.2.x processes on the same container.
- **Breaking:** `commit()` / `compact(rewrite:)` reject `async` callbacks with
  `ArgumentError`, and builders throw `StateError` once the callback returned
  (previously operations after the first `await` were silently dropped).
- **Breaking:** Unknown superblock and WAL frame flag bits are rejected.
- Commits whose frame would exceed `maxFramePayloadBytes` /
  `maxIndexHeaderBytes` are rejected before writing (previously they were
  acknowledged and then truncated away on the next open).
- WAL recovery distinguishes a torn tail from mid-WAL corruption: damage
  followed by intact frames, undecodable CRC-valid frames (including JS
  53-bit overflows), and frames above the reader's limits are no longer
  truncated. Writable opens throw `WalPackCorruptException`; read-only opens
  serve the intact prefix and report `WalPack.walCorruption`.
- Frame headers are CRC-checked before any field is decoded (fixes a throw on
  Web for garbage headers).
- Automatic compaction failures no longer fail the already-durable commit;
  see `CommitCommitted.autoCompactionError`.
- `compact()` works on empty containers and after deleting every chunk.
- `verifyIntegrity()` reports sync failures instead of throwing.
- Reads on transient-handle backends (Windows default `keepHandleOpen:
  false`) re-sync after an external compaction instead of using stale offsets.
- POSIX: parent directory is fsynced after container creation and after the
  compaction rename; compaction preserves permission bits, follows symlinks,
  and sweeps orphaned `*.compact.*.tmp` files. Lock paths resolve symlinks to
  the file itself; read-only handles open existing lock files read-only and
  fall back to unlocked reads when the lock file cannot be created (e.g. a
  read-only directory). Directory fsync runs on a helper isolate unless
  `IoMode.sync` is used.
- Validation: superblock offsets/`baseSeq` bounds and entry invariants, TOC
  range overflow, duplicate put keys / index names inside a frame,
  `WalPackOptions` (`minCompressBytes`, `defaultCodecId`, compaction policy,
  limits).
- `stats` / `shouldCompact` no longer scan every chunk on each commit.
- `MemoryStorageBackend`: empty writes no longer extend the buffer; new
  `trackDurability` / `simulateCrash()` model unflushed data loss.
  `FaultInjectionBackend` gains truncate, read, and post-swap faults.
- LZ4 decoder accepts the reference encoding of empty input (`0x00`).
- `WalPack.inMemory` closes its backend when opening fails; ownership rules
  for `WalPack.open` are documented.

Performance:

- Secondary and primary-key indexes merge their overlay geometrically:
  bulk inserts and WAL replay are amortized O(1) per key instead of
  O(N / 256) (e.g. 200k indexed puts: 49.8 s -> 5.2 s; single indexed commit
  on a 205k base: 219 us -> 26 us).
- `decodeBaseIndex` avoids per-chunk map copies (~2.4x faster cold open of
  indexed snapshots).
- Compaction batches small pass-through chunks into coalesced reads and
  vectored writes while keeping key order and byte-identical output (~4x
  faster for 200k small chunks).

New APIs:

- `WalPack.watch()` stream of external changes; `commitWithRetry(read,
  write)` optimistic read-modify-write with `WalPackConflictException`.
- `copyTo(StorageBackend)`, `exportBytes()`, and `backupToFile(path)`
  (`walpack_io`) for consistent copies of a live container.
- `CommitBuilder.deletePrefix` / `deleteRange`; `skipIfUnchanged:` on
  `putChunk` / `putChunkWith`;
  `startAfter` pagination for `keysWithPrefix` / `readPrefix`.
- `WalPackOptions.lockTimeout` (and `timeout:` on the file lock strategies).
- `package:walpack/testing.dart` with `SharedMemoryStorage` for multi-handle
  tests without files.

Behavior changes:

- Read results (`readChunk`, `readChunks`, `readPrefix`, `readChunkRaw`,
  `readOps`) are always read-only views.
- Deleting an absent key queues nothing (`CommitNoOp` when nothing else is
  queued).
- Synchronous accessors (`containsChunk`, `chunkMeta`, `chunkKeys`, `chunks`,
  `chunkCount`, index names, `stats`) throw `WalPackClosedException` after
  `close()`.
- `WalPackCorruptException` carries the file `path` when opened via
  `openFile`; `WalPackAppIdMismatchException.actual` is `null` (printed as
  `(none)`) for containers without an app id.

## 0.1.0

- Initial release of `walpack`: single-file binary container (`WLPK` v1) with
  immutable chunked snapshot storage, append-only CRC32-C Write-Ahead Log
  (WAL), and Copy-on-Write (CoW) compaction (`atomicReplace` + `rename()`).
- High-throughput pure-Dart primitives built on `pro_binary`:
  - Slicing-by-8 CRC32-C (including `crc32cCombine` GF(2) composition to
    eliminate duplicate chunk scans during WAL commits) and 32-bit stripe
    XXH32 integrity checks.
  - Pure-Dart LZ4 block codec (L1 hash table + exponential doubling match
    decoder + 64-bit fast-loop) plus native `ZLibChunkCodec`.
  - Scatter-gather commit frames (`writeView` + `takeChunks()`), a
    zero-builder `appendOp()` / `appendOpWith()` fast path, optional
    `readCacheBytes` LRU cache, and offset-sorted read-coalesced
    `readChunks()` batch reads.
  - Native sorted primary-key binary search (`keysWithPrefix`, `keysInRange`,
    `readPrefix`, `readRange`) and Snapshot+WAL `int`/`String` secondary indexes
    (`queryIntIndex`, `queryStringIndex`, `readIntIndex`, `readStringIndex`).
  - `IoStorageBackend` with lazy single open, dirty-tracked `close()`, cursor
    tracking (`_knownPos`), `IoMode` (`hybrid` with `<= 256 KiB` sync path /
    `sync` / `async`), Windows transient-handle support (`keepHandleOpen`),
    and 512 KiB `FastCopyStorageBackend.copyRangeTo` pass-through compaction.
- Production hardening & cross-process coordination:
  - `WalPackLimits` bounded decoding (including bounded chunked ZLib inflation
    against oversized/zip-bomb payloads) and structural TOC/Base Index/WAL
    validation (duplicate keys, duplicate index ordinals, `[64, tocOffset]`
    range checks, bounded strings/frames).
  - Isolated `MemoryStorageBackend.readAt` copies, strict bounds validation
    across storage backends, canonicalized `AdjacentLockStrategy`, and
    synchronized lock-registry cleanup.
  - Live partial-write rollback (`truncate(_walEndOffset)`) on failed commits.
  - Optimistic Concurrency Control (`expectedSeq` -> `CommitConflict`) and
    `GenerationAwareLockStrategy` (`TempDirLockStrategy`,
    `AdjacentLockStrategy`) with 8-byte lock-file generation tracking.
  - Pluggable `StorageBackend` (native file I/O, Web/WASM `MemoryStorageBackend`,
    `FaultInjectionBackend`), verified across unit/fuzz/oracle/interop/Node.js
    suites.
