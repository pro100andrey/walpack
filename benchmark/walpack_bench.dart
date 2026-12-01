import 'dart:io';
import 'dart:typed_data';

import 'package:walpack/walpack.dart';

Uint8List _repeatingPage(int sizeBytes) {
  final buf = Uint8List(sizeBytes);
  for (var i = 0; i < sizeBytes; i++) {
    buf[i] = (i * 7 + (i >> 8)) & 0x3F;
  }
  return buf;
}

Future<double> _measureAsyncUs(
  int warmup,
  int iterations,
  Future<void> Function(int i) action,
) async {
  for (var i = 0; i < warmup; i++) {
    await action(i);
  }
  final sw = Stopwatch()..start();
  for (var i = 0; i < iterations; i++) {
    await action(i);
  }
  sw.stop();
  return sw.elapsedMicroseconds / iterations;
}

Future<void> _benchMemoryAndDisk() async {
  stdout.writeln('=== walpack Container End-to-End Benchmarks ===');

  // 1. Cold open of a 50 MiB container (50 x 1 MiB chunks + 10 WAL ops).
  final tempDir = Directory.systemTemp.createTempSync('walpack_bench_');
  try {
    final packPath = '${tempDir.path}/large_50mb.wpk';
    final writerPack = await WalPack.openFile(
      packPath,
      options: const WalPackOptions(
        appId: 'BNCH',
        defaultCodecId: codecIdNone,
        flushOnCommit: false,
      ),
    );
    final oneMbBlob = _repeatingPage(1024 * 1024);
    for (var i = 0; i < 50; i++) {
      await writerPack.putChunk(
        'asset/$i',
        oneMbBlob,
        codecId: codecIdNone,
        kind: chunkKindBlob,
      );
    }
    await writerPack.compact();
    for (var i = 0; i < 10; i++) {
      await writerPack.appendOp(
        opType: 1,
        payload: Uint8List(64),
      );
    }
    final totalFileBytes = writerPack.stats.totalBytes;
    await writerPack.close();

    final coldOpenUs = await _measureAsyncUs(2, 10, (_) async {
      final p = await WalPack.openFile(
        packPath,
        options: const WalPackOptions(readOnly: true),
      );
      await p.close();
    });
    final mibLabel = (totalFileBytes / (1024 * 1024)).toStringAsFixed(1);
    stdout.writeln(
      'Cold open 50 MiB disk pack ($mibLabel MiB): '
      '${(coldOpenUs / 1000.0).toStringAsFixed(3)} ms',
    );

    final readerPack = await WalPack.openFile(
      packPath,
      options: const WalPackOptions(readOnly: true),
    );
    final lazy1MbReadUs = await _measureAsyncUs(5, 50, (i) async {
      await readerPack.readChunk('asset/${i % 50}');
    });
    stdout.writeln(
      'Lazy disk chunk read (1 MiB, verified CRC32-C): '
      '${lazy1MbReadUs.toStringAsFixed(1)} us/op '
      '(${(1000000.0 / lazy1MbReadUs).toStringAsFixed(1)} MiB/s)',
    );
    await readerPack.close();

    // 2. Lazy 64 KiB LZ4 chunk read
    final lz4Page = _repeatingPage(64 * 1024);
    final memPack = await WalPack.inMemory();
    await memPack.putChunk('page/p1', lz4Page, codecId: codecIdLz4);
    await memPack.compact();
    final read64Lz4Us = await _measureAsyncUs(20, 200, (_) async {
      await memPack.readChunk('page/p1');
    });
    stdout.writeln(
      'In-memory 64 KiB LZ4 read + CRC32-C verify: '
      '${read64Lz4Us.toStringAsFixed(2)} us/op',
    );
    await memPack.close();

    // 3. WAL op append latency (buffered vs flushed, disk vs memory)
    final walMem = await WalPack.inMemory(
      options: const WalPackOptions(flushOnCommit: false),
    );
    final op64 = Uint8List(64);
    final appendMemUs = await _measureAsyncUs(50, 1000, (_) async {
      await walMem.appendOp(opType: 1, payload: op64);
    });
    stdout.writeln(
      'WAL 64B op append (MemoryStorageBackend): '
      '${appendMemUs.toStringAsFixed(2)} us/op',
    );
    await walMem.close();

    final diskNoLockPath = '${tempDir.path}/wal_nolock.wpk';
    final walDiskNoLock = await WalPack.openFile(
      diskNoLockPath,
      options: const WalPackOptions(
        flushOnCommit: false,
        lockStrategy: NoLockStrategy(),
      ),
    );
    final appendDiskSingleOwnerUs = await _measureAsyncUs(50, 1000, (_) async {
      await walDiskNoLock.appendOp(opType: 1, payload: op64);
    });
    stdout.writeln(
      'WAL 64B op append (Disk, flush=false, NoLock single-owner): '
      '${appendDiskSingleOwnerUs.toStringAsFixed(2)} us/op',
    );
    await walDiskNoLock.close();

    final diskWalPath = '${tempDir.path}/wal_append.wpk';
    final walDiskBuffered = await WalPack.openFile(
      diskWalPath,
      options: const WalPackOptions(flushOnCommit: false),
    );
    final appendDiskNoFlushUs = await _measureAsyncUs(20, 300, (_) async {
      await walDiskBuffered.appendOp(opType: 1, payload: op64);
    });
    stdout.writeln(
      'WAL 64B op append (Disk, flush=false, AdjacentLock): '
      '${appendDiskNoFlushUs.toStringAsFixed(2)} us/op',
    );

    final appendDiskFlushUs = await _measureAsyncUs(5, 50, (_) async {
      await walDiskBuffered.appendOp(opType: 1, payload: op64, flush: true);
    });
    stdout.writeln(
      'WAL 64B op append (Disk, flush=true / fsync): '
      '${appendDiskFlushUs.toStringAsFixed(1)} us/op',
    );
    await walDiskBuffered.close();

    // 4. Incremental sync() latency across two disk handles
    final syncA = await WalPack.openFile(
      diskWalPath,
      options: const WalPackOptions(flushOnCommit: false),
    );
    final syncB = await WalPack.openFile(
      diskWalPath,
      options: const WalPackOptions(readOnly: true),
    );
    final syncNoOpUs = await _measureAsyncUs(10, 200, (_) async {
      await syncB.sync();
    });
    final syncAppendUs = await _measureAsyncUs(10, 100, (_) async {
      await syncA.appendOp(opType: 2, payload: op64);
      await syncB.sync();
    });
    stdout
      ..writeln(
        'Multi-handle sync() (up-to-date check): '
        '${syncNoOpUs.toStringAsFixed(2)} us/op',
      )
      ..writeln(
        'Multi-handle sync() (append + incremental tail sync): '
        '${syncAppendUs.toStringAsFixed(2)} us/op',
      );
    await syncA.close();
    await syncB.close();

    // 5. CoW compaction throughput (25 MiB live chunks)
    final compactPath = '${tempDir.path}/compact_25mb.wpk';
    final compactPack = await WalPack.openFile(
      compactPath,
      options: const WalPackOptions(
        defaultCodecId: codecIdNone,
        flushOnCommit: false,
      ),
    );
    for (var i = 0; i < 25; i++) {
      await compactPack.putChunk('blob/$i', oneMbBlob, kind: chunkKindBlob);
    }
    final compactUs = await _measureAsyncUs(0, 1, (_) async {
      await compactPack.compact();
    });
    final compactMbPerSec = 25.0 / (compactUs / 1000000.0);
    stdout.writeln(
      'CoW compact (25 MiB raw pass-through stream + fsync + rename): '
      '${(compactUs / 1000.0).toStringAsFixed(2)} ms '
      '(${compactMbPerSec.toStringAsFixed(1)} MiB/s)',
    );
    await compactPack.close();
  } finally {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  }
}

Future<void> main() async {
  // Prevent unused warning on _measureUs if removed cleanly.
  await _benchMemoryAndDisk();
}
