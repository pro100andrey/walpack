/// Current binary format version (`1`).
const walPackFormatVersion = 1;

/// Fixed byte length of the container Superblock at file offset `0`.
const superblockSize = 64;

/// Fixed byte length of a WAL CommitFrame header.
const frameHeaderSize = 24;

/// Fixed byte length of a WAL CommitFrame trailer.
const frameTrailerSize = 8;

/// Frame type for an atomic batch of ops, chunk puts, and chunk deletes.
const frameTypeTxBatch = 1;

/// WAL frame flag indicating the frame contains one or more operations.
const int frameFlagHasOps = 1 << 0;

/// WAL frame flag indicating the frame contains one or more chunk puts.
const int frameFlagHasPuts = 1 << 1;

/// WAL frame flag indicating the frame contains one or more chunk deletes.
const int frameFlagHasDeletes = 1 << 2;

/// WAL frame flag indicating the metadata section carries secondary index
/// updates for puts in this frame.
const int frameFlagHasIndexes = 1 << 3;

/// Bitmask of every frame flag understood by this format version.
const int frameFlagsKnownMask =
    frameFlagHasOps |
    frameFlagHasPuts |
    frameFlagHasDeletes |
    frameFlagHasIndexes;

/// Superblock flag indicating a Base Index section immediately follows the
/// Base TOC (`tocOffset + tocLength .. walStartOffset`).
const int superblockFlagHasBaseIndex = 1 << 0;

/// Bitmask of every superblock flag understood by this format version.
const int superblockFlagsKnownMask = superblockFlagHasBaseIndex;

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
