/// Current binary format version (`2`).
const walPackFormatVersion = 2;

/// Fixed byte length of the container Superblock at file offset `0`
/// (`WLPK` v2).
const superblockSize = 128;

/// Fixed byte length of a WAL CommitFrame header.
const frameHeaderSize = 24;

/// Fixed byte length of a WAL CommitFrame trailer.
const frameTrailerSize = 8;

/// Byte length of the `[indexLen: u32, metaCrc32: u32]` prefix at the start of
/// every `txBatch` WAL frame payload.
const frameMetaPrefixSize = 8;

/// Frame type for an atomic batch of ops, chunk puts, and chunk deletes.
const frameTypeTxBatch = 1;

/// High bit marking a skippable WAL frame type (`0x80..0xFF`).
///
/// Readers verify the header/trailer CRC, advance `seq`, and skip the payload
/// without failing when they do not recognize the specific subtype.
const frameTypeSkippableBit = 0x80;

/// Built-in skippable frame type carrying padding or opaque hints.
const frameTypeSkippableNoOp = 0x80;

/// WAL frame flag indicating the frame contains one or more operations.
const int frameFlagHasOps = 1 << 0;

/// WAL frame flag indicating the frame contains one or more chunk puts.
const int frameFlagHasPuts = 1 << 1;

/// WAL frame flag indicating the frame contains one or more chunk deletes.
const int frameFlagHasDeletes = 1 << 2;

/// WAL frame flag indicating the metadata section carries secondary index
/// updates for puts in this frame.
const int frameFlagHasIndexes = 1 << 3;

/// Compatible WAL frame flag indicating a length-delimited extension block
/// follows the standard metadata sections.
const int frameFlagHasExtension = 1 << 4;

/// Bitmask of compatible WAL frame flags understood by this version (`0..4`).
const int frameCompatFlagsMask =
    frameFlagHasOps |
    frameFlagHasPuts |
    frameFlagHasDeletes |
    frameFlagHasIndexes |
    frameFlagHasExtension;

/// Bitmask of incompatible WAL frame flags (`5..7`).
///
/// Any unknown bit set here causes readers to throw
/// `WalPackUnsupportedException` without truncating the frame.
const frameIncompatFlagsMask = 0xE0;

/// Bitmask of every frame flag understood by this format version.
const int frameFlagsKnownMask = frameCompatFlagsMask;

/// Superblock compatible flag indicating a Base Index section immediately
/// follows the Base TOC (`tocOffset + tocLength .. + indexLength`).
const int superblockFlagHasBaseIndex = 1 << 0;

/// Bitmask of compatible superblock flags understood by this version.
const int superblockCompatFlagsKnownMask = superblockFlagHasBaseIndex;

/// Bitmask of incompatible superblock flags understood by this version.
const superblockIncompatFlagsKnownMask = 0;

/// Bitmask of every superblock flag understood by this format version.
const int superblockFlagsKnownMask = superblockCompatFlagsKnownMask;

/// Maximum application-defined 12-bit value for `ChunkMeta.flags` (`0..4095`).
///
/// Bits `12..15` ([chunkSystemFlagsMask]) are reserved for `walpack` internal
/// flags in future format revisions.
const maxChunkFlags = 0x0FFF;

/// Reserved upper 4 bits of `ChunkMeta.flags` owned by `walpack`.
const chunkSystemFlagsMask = 0xF000;

/// Threshold (4 KiB) at or below which uncompressed payloads are copied on
/// `putChunk` / `appendOp` so caller buffer reuse cannot corrupt a commit.
const copyPayloadThreshold = 4096;

/// Default chunk kind for structured/typed domain data.
const chunkKindData = 0;

/// Chunk kind for raw binary assets/blobs (e.g. images, fonts).
const chunkKindBlob = 1;

/// Threshold (64 KiB) below which a WAL frame is read in a single I/O call.
const int inlineFrameReadThreshold = 64 * 1024;

/// Buffer size (64 KiB) used for streaming raw chunk copies during compaction.
const int streamingCopyBufferSize = 64 * 1024;

/// Superblock magic bytes (`WLPK`).
const superblockMagic0 = 0x57;
const superblockMagic1 = 0x4C;
const superblockMagic2 = 0x50;
const superblockMagic3 = 0x4B;

/// WAL frame header sync magic bytes (`PWAL`).
const walHeaderMagic0 = 0x50;
const walHeaderMagic1 = 0x57;
const walHeaderMagic2 = 0x41;
const walHeaderMagic3 = 0x4C;

/// WAL frame trailer commit magic bytes (`COMT`).
const walTrailerMagic0 = 0x43;
const walTrailerMagic1 = 0x4F;
const walTrailerMagic2 = 0x4D;
const walTrailerMagic3 = 0x54;

/// Rounds [offset] up to the nearest 8-byte boundary.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
int align8(int offset) => (offset + 7) & ~7;
