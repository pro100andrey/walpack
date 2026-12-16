/// High-performance, crash-safe, single-file binary container with chunked
/// snapshot storage and an append-only CRC32-C Write-Ahead Log (WAL).
library;

export 'package:pro_binary/pro_binary.dart'
    show
        BinaryReader,
        BinaryReaderBytesString,
        BinaryReaderCore,
        BinaryReaderNumeric,
        BinaryReaderPosition,
        BinaryReaderRandomAccess,
        BinaryReaderVarInt,
        BinaryWriter,
        BinaryWriterBytesString,
        BinaryWriterCore,
        BinaryWriterNumeric,
        BinaryWriterPool,
        BinaryWriterPosition,
        BinaryWriterScatterGather,
        BinaryWriterVarInt,
        LengthEncoding;

export 'src/backend/memory_backend.dart';
export 'src/backend/storage_backend.dart';
export 'src/codec/chunk_codec.dart';
export 'src/codec/lz4_block_codec.dart';
export 'src/engine/commit_builder.dart'
    hide encodeChunkPut, encodeOpWrite, runSyncBuilderCallback;
export 'src/engine/options.dart';
export 'src/engine/results.dart';
export 'src/engine/walpack.dart';
export 'src/errors.dart';
export 'src/format/constants.dart'
    show chunkKindBlob, chunkKindData, maxChunkFlags, walPackFormatVersion;
export 'src/format/limits.dart';
export 'src/format/secondary_index.dart' show ChunkIndexData;
export 'src/format/toc.dart' show ChunkMeta;
export 'src/format/wal_frame.dart' show WalFrame, WalOp, WalOpMeta;
export 'src/integrity/content_hash.dart';
export 'src/integrity/crc32c.dart';
export 'src/integrity/walpack_id.dart';
export 'src/integrity/xxh32.dart';
