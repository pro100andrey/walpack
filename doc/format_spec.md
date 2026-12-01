# `walpack` Binary Format Specification (`WLPK` v1)

All multi-byte integers are encoded in **Little-Endian (LE)** byte order unless explicitly stated. Variable-length unsigned integers (`VarUint`) and strings (`VarString` = `VarUint byteLength` + UTF-8 bytes) follow [`pro_binary`](https://pub.dev/packages/pro_binary) conventions.

64-bit offsets, sequence numbers, and signed integer index values use `writeSafeUint64` / `readSafeUint64` and `writeSafeInt64` / `readSafeInt64`, producing an identical 8-byte LE wire representation across Native VM, AOT, WASM, and JavaScript (enforcing IEEE-754 53-bit safe integer bounds on JS targets).

---

## 1. File Layout

```text
Offset 0
+-------------------------------------------------------------------+
| 1. Superblock (fixed 64 bytes)                                    |
+-------------------------------------------------------------------+
| 2. Immutable Chunk Region (offset 64 .. tocOffset, 8B aligned)    |
+-------------------------------------------------------------------+
| 3. Base TOC (tocOffset .. tocOffset + tocLength, sorted by key)   |
+-------------------------------------------------------------------+
| 4. Optional Base Index (indexOffset .. walStartOffset, CRC-sealed)|
+-------------------------------------------------------------------+
| 5. Append-Only WAL Tail (walStartOffset .. EOF)                   |
|    [CommitFrame seq=baseSeq+1] [CommitFrame seq=baseSeq+2] ...    |
+-------------------------------------------------------------------+
```

---

## 2. Superblock (64 Bytes, Offset `0..63`)

| Offset | Size | Type | Field | Description |
| --- | --- | --- | --- | --- |
| `0` | 4 | `[u8; 4]` | `magic` | ASCII `"WLPK"` (`0x57 0x4C 0x50 0x4B`) |
| `4` | 2 | `u16` | `formatVersion` | Currently `1` |
| `6` | 2 | `u16` | `flags` | Bit 0: `hasBaseIndex` (`1` when Base Index section is present). Other bits are reserved, MUST be `0`, and are rejected on open. |
| `8` | 4 | `[u8; 4]` | `appId` | Optional 4 printable ASCII bytes (`0x00000000` if unset) |
| `12` | 4 | `u32` | `indexCrc32` | CRC32-C of Base Index bytes (`0` when `hasBaseIndex == 0`) |
| `16` | 8 | `u64` | `generation` | Compaction generation (`>= 1`) |
| `24` | 8 | `u64` | `tocOffset` | Start offset of Base TOC (`>= 64`, 8-byte aligned) |
| `32` | 4 | `u32` | `tocLength` | Byte length of Base TOC (`0` if empty) |
| `36` | 4 | `u32` | `tocCrc32` | CRC32-C of Base TOC bytes (`0` if `tocLength == 0`) |
| `40` | 8 | `u64` | `walStartOffset` | Equal to `tocOffset + tocLength + baseIndexLength` |
| `48` | 8 | `u64` | `baseSeq` | Highest transaction `seq` compacted into this snapshot |
| `56` | 4 | `u32` | `entryCount` | Number of `ChunkMeta` entries in Base TOC |
| `60` | 4 | `u32` | `superblockCrc32` | CRC32-C over bytes `0..60` |

Structural invariants validated on open and `verifyIntegrity()`:
- When `entryCount == 0`, both `tocLength` and `hasBaseIndex` must be `0` and `walStartOffset == tocOffset`.
- When `entryCount > 0`, `tocLength` must be `> 0`.
- When `hasBaseIndex == 0`, `indexCrc32 == 0` and `walStartOffset == tocOffset + tocLength`.
- When `hasBaseIndex == 1`, `walStartOffset > tocOffset + tocLength`.

---

## 3. Immutable Chunk Region (`64 .. tocOffset`)

- Stores compacted chunk and blob payloads sequentially.
- Every payload begins on an **8-byte boundary** (`align8(offset)`), with zero-byte padding between records.
- Payloads inside this region are immutable until Copy-on-Write compaction writes a new generation; edits append new chunk versions to the WAL tail.

---

## 4. Base TOC (`tocOffset .. tocOffset + tocLength`)

Encodes `entryCount` sequential `ChunkMeta` records sorted in ascending UTF-16 code-unit `key` order:

| Type | Field | Description |
| --- | --- | --- |
| `VarString` | `key` | Unique UTF-8 chunk key (`1..limits.maxKeyLength` UTF-16 units) |
| `u8` | `kind` | Application chunk kind (`0` = data, `1` = blob, etc.) |
| `u8` | `codecId` | Codec ID (`0`=none, `1`=zlib, `2`=lz4, `128..255`=custom) |
| `u16` | `flags` | Application-defined chunk flags |
| `u64` | `offset` | Absolute file offset of stored bytes (`>= 64`) |
| `u32` | `storedLength` | Byte length on disk |
| `u32` | `rawLength` | Original uncompressed byte length |
| `u32` | `payloadCrc32` | CRC32-C of stored (compressed) bytes |
| `u32` | `contentHashLo` | Lower 32 bits of `ContentHash` (CRC32-C of raw bytes) |
| `u32` | `contentHashHi` | Upper 32 bits of `ContentHash` (seeded XXH32 of raw bytes) |

### 4.1 Optional Base Index (`tocOffset + tocLength .. walStartOffset`)

Present when `Superblock.flags & 0x01 != 0` and protected end-to-end by `Superblock.indexCrc32`:
- `intIndexCount (VarUint)` + integer indexes:
  `name (VarString)`, `count (VarUint)`, followed by `count` pairs strictly sorted by `(value, tocEntries[chunkOrdinal].key)`: `(value: i64 LE, chunkOrdinal: u32 LE)`.
- `stringIndexCount (VarUint)` + string indexes:
  `name (VarString)`, `count (VarUint)`, followed by `count` pairs strictly sorted by `(value, tocEntries[chunkOrdinal].key)`: `(value: VarString, chunkOrdinal: u32 LE)`.

`chunkOrdinal` references the 0-based index inside the Base TOC, avoiding duplicated key strings on disk and enabling zero-sort binary search on cold open. Duplicate index names, out-of-range ordinals, unsorted pairs, and duplicate `chunkOrdinal` entries within a single index are rejected with `WalPackCorruptException`.

---

## 5. Append-Only WAL `CommitFrame`

Each atomic transaction appends one `CommitFrame`:

### 5.1 FrameHeader (24 Bytes)

| Offset | Size | Type | Field | Description |
| --- | --- | --- | --- | --- |
| `0` | 4 | `[u8; 4]` | `syncMagic` | ASCII `"PWAL"` (`0x50 0x57 0x41 0x4C`) |
| `4` | 1 | `u8` | `frameType` | `1` = `txBatch` |
| `5` | 1 | `u8` | `flags` | Bit 0: `hasOps`, Bit 1: `hasPuts`, Bit 2: `hasDeletes`, Bit 3: `hasIndexes`. Bits 4-7 are reserved and MUST be `0`. |
| `6` | 2 | `u16` | `itemCount` | Total ops + puts + deletes (clamped to `65535`) |
| `8` | 8 | `u64` | `seq` | Strictly monotonic sequence (`prevSeq + 1`) |
| `16` | 4 | `u32` | `payloadLen` | Byte length of Payload (`>= 4`) |
| `20` | 4 | `u32` | `headerCrc32` | CRC32-C over header bytes `0..20` |

### 5.2 Payload (`payloadLen` Bytes — Metadata-First Layout)

```text
[indexLen: u32]
[Metadata Section: indexLen bytes]
  opCount (VarUint) + opCount entries:
    opType (u16), codecId (u8), flags (u8), storedLen (u32), rawLen (u32), dataRelOffset (u32)
  putCount (VarUint) + putCount entries:
    key (VarString), kind (u8), codecId (u8), flags (u16),
    storedLen (u32), rawLen (u32), payloadCrc32 (u32),
    contentHashLo (u32), contentHashHi (u32), dataRelOffset (u32)
  deleteCount (VarUint) + deleteCount keys (VarString)
  if (flags & hasIndexes):
    indexedPutCount (VarUint) + indexedPutCount entries:
      putOrdinal (VarUint),
      intCount (VarUint) + [name (VarString), value (i64 LE)],
      strCount (VarUint) + [name (VarString), value (VarString)]
[Inline Data Section]
  op[0..N] stored bytes followed by put[0..M] stored bytes at exact `dataRelOffset`s
```

`dataRelOffset` is relative to the start of the Payload (`fileOffset = frameFileOffset + 24 + dataRelOffset`). Keeping metadata first enables cold open and WAL tail scans to skip multi-megabyte inline blobs (`> 64 KiB` unless trailing or full-verified).

### 5.3 FrameTrailer (8 Bytes)

| Offset | Size | Type | Field | Description |
| --- | --- | --- | --- | --- |
| `0` | 4 | `u32` | `payloadCrc32` | CRC32-C over the entire `payloadLen`-byte Payload |
| `4` | 4 | `[u8; 4]` | `commitMagic` | ASCII `"COMT"` (`0x43 0x4F 0x4D 0x54`) |

---

## 6. Integrity & Defensive Limits (`WalPackLimits`)

- **CRC32-C:** Castagnoli polynomial (`0x82F63B78`, initial `0xFFFFFFFF`, final XOR `0xFFFFFFFF`).
- **Torn Tail Healing:** If EOF occurs mid-frame, or `headerCrc32`, `commitMagic`, or `payloadCrc32` fails on the trailing frame and **no intact frame follows it**, scanning stops at `validEndOffset` and writable opens truncate cleanly back to `validEndOffset`.
- **Mid-WAL Corruption:** A failing frame followed by an intact frame (magic + valid `headerCrc32` + plausible later `seq`), an intact header with an unexpected `seq`, unknown `frameType`/flag bits, a CRC-valid frame whose metadata cannot be decoded, or a frame above the reader's limits is corruption, not a torn tail. Readers MUST NOT truncate or overwrite past `validEndOffset` in that case; writable opens fail and read-only opens may expose the intact prefix.
- **Header validation order:** Readers verify `headerCrc32` before interpreting any header field, so garbage bytes are always classified as a damaged header.
- **Writer limits:** Writers MUST NOT emit a frame whose `payloadLen` exceeds `maxFramePayloadBytes` (and `0xFFFFFFFF`) or whose `indexLen` exceeds `maxIndexHeaderBytes`.
- **`WalPackLimits.standard()` defaults:**

| Limit Field | Default | Enforced Where |
| --- | --- | --- |
| `maxTocBytes` | `64 MiB` (`67,108,864`) | Superblock open, `sync()`, `verifyIntegrity()` |
| `maxEntryCount` | `1,000,000` | Superblock open, `decodeToc`, `decodeBaseIndex`, `verifyIntegrity()` |
| `maxFramePayloadBytes` | `256 MiB` (`268,435,456`) | WAL frame scanning (`scanWalTail`) |
| `maxChunkRawBytes` | `256 MiB` (`268,435,456`) | `CommitBuilder`, `CompactBuilder`, `appendOp`, TOC/WAL decode, reads |
| `maxKeyLength` | `4,096` UTF-16 units | `readBoundedVarString`, `CommitBuilder`, `CompactBuilder`, `decodeBaseIndex` |
| `maxIndexHeaderBytes` | `16 MiB` (`16,777,216`) | WAL frame metadata `indexLen` bounds check |
| `maxBaseIndexBytes` | `64 MiB` (`67,108,864`) | Base Index decode, open, `sync()`, `verifyIntegrity()` |

Additional structural checks in `decodeToc`:
- Duplicate chunk keys inside a Base TOC throw `WalPackCorruptException`.
- Every `ChunkMeta` byte span `[offset, offset + storedLength)` must reside strictly within `[64, expectedTocOffset]`.
