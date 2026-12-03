@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/src/format/constants.dart';
import 'package:walpack/src/format/toc.dart';
import 'package:walpack/src/format/wal_frame.dart';
import 'package:walpack/src/io/posix_fs.dart';
import 'package:walpack/walpack.dart';
import 'package:walpack/walpack_io.dart';

Uint8List _utf8(String text) => Uint8List.fromList(utf8.encode(text));

Uint8List _bytes(int length, int fill) =>
    Uint8List(length)..fillRange(0, length, fill);

final class _ReadCountingBackend implements StorageBackend {
  _ReadCountingBackend(this.inner);

  final MemoryStorageBackend inner;
  var readCount = 0;

  @override
  Future<int> length() => inner.length();

  @override
  Future<Uint8List> readAt(int offset, int length) {
    readCount++;
    return inner.readAt(offset, length);
  }

  @override
  Future<void> writeSegmentsAt(int offset, List<Uint8List> segments) =>
      inner.writeSegmentsAt(offset, segments);

  @override
  Future<void> truncate(int newLength) => inner.truncate(newLength);

  @override
  Future<void> flush() => inner.flush();

  @override
  Future<void> atomicReplace(
    Future<void> Function(StorageBackend temp) buildTemp,
  ) => inner.atomicReplace(buildTemp);

  @override
  Future<void> reopen() => inner.reopen();

  @override
  Future<void> close() => inner.close();
}

/// A container with one commit per key `k0..k{count-1}`.
Future<({Uint8List bytes, List<WalFrame> frames})> _packWithFrames(
  int count,
) async {
  final backend = MemoryStorageBackend();
  final pack = await WalPack.open(backend: backend);
  for (var i = 0; i < count; i++) {
    await pack.putChunk('k$i', _utf8('value-$i'));
  }
  final frames = await pack.readWalFrames();
  final bytes = backend.toBytes();
  await pack.close();
  return (bytes: bytes, frames: frames);
}

/// A CRC-valid `txBatch` frame header carrying a raw 64-bit [seqLo]/[seqHi].
Uint8List _frameHeader({
  required int seqLo,
  required int seqHi,
  int payloadLen = frameMetaPrefixSize,
}) {
  final header = Uint8List(frameHeaderSize);
  final data = ByteData.sublistView(header);
  header
    ..[0] = walHeaderMagic0
    ..[1] = walHeaderMagic1
    ..[2] = walHeaderMagic2
    ..[3] = walHeaderMagic3
    ..[4] = frameTypeTxBatch;
  data
    ..setUint32(8, seqLo, Endian.little)
    ..setUint32(12, seqHi, Endian.little)
    ..setUint32(16, payloadLen, Endian.little)
    ..setUint32(20, crc32c(header, 0, 20), Endian.little);
  return header;
}

