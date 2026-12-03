## 0.3.0

Pre-1.0 binary format upgrade (`WLPK` v2) and comprehensive audit fixes across
data safety, multi-process coordination, cross-platform portability, and
concurrency.

### Breaking

- **Binary format `WLPK` v2 (`walPackFormatVersion = 2`):**
  - Superblock expanded from 64 to **128 bytes** with split `compatFlags` /
    `incompatFlags`, explicit `indexLength`, and 56 reserved zero bytes for
    forward-compatible v2.x evolution.
  - WAL `txBatch` frames now begin with `[indexLen: u32, metaCrc32: u32]` so
    metadata is always CRC-verified even for `> 64 KiB` frames, and every WAL
    op carries its own `payloadCrc32`.
  - Added skippable WAL frames (`frameType & 0x80 != 0`) and compatible frame
    metadata extensions (`frameFlagHasExtension`).
  - Upper 4 bits of `ChunkMeta.flags` (`0xF000`) are now reserved for system
    use; application chunk flags are restricted to 12 bits (`0..maxChunkFlags`,
    `0x0FFF`).
  - Containers written by `0.2.x` (`WLPK` v1) are rejected with
    `WalPackUnsupportedVersionException` (a subclass of the new
    `WalPackUnsupportedException`).
- **Exception hierarchy:** Added `WalPackUnsupportedException` (superclass of
  `WalPackUnsupportedVersionException`). Reading 64-bit integers beyond JS
  53-bit precision on Web, unknown `incompatFlags`, reserved chunk flag bits,
  or unknown non-skippable frame types now throw `WalPackUnsupportedException`
  instead of `WalPackCorruptException`.
- **Unpaired UTF-16 surrogates rejected:** Chunk keys, deletes, index names,
  and string index values containing unpaired surrogates (`0xD800..0xDFFF`) now
  throw `ArgumentError` instead of silently collapsing to `U+FFFD`.
- **Note on `pro_binary` re-exports:** `package:walpack/walpack.dart` continues
  to re-export `pro_binary` readers/writers for convenience; future major
  versions of `pro_binary` will therefore be coordinated with `walpack` major
  releases.

### Data Safety & Correctness Fixes

- **Buffer reuse / mutation protection:** Uncompressed chunk and op payloads
  `<= 4 KiB` are copied automatically on `putChunk` / `appendOp`; borrowed
  uncompressed payloads `> 4 KiB` have their CRC32-C re-verified at frame
  assembly and throw `StateError` before any bytes touch storage if mutated.
- **Pre-write & pre-swap limits:** `commit()` now enforces
  `limits.maxEntryCount` before writing, and `compact()` validates
  `maxEntryCount`, `maxTocBytes`, and `maxBaseIndexBytes` before
  `atomicReplace` so an unopenable file can never replace the active container.
- **Post-swap compaction safety & two-phase `.lock` protocol:** Lock files now
  persist a 16-byte `[committedGen, pendingGen]` pair written before and after
  `rename()` via `AtomicSwapLifecycleBackend` /
  `TwoPhaseGenerationLockStrategy`. Peers never fall into stale-inode or ABA
  generation bugs if a crash happens around `rename()`, and a failure after
  `rename()` reconciles local state from disk (or poisons the handle cleanly).
- **Power-loss recovery & `<path>.torn.<seq>` quarantine:** A trailing WAL
  frame with intact header CRC and `COMT` trailer whose payload/metadata CRC
  fails (indistinguishable on disk between out-of-order power-loss page
  writeback and bit-rot) is preserved to `<path>.torn.<seq>` (reported in
  `WalPackStats.quarantinedTailPath` / `quarantinedTornBytes`) before
  truncating so writable opens still recover after power loss without silently
  discarding data; intact later frames (including future unsupported frame
  types) still prevent truncation as mid-WAL corruption.
- **Short legacy file detection:** Opening or syncing a `< 128`-byte `0.2.x`
  (`WLPK` v1) container checks magic and version before length so migration
  code receives `WalPackUnsupportedVersionException` rather than
  `WalPackCorruptException`.
- **Superblock strictness & retained-op compaction safety:** `decodeSuperblock`
  enforces zeroed `reserved0` and `68..123` reserved bytes (when no unknown
  `compatFlags` are set) plus printable ASCII `appId`, and
  `compact(retainOpsAfterSeq:)` verifies each retained op's CRC32-C before
  `atomicReplace`.
- **Torn tail tracking & truncation:** Repeated `sync()` / `watch()` ticks on
  an untruncated torn tail no longer accumulate `stats.recoveredTornBytes` or
  rescan unchanged bytes; committing a shorter frame over a previously synced
  torn tail truncates the leftover bytes.
- **`readOps()` & `verifyIntegrity()`:** `readOps()` verifies per-op CRC32-C
  when `verifyChecksumOnRead` is enabled; `verifyIntegrity()` reconstructs the
  live chunk map directly from disk (`Base TOC + WAL`) and verifies all op
  payloads and codecs.
