/// Native `dart:io` storage backends, ZLib codec, and multi-process file-lock
/// strategies for `walpack`.
library;

export 'src/io/io_native.dart'
    show
        AdjacentLockStrategy,
        IoMode,
        IoStorageBackend,
        TempDirLockStrategy,
        WalPackFileBackup;
export 'src/io/platform_codecs_io.dart' show ZLibChunkCodec;