void main() {
  group('Entries that cannot fit in a WAL frame', () {
    const frameLimit = 4096;
    const limits = WalPackLimits(
      maxFramePayloadBytes: frameLimit,
      maxChunkRawBytes: frameLimit,
    );

    test(
      'a put is rejected when queued, exactly at the frame boundary',
      () async {
        const key = 'ключ/😀';
        const indexData = ChunkIndexData(
          intIndexes: {'n': 1 << 40},
          stringIndexes: {'tag': 'значение'},
        );
        final fits =
            frameLimit -
            frameMetaPrefixSize -
            singlePutFrameIndexLen(key, indexData);

        final pack = await WalPack.inMemory(
          options: const WalPackOptions(limits: limits),
        );
        final committed = await pack.commit(
          (tx) => tx.putChunk(
            key,
            _bytes(fits, 7),
            codecId: codecIdNone,
            intIndexes: indexData.intIndexes,
            stringIndexes: indexData.stringIndexes,
          ),
        );
        expect(committed, isA<CommitCommitted>());

        await expectLater(
          pack.commit(
            (tx) => tx.putChunk(
              key,
              _bytes(fits + 1, 7),
              codecId: codecIdNone,
              intIndexes: indexData.intIndexes,
              stringIndexes: indexData.stringIndexes,
            ),
          ),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              allOf(contains('Chunk "$key"'), contains('maxFramePayloadBytes')),
            ),
          ),
        );
        expect(pack.lastSeq, 1);
        await pack.close();
      },
    );

    test(
      'an op is rejected when queued, exactly at the frame boundary',
      () async {
        const fits = frameLimit - frameMetaPrefixSize - singleOpFrameIndexLen;
        final pack = await WalPack.inMemory(
          options: const WalPackOptions(limits: limits),
        );
        await pack.appendOp(opType: 1, payload: _bytes(fits, 3));
        await expectLater(
          () => pack.appendOp(opType: 1, payload: _bytes(fits + 1, 3)),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              allOf(contains('Op payload'), contains('maxFramePayloadBytes')),
            ),
          ),
        );
        await expectLater(
          pack.commit(
            (tx) => tx.appendOp(opType: 1, payload: _bytes(fits + 1, 3)),
          ),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              contains('Op payload'),
            ),
          ),
        );
        expect(pack.lastSeq, 1);
        await pack.close();
      },
    );

    test('compaction overrides are not bound by the WAL frame limit', () async {
      final pack = await WalPack.inMemory(
        options: const WalPackOptions(limits: limits),
      );
      await pack.compact(
        rewrite: (b) =>
            b.putChunk('big', _bytes(frameLimit, 9), codecId: codecIdNone),
      );
      expect(await pack.readChunk('big'), _bytes(frameLimit, 9));
      await pack.close();
    });

    test('default limits leave frame headroom above maxChunkRawBytes', () {
      const defaults = WalPackLimits.standard();
      expect(
        defaults.maxFramePayloadBytes - defaults.maxChunkRawBytes,
        greaterThanOrEqualTo(1 << 20),
      );
      expect(
        const WalPackLimits().maxFramePayloadBytes,
        defaults.maxFramePayloadBytes,
      );
    });
  });

  test(
    'decodeToc rejects a repeat that is also the first out-of-order key',
    () {
      ChunkMeta meta(String key) => ChunkMeta(
        key: key,
        kind: chunkKindData,
        codecId: codecIdNone,
        flags: 0,
        offset: superblockSize,
        storedLength: 1,
        rawLength: 1,
        payloadCrc32: 0,
        contentHash: ContentHash.zero,
        isInWal: false,
      );

      final toc = encodeToc([meta('a'), meta('b'), meta('a')]);
      expect(
        () => decodeToc(toc, 3),
        throwsA(
          isA<WalPackCorruptException>().having(
            (e) => e.message,
            'message',
            contains('Duplicate key "a"'),
          ),
        ),
      );
    },
  );

  test(
    'transient-handle readChunk/readChunkWith revalidate before cache hits',
    () async {
      final dir = Directory.systemTemp.createTempSync('wpk_cache_reval_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/t.wpk';

      final writer = await WalPack.openFile(path);
      await writer.putChunk('p/1', _utf8('gen1'));

      final reader = await WalPack.open(
        backend: await IoStorageBackend.open(
          path,
          createIfMissing: false,
          readOnly: true,
          keepHandleOpen: false,
        ),
        options: WalPackOptions(
          readOnly: true,
          readCacheBytes: 1 << 20,
          lockStrategy: AdjacentLockStrategy(path, readOnly: true),
        ),
      );
      expect(await reader.readChunk('p/1'), _utf8('gen1')); // cached

      // A peer rewrites p/1 without advancing seq.
      await writer.compact(
        rewrite: (b) => b.putChunk('p/1', _utf8('gen2')),
      );
      expect(await reader.readChunk('p/1'), _utf8('gen2'));

      await writer.compact(
        rewrite: (b) => b.putChunk('p/1', _utf8('gen3')),
      );
      expect(
        await reader.readChunkWith('p/1', (r) => r.readBytes(4)),
        _utf8('gen3'),
      );

      await reader.close();
      await writer.close();
    },
  );

  test('sealed builders throw before running encode callbacks', () async {
    final pack = await WalPack.inMemory();
    await pack.putChunk('exists', _utf8('x'));

    late CommitBuilder saved;
    await pack.commit((tx) {
      saved = tx;
      tx.putChunk('new', _utf8('y'));
    });

    var encodeCalls = 0;
    expect(() => saved.putBlobIfAbsent('exists', _utf8('z')), throwsStateError);
    expect(() => saved.putBlobIfAbsent('absent', _utf8('z')), throwsStateError);
    expect(
      () => saved.putChunkWith('k', (_) => encodeCalls++),
      throwsStateError,
    );
    expect(
      () => saved.appendOpWith(opType: 1, encode: (_) => encodeCalls++),
      throwsStateError,
    );

    late CompactBuilder savedCompact;
    await pack.compact(rewrite: (b) => savedCompact = b);
    expect(
      () => savedCompact.putChunkWith('k', (_) => encodeCalls++),
      throwsStateError,
    );

    expect(encodeCalls, 0);
    await pack.close();
  });

  group('Frame header seq >= 2^63 on the VM', () {
    test('is corrupt, not "unsupported on JS"', () {
      final header = tryParseFrameHeader(
        _frameHeader(seqLo: 0xFFFFFFFF, seqHi: 0xFFFFFFFF),
      )!;
      expect(header.seqExceedsPlatformRange, isFalse);
      expect(unsupportedFrameHeaderReason(header), isNull);
      expect(validateFrameHeader(header), contains('invalid seq'));
    });

    test(
      'a trailing frame with such a seq refuses writable open as corrupt',
      () async {
        final (:bytes, frames: _) = await _packWithFrames(2);
        final damaged = Uint8List.fromList([
          ...bytes,
          ..._frameHeader(seqLo: 0xFFFFFFFF, seqHi: 0xFFFFFFFF),
          ...Uint8List(16),
        ]);
        await expectLater(
          WalPack.inMemory(initialBytes: damaged),
          throwsA(
            isA<WalPackCorruptException>().having(
              (e) => e.message,
              'message',
              contains('invalid seq'),
            ),
          ),
        );
      },
    );
  });

  test(
    'directory/fd sync survives the helper isolate being killed',
    () async {
      final dir = Directory.systemTemp.createTempSync('wpk_sync_worker_');
      addTearDown(() => dir.deleteSync(recursive: true));
      const timeout = Duration(seconds: 10);

      await PosixFs.syncDirectoryAsync(dir.path).timeout(timeout);
      await PosixFs.debugKillSyncWorker();
      // Let the exit notification arrive, then sync again: must respawn
      // instead of waiting forever on the dead worker.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await PosixFs.syncDirectoryAsync(dir.path).timeout(timeout);

      // Kill while a request may be in flight: it must still complete.
      final inFlight = PosixFs.syncDirectoryAsync(dir.path);
      await PosixFs.debugKillSyncWorker();
      await inFlight.timeout(timeout);
      await PosixFs.syncDirectoryAsync(dir.path).timeout(timeout);
    },
    testOn: 'linux || mac-os',
  );

  test(
    'compaction keeps a recently written temp even if its PID looks dead',
    () async {
      final dir = Directory.systemTemp.createTempSync('wpk_sweep_grace_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/c.wpk';
      final pack = await WalPack.openFile(path);
      await pack.putChunk('a', _utf8('v1'));

      // Owned by a PID outside this namespace/host: looks dead, still written.
      final freshTmp = File('$path.compact.99999999.0.tmp')
        ..writeAsStringSync('in progress');
      final orphanTmp = File('$path.compact.99999999.1.tmp')
        ..writeAsStringSync('orphan')
        ..setLastModifiedSync(
          DateTime.now().subtract(const Duration(hours: 1)),
        );

      await pack.compact();
      expect(freshTmp.existsSync(), isTrue);
      expect(orphanTmp.existsSync(), isFalse);
      await pack.close();
    },
    testOn: 'linux || mac-os',
  );

  test(
    'watch() on a corrupt read-only handle does not rescan the tail',
    () async {
      final (:bytes, :frames) = await _packWithFrames(5);
      final victim = frames[1];
      bytes[victim.fileOffset + victim.frameLength - 12] ^= 0x01;

      final backend = _ReadCountingBackend(
        MemoryStorageBackend.fromBytes(bytes),
      );
      final pack = await WalPack.open(
        backend: backend,
        options: const WalPackOptions(readOnly: true),
      );
      expect(pack.walCorruption, isNotNull);

      Future<int> readsDuringWatch() async {
        final before = backend.readCount;
        final subscription = pack
            .watch(interval: const Duration(milliseconds: 10))
            .listen((_) {});
        await Future<void>.delayed(const Duration(milliseconds: 150));
        await subscription.cancel();
        return backend.readCount - before;
      }

      // Tail cached by open().
      expect(await readsDuringWatch(), 0);
      // Tail cached again by an explicit sync() rescan.
      await pack.sync();
      expect(await readsDuringWatch(), 0);
      await pack.close();
    },
  );
}