- **POSIX security & durability:** Temp files created during `compact()`,
  quarantine, and `backupToFile()` are born with `0600` (`O_CREAT | O_EXCL |
  O_CLOEXEC`, never following dangling symlinks) and `0o777`-masked `chmod`
  before data is written; stale `*.compact.<pid>.<n>.tmp` files are swept only
  after confirming `<pid>` is dead (`ESRCH`) AND the file has not been written
  for 10 minutes (a peer in another PID namespace or on another NFS host can
  look dead while still compacting); macOS/iOS flushes reuse a companion
  descriptor and a lazy persistent sync isolate for `fcntl(F_FULLFSYNC)` with
  zero isolate spawns per commit. A failed spawn is retried and a sync isolate
  that dies is replaced, with any request in flight re-run on the calling
  isolate instead of hanging `flush()` / `compact()`.
- **OS lock error classification:** Non-contention `FileSystemException`s
  (`ENOLCK`, `EBADF`, `EOPNOTSUPP`, etc.) fail immediately with
  `WalPackLockException` instead of spinning until `lockTimeout`.
- **LZ4 pre-allocation guard:** `Lz4BlockCodec.decode` rejects inputs whose
  claimed `expectedRawLength` exceeds the theoretical LZ4 expansion bound
  (`src.length * 255`) before allocating.
- **Entries that can never fit a WAL frame:** A put or op whose stored payload
  plus its own frame metadata exceeds `maxFramePayloadBytes` (or whose
  metadata exceeds `maxIndexHeaderBytes`) is rejected with `ArgumentError`
  naming the entry when it is queued, instead of failing at frame build with
  "split the transaction". The default `maxFramePayloadBytes` is now 257 MiB
  so a chunk or op of exactly `maxChunkRawBytes` (256 MiB) stored uncompressed
  still fits. `compact(rewrite:)` overrides are not bound by the frame limit.
- **Duplicate TOC keys:** `decodeToc` now rejects a repeated key that is also
  the first out-of-order key (e.g. `a, b, a`), which previously slipped
  through the unsorted-TOC fallback.
- **Transient-handle cache hits:** `readChunk()` / `readChunkWith()` on
  transient-handle backends (Windows default `keepHandleOpen: false`) no
  longer serve a cached value before revalidating against a peer compaction.
- **Sealed builders:** `putBlobIfAbsent`, `putChunkWith`, `appendOpWith`, and
  `CompactBuilder.putChunkWith` throw `StateError` after the callback returned
  before checking keys or running `encode` (previously `putBlobIfAbsent`
  returned `false` for an existing key and the `*With` variants ran `encode`
  first).
- **Frame `seq >= 2^63` on the VM:** A CRC-valid header whose `seq` reads
  back negative is reported as corrupt instead of as "exceeds JavaScript
  53-bit range" (`WalPackUnsupportedException`).
- **Corrupt read-only tails:** A read-only handle stopped at mid-WAL
  corruption no longer rescans the rest of the file on every `watch()` tick.

### API, Concurrency & Performance

- **New APIs:**
  - `WalPack.flush()` explicit durability barrier (and `CommitNoOp` with
    `flush: true` now flushes prior buffered writes).
  - `WalPackOptions.webSafeIntegers` (enforce JS 53-bit integer bounds on all
    platforms), `WalPackOptions.computeContentHash` (opt out of XXH32 content
    hashing when `skipIfUnchanged` is unused), and `WalPackOptions.copyWith()`.
  - `CommitResult.seq`, `CommitResult.requireCommitted()`, and
    `CommitResult.throwIfConflict()`.
  - `MemoryStorageBackend.simulateCrash({int? keepUnflushedBytes, Random? random})`
    for partial-tail crash simulation.
- **`watch()` reliability:** `watch()` now forwards external `SyncAppended` /
  `SyncCompacted` events discovered during `commit()`, `compact()`, `sync()`,
  and read revalidation instead of missing them.
- **Reader-writer concurrency & `IoStorageBackend` safety:** Replaced the
  single engine mutex with `AsyncRwLock` (allowing concurrent reads and
  lock-free LRU cache hits during `verifyIntegrity()`), serialized
  `RandomAccessFile` access inside `IoStorageBackend` (fixing concurrent async
  reads in `IoMode.async` and large `IoMode.hybrid` reads), and moved
  compression/hashing out of exclusive locks in `putChunk` / `appendOp`.
- **Two-tier LSM index store:** `SortedKeyIndex` and `SecondaryIndexStore` now
  maintain `_base` + `_delta` + `_pending` with cached 3-way range merges so
  interleaved write+query workloads never trigger $O(N)$ base rebuilds.
- **Async error consistency:** `putChunk`, `putChunkWith`, `appendOp`, and
  `appendOpWith` consistently return rejected `Future`s on validation errors.
- **CI & Testing:** Added `dart test -p node` on all pure-Dart suites, a
  `dart2wasm` + Node.js runtime job, a `dart pub downgrade` job, a seeded
  decoder mutation fuzzer, and comprehensive regression tests.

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
