## 0.1.0

- Initial release of `walpack`: single-file binary container (`WLPK` v1) with
  immutable chunked snapshot storage, append-only CRC32-C Write-Ahead Log
  (WAL), and Copy-on-Write (CoW) compaction (`atomicReplace` + `rename()`).
- High-throughput pure-Dart primitives built on `pro_binary`:
  - Slicing-by-8 CRC32-C and 32-bit stripe XXH32 integrity checks.
  - Pure-Dart LZ4 block codec (L1 hash table + native-word fast-loop decoder)
    plus native `ZLibChunkCodec` via conditional IO import.
  - Scatter-gather commit frames (`writeView` + `takeChunks()`) and a
    zero-builder `appendOp()` / `appendOpWith()` fast path.
  - `IoStorageBackend` with cursor tracking (`_knownPos`), `IoMode`
    (`hybrid` / `sync` / `async`), Windows transient-handle support
    (`keepHandleOpen`), and 512 KiB `FastCopyStorageBackend.copyRangeTo`
    pass-through compaction.
- Production hardening & cross-process coordination:
  - `WalPackLimits` bounded decoding and structural TOC/WAL validation
    (duplicate keys, `[64, tocOffset]` range checks, bounded strings/frames).
  - Live partial-write rollback (`truncate(_walEndOffset)`) on failed commits.
  - Optimistic Concurrency Control (`expectedSeq` -> `CommitConflict`) and
    `GenerationAwareLockStrategy` (`TempDirLockStrategy`,
    `AdjacentLockStrategy`) with 8-byte lock-file generation tracking.
  - Pluggable `StorageBackend` (native file I/O, Web/WASM `MemoryStorageBackend`,
    `FaultInjectionBackend`), verified across unit/fuzz/oracle/interop/Node.js
    suites.
