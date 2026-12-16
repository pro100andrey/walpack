# `walpack` Binary Format Specification (`WLPK` v2)

All multi-byte integers are encoded in **Little-Endian (LE)** byte order unless explicitly stated. Variable-length unsigned integers (`VarUint`) and strings (`VarString` = `VarUint byteLength` + UTF-8 bytes) follow [`pro_binary`](https://pub.dev/packages/pro_binary) conventions.

64-bit offsets, sequence numbers, and signed integer index values use `writeSafeUint64` / `readSafeUint64` and `writeSafeInt64` / `readSafeInt64`, producing an identical 8-byte LE wire representation across Native VM, AOT, WASM, and JavaScript. On JavaScript (`dart2js`) targets, values outside the IEEE-754 safe integer range (`-(2^53 - 1) .. 2^53 - 1`) throw `WalPackUnsupportedException` on read; writers can opt into enforcing the same 53-bit bound on every platform via `WalPackOptions(webSafeIntegers: true)`.

All keys, index names, and indexed string values MUST be well-formed UTF-16 strings without unpaired surrogates (`0xD800..0xDFFF`).

---

## 1. File Layout

```text
Offset 0
+-------------------------------------------------------------------+
| 1. Superblock (fixed 128 bytes)                                   |
+-------------------------------------------------------------------+
| 2. Immutable Chunk Region (offset 128 .. tocOffset, 8B aligned)   |
+-------------------------------------------------------------------+
| 3. Base TOC (tocOffset .. tocOffset + tocLength, sorted by key)   |
+-------------------------------------------------------------------+
| 4. Optional Base Index (indexOffset .. indexOffset + indexLength) |
+-------------------------------------------------------------------+
| 5. Optional Compatible Header Extensions (up to walStartOffset)   |
+-------------------------------------------------------------------+
| 6. Append-Only WAL Tail (walStartOffset .. EOF)                   |
|    [CommitFrame seq=baseSeq+1] [CommitFrame seq=baseSeq+2] ...    |
+-------------------------------------------------------------------+
```

---

## 2. Superblock (128 Bytes, Offset `0..127`)

| Offset | Size | Type | Field | Description |
| --- | --- | --- | --- | --- |
| `0` | 4 | `[u8; 4]` | `magic` | ASCII `"WLPK"` (`0x57 0x4C 0x50 0x4B`) |
| `4` | 2 | `u16` | `formatVersion` | Currently `2` |
| `6` | 2 | `u16` | `compatFlags` | Compatible feature bitmask. Bit 0: `hasBaseIndex` (`0x0001`). Unknown bits MAY be safely ignored by older readers. |
| `8` | 2 | `u16` | `incompatFlags` | Incompatible feature bitmask. Currently `0`; any unknown bit MUST cause readers to throw `WalPackUnsupportedException`. |
| `10` | 2 | `u16` | `reserved0` | Reserved, MUST be `0`. |
| `12` | 4 | `[u8; 4]` | `appId` | Optional 4 printable ASCII bytes (`0x00000000` if unset) |
| `16` | 8 | `u64` | `generation` | Compaction generation (`>= 1`) |
| `24` | 8 | `u64` | `tocOffset` | Start offset of Base TOC (`>= 128`, 8-byte aligned) |
| `32` | 4 | `u32` | `tocLength` | Byte length of Base TOC (`0` if empty) |
| `36` | 4 | `u32` | `tocCrc32` | CRC32-C of Base TOC bytes (`0` if `tocLength == 0`) |
| `40` | 4 | `u32` | `indexLength` | Explicit byte length of Base Index (`0` when `hasBaseIndex == 0`) |
| `44` | 4 | `u32` | `indexCrc32` | CRC32-C of Base Index bytes (`0` when `hasBaseIndex == 0`) |
| `48` | 8 | `u64` | `walStartOffset` | Start offset of the WAL tail (`>= tocOffset + tocLength + indexLength`) |
| `56` | 8 | `u64` | `baseSeq` | Highest transaction `seq` compacted into this snapshot (`0 .. 2^63 - 1`) |
| `64` | 4 | `u32` | `entryCount` | Number of `ChunkMeta` entries in Base TOC |
| `68` | 8 | `(u32, u32)` | `containerId` | 64-bit container identity (`lo`, `hi` LE); preserved across `compact()` (`0` only in pre-`0.4.0` files). |
| `76` | 8 | `(u32, u32)` | `snapshotId` | 64-bit snapshot identity (`lo`, `hi` LE); rotated on every `compact()` (`0` only in pre-`0.4.0` files). |
| `84` | 40 | `[u8; 40]` | `reserved` | Reserved for future extensions, MUST be zeroed when no unknown `compatFlags` are set |
| `124` | 4 | `u32` | `superblockCrc32` | CRC32-C over bytes `0..124` |

Structural invariants validated on open and `verifyIntegrity()`:
- `containerId` and `snapshotId` MUST either both be non-zero (`0.4.0+`) or both be zero (`0.3.0`).
- When `entryCount == 0`, `tocLength`, `hasBaseIndex`, `indexLength`, and `indexCrc32` MUST all be `0`.
- When `entryCount > 0`, `tocLength` MUST be `> 0`.
- When `hasBaseIndex == 0`, both `indexLength == 0` and `indexCrc32 == 0`.
- When `hasBaseIndex == 1`, `indexLength > 0`.
- When no unknown `compatFlags` are set, `walStartOffset == tocOffset + tocLength + indexLength` and bytes `84..124` MUST be zero. When unknown `compatFlags` are set, `walStartOffset >= tocOffset + tocLength + indexLength` is permitted so readers can skip compatible header extensions cleanly.

---

## 3. Immutable Chunk Region (`128 .. tocOffset`)

- Stores compacted chunk and blob payloads sequentially.
- Every payload begins on an **8-byte boundary** (`align8(offset)`), with zero-byte padding between records.
- Payloads inside this region are immutable until Copy-on-Write compaction writes a new generation; edits append new chunk versions to the WAL tail.

---

## 4. Base TOC (`tocOffset .. tocOffset + tocLength`)

Encodes `entryCount` sequential `ChunkMeta` records sorted in ascending **UTF-16 code-unit** `key` order (Dart `String.compareTo`; this differs from UTF-8 byte order when comparing `U+E000..U+FFFF` with characters above `U+FFFF`):

| Type | Field | Description |
| --- | --- | --- |
| `VarString` | `key` | Unique UTF-8 chunk key (`1..limits.maxKeyLength` UTF-16 code units, no unpaired surrogates) |
| `u8` | `kind` | Application chunk kind (`0` = data, `1` = blob, etc.) |
| `u8` | `codecId` | Codec ID (`0`=none, `1`=zlib, `2`=lz4, `128..255`=custom) |
| `u16` | `flags` | Bits `0..11`: application-defined chunk flags (`0..0x0FFF`). Bits `12..15` (`0xF000`): reserved system flags (any non-zero bit throws `WalPackUnsupportedException`). |
| `u64` | `offset` | Absolute file offset of stored bytes (`>= 128`) |
| `u32` | `storedLength` | Byte length on disk |
| `u32` | `rawLength` | Original uncompressed byte length |
| `u32` | `payloadCrc32` | CRC32-C of stored (compressed) bytes |
| `u32` | `contentHashLo` | Lower 32 bits of `ContentHash` (CRC32-C of raw bytes, or `0` when `computeContentHash: false`) |
| `u32` | `contentHashHi` | Upper 32 bits of `ContentHash` (seeded XXH32 of raw bytes, or `0` when `computeContentHash: false`) |

### 4.1 Optional Base Index (`tocOffset + tocLength .. + indexLength`)

Present when `Superblock.compatFlags & 0x0001 != 0` and protected end-to-end by `Superblock.indexCrc32`:
- `intIndexCount (VarUint)` + integer indexes:
  `name (VarString)`, `count (VarUint)`, followed by `count` pairs strictly sorted by `(value, tocEntries[chunkOrdinal].key)`: `(value: i64 LE, chunkOrdinal: u32 LE)`.
- `stringIndexCount (VarUint)` + string indexes:
  `name (VarString)`, `count (VarUint)`, followed by `count` pairs strictly sorted by `(value, tocEntries[chunkOrdinal].key)`: `(value: VarString, chunkOrdinal: u32 LE)`.

String `value`s and the tie-breaking keys use the same UTF-16 code-unit order as the Base TOC; non-Dart implementations MUST NOT compare raw UTF-8 bytes.

`chunkOrdinal` references the 0-based index inside the Base TOC, avoiding duplicated key strings on disk and enabling zero-sort binary search on cold open. Duplicate index names, out-of-range ordinals, unsorted pairs, and duplicate `chunkOrdinal` entries within a single index are rejected with `WalPackCorruptException`.

---

## 5. Append-Only WAL `CommitFrame`

Each atomic transaction appends one `CommitFrame`:

### 5.1 FrameHeader (24 Bytes)

| Offset | Size | Type | Field | Description |
| --- | --- | --- | --- | --- |
| `0` | 4 | `[u8; 4]` | `syncMagic` | ASCII `"PWAL"` (`0x50 0x57 0x41 0x4C`) |
| `4` | 1 | `u8` | `frameType` | `1` = `txBatch`; `0x80..0xFF` = **skippable frames** (`0x80` = built-in no-op/padding). Unknown non-skippable types throw `WalPackUnsupportedException`. |
| `5` | 1 | `u8` | `flags` | Compatible bits `0..4`: Bit 0 `hasOps`, Bit 1 `hasPuts`, Bit 2 `hasDeletes`, Bit 3 `hasIndexes`, Bit 4 `hasExtension`. Incompatible bits `5..7` (`0xE0`): any non-zero bit throws `WalPackUnsupportedException`. |
| `6` | 2 | `u16` | `itemCount` | Total ops + puts + deletes (clamped to `65535`; `0` for skippable frames) |
| `8` | 8 | `u64` | `seq` | Strictly monotonic sequence (`prevSeq + 1`) |
| `16` | 4 | `u32` | `payloadLen` | Byte length of Payload (`>= 8` for `txBatch`; `>= 0` for skippable frames) |
| `20` | 4 | `u32` | `headerCrc32` | CRC32-C over header bytes `0..20` |

### 5.2 Payload (`payloadLen` Bytes — Metadata-First Layout for `txBatch`)

```text
[indexLen: u32]
[metaCrc32: u32]        // CRC32-C over the exact indexLen-byte Metadata Section
[Metadata Section: indexLen bytes]
  opCount (VarUint) + opCount entries:
    opType (u16), codecId (u8), flags (u8),
    storedLen (u32), rawLen (u32), payloadCrc32 (u32), dataRelOffset (u32)
  putCount (VarUint) + putCount entries:
    key (VarString), kind (u8), codecId (u8), flags (u16; bits 12..15 reserved),
    storedLen (u32), rawLen (u32), payloadCrc32 (u32),
    contentHashLo (u32), contentHashHi (u32), dataRelOffset (u32)
  deleteCount (VarUint) + deleteCount keys (VarString)
  if (flags & hasIndexes):
    indexedPutCount (VarUint) + indexedPutCount entries:
      putOrdinal (VarUint),
      intCount (VarUint) + [name (VarString), value (i64 LE)],
      strCount (VarUint) + [name (VarString), value (VarString)]
  if (flags & hasExtension):
    extLen (VarUint) + [extLen opaque bytes skipped by v2.0 readers]
[Inline Data Section]
  op[0..N] stored bytes followed by put[0..M] stored bytes at exact `dataRelOffset`s
```

`dataRelOffset` is relative to the start of the Payload (`fileOffset = frameFileOffset + 24 + dataRelOffset`). Keeping metadata first with its own `metaCrc32` allows cold opens and WAL tail scans to skip multi-megabyte inline blobs (`> 64 KiB` unless trailing or full-verified) while **always** verifying metadata integrity on every frame. Every chunk and WAL op also carries its own `payloadCrc32`, verified on read when `verifyChecksumOnRead` is enabled.

For **skippable frames** (`frameType & 0x80 != 0`), readers verify `headerCrc32`, `commitMagic`, and `payloadCrc32`, advance `seq`, and ignore the payload bytes.

### 5.3 FrameTrailer (8 Bytes)

| Offset | Size | Type | Field | Description |
| --- | --- | --- | --- | --- |
| `0` | 4 | `u32` | `payloadCrc32` | CRC32-C over the entire `payloadLen`-byte Payload |
| `4` | 4 | `[u8; 4]` | `commitMagic` | ASCII `"COMT"` (`0x43 0x4F 0x4D 0x54`) |

---

## 6. Sidecar Lock File Layout (`.lock`, 32 Bytes)

Multi-process file locks (`AdjacentLockStrategy` / `TempDirLockStrategy`) store a strict 32-byte two-phase compaction generation and snapshot identity record at offset `0` (shorter files are treated as uninitialized):

| Offset | Size | Type | Field | Description |
| --- | --- | --- | --- | --- |
| `0` | 8 | `u64` | `committedGen` | Last completed compaction generation |
| `8` | 8 | `u64` | `pendingGen` | Target generation during an active compaction swap (`committedGen + 1` before `rename()`, reset to `committedGen` after `rename()`) |
| `16` | 8 | `(u32, u32)` | `containerId` | Container identity (`lo`, `hi` LE) |
| `24` | 8 | `(u32, u32)` | `snapshotId` | Snapshot identity (`lo`, `hi` LE; zeroed during `onBeforeSwap`, populated on `onAfterSwap`) |

If a writer crashes between writing `[G, G+1, cid, 0]` and completing `rename()` / updating `[G+1, G+1, cid, newSid]`, readers observing `pendingGen != committedGen` unconditionally reopen the data file and inspect its on-disk Superblock without caching the lock state, and the next writer heals the lock file back to the live Superblock state.

---

## 7. Integrity & Defensive Limits (`WalPackLimits`)

- **CRC32-C:** Castagnoli polynomial (`0x82F63B78`, initial `0xFFFFFFFF`, final XOR `0xFFFFFFFF`).
- **Torn Tail Healing & Sealed Tail Quarantine:** If EOF occurs mid-frame, or `headerCrc32` or `commitMagic` is missing/invalid on the trailing frame and **no intact frame follows it**, scanning stops at `validEndOffset` and writable opens truncate cleanly back to `validEndOffset`. If the trailing frame has an intact `FrameHeader` and `COMT` trailer yet fails `payloadCrc32` or `metaCrc32` (power loss or bit rot), writable opens with `autoRecoverTornTail: true` copy the cut bytes to `<path>.torn.<seq>` before truncating.
- **Mid-WAL Corruption & Future-Version Protection:** A failing frame followed by **any** intact later frame (including frames of future/unsupported `frameType` or incompatible flags), an intact header with an unexpected `seq`, a CRC-valid frame whose metadata cannot be decoded, or a frame above the reader's limits is classified as **corruption** and is never truncated. Unknown incompatible flags/frame types or JS 53-bit overflows throw `WalPackUnsupportedException` without truncating.
- **Header validation order:** Readers verify `headerCrc32` before interpreting any header field, so garbage bytes are always classified as a damaged header.
- **Writer limits:** Writers enforce `maxEntryCount`, `maxFramePayloadBytes` (and `0xFFFFFFFF`), `maxIndexHeaderBytes`, `maxChunkRawBytes`, and `maxKeyLength` before writing, and `compact()` enforces `maxEntryCount`, `maxTocBytes`, and `maxBaseIndexBytes` before `atomicReplace`.
- **`WalPackLimits.standard()` defaults:**

| Limit Field | Default | Enforced Where |
| --- | --- | --- |
| `maxTocBytes` | `64 MiB` (`67,108,864`) | Superblock open, `compact()`, `sync()`, `verifyIntegrity()` |
| `maxEntryCount` | `1,000,000` | `commit()`, `compact()`, Superblock open, `decodeToc`, `decodeBaseIndex`, `verifyIntegrity()` |
| `maxFramePayloadBytes` | `257 MiB` (`269,484,032`) | `CommitBuilder`, `putChunk`, `appendOp`, `commit()`, WAL frame scanning (`scanWalTail`) |
| `maxChunkRawBytes` | `256 MiB` (`268,435,456`) | `CommitBuilder`, `CompactBuilder`, `appendOp`, TOC/WAL decode, reads |
| `maxKeyLength` | `4,096` UTF-16 units | `readBoundedVarString`, `CommitBuilder`, `CompactBuilder`, `decodeBaseIndex` |
| `maxIndexHeaderBytes` | `16 MiB` (`16,777,216`) | `commit()`, `appendOp()`, WAL frame metadata `indexLen` bounds check |
| `maxBaseIndexBytes` | `64 MiB` (`67,108,864`) | `compact()`, Base Index decode, open, `sync()`, `verifyIntegrity()` |

Additional structural checks in `decodeToc`:
- Duplicate chunk keys inside a Base TOC throw `WalPackCorruptException`.
- Every `ChunkMeta` byte span `[offset, offset + storedLength)` must reside strictly within `[128, expectedTocOffset]`.
- Reserved chunk flag bits (`flags & 0xF000 != 0`) throw `WalPackUnsupportedException`.
