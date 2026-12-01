## 0.1.0

- Initial release of `walpack`: single-file binary container with immutable
  chunked snapshot storage, append-only CRC32-C Write-Ahead Log (WAL),
  Copy-on-Write (CoW) compaction, scatter-gather zero-copy encoding via
  `pro_binary`, pure-Dart LZ4 block & native ZLib codecs, XXH32 + CRC32-C
  content hashing, optimistic concurrency control (`CommitConflict`), live
  multi-process `FileLock` synchronization (`TempDirLockStrategy`,
  `AdjacentLockStrategy`), and pluggable `StorageBackend` (native file I/O,
  in-memory, fault injection).
