import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/src/format/secondary_index.dart';
import 'package:walpack/src/format/superblock.dart';
import 'package:walpack/walpack.dart';

Uint8List _utf8(String text) => Uint8List.fromList(utf8.encode(text));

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

void main() {
  group('Sorted Key Binary Search & Native Secondary Indexes', () {
    test('keysWithPrefix and keysInRange track WAL puts, deletes, merges, '
        'and compaction', () async {
      final pack = await WalPack.inMemory();

      // Insert > 256 keys to exercise pending merge threshold cleanly.
      await pack.commit((tx) {
        for (var i = 0; i < 320; i++) {
          final bucket = (i % 10).toString().padLeft(2, '0');
          final id = i.toString().padLeft(4, '0');
          tx.putChunk('item/$bucket/$id', _utf8('v-$i'));
        }
      });

      expect(pack.keysWithPrefix('item/03/').length, 32);
      expect(
        pack.keysWithPrefix('item/03/', limit: 5),
        equals([
          'item/03/0003',
          'item/03/0013',
          'item/03/0023',
          'item/03/0033',
          'item/03/0043',
        ]),
      );

      final range = pack.keysInRange(
        start: 'item/04/0014',
        end: 'item/04/0044',
        includeEnd: true,
      );
      expect(
        range,
        equals([
          'item/04/0014',
          'item/04/0024',
          'item/04/0034',
          'item/04/0044',
        ]),
      );

      await pack.deleteChunk('item/04/0024');
      await pack.putChunk('item/04/0025', _utf8('live'));
      expect(
        pack.keysInRange(
          start: 'item/04/0014',
          end: 'item/04/0044',
          includeStart: false,
        ),
        equals(['item/04/0025', 'item/04/0034']),
      );

      final prefixMap = await pack.readPrefix('item/04/', limit: 3);
      expect(
        prefixMap.keys.toList(),
        equals(['item/04/0004', 'item/04/0014', 'item/04/0025']),
      );
      expect(prefixMap['item/04/0025'], equals(_utf8('live')));

      final rangeMap = await pack.readRange(
        start: 'item/04/0014',
        end: 'item/04/0034',
        includeEnd: true,
      );
      expect(
        rangeMap.keys.toList(),
        equals(['item/04/0014', 'item/04/0025', 'item/04/0034']),
      );

      // Compact writes sorted Base TOC; binary search remains consistent.
      await pack.compact();
      expect(pack.keysWithPrefix('item/04/').length, 32);
      await pack.close();
    });

    test('intIndexes and stringIndexes support updates, deletes, compact, '
        'rewrite, and reopen', () async {
      final backend = MemoryStorageBackend();
      final pack = await WalPack.open(backend: backend);

      // Cover negative, 0, JS 53-bit, composite ints, empty & UTF-8 strings.
      await pack.commit((tx) {
        tx
          ..putChunk(
            'row/a',
            _utf8('A'),
            intIndexes: const {
              'score': -9007199254740991,
              'cat_score': (7 << 20) | 960,
            },
            stringIndexes: const {'tag': 'alpha', 'empty': ''},
          )
          ..putChunk(
            'row/b',
            _utf8('B'),
            intIndexes: const {
              'score': 0,
              'cat_score': (7 << 20) | 960,
            },
            stringIndexes: const {'tag': 'alpha-beta', 'note': 'привет'},
          )
          ..putChunk(
            'row/c',
            _utf8('C'),
            intIndexes: const {
              'score': 9007199254740991,
              'cat_score': (7 << 20) | 990,
            },
            stringIndexes: const {'tag': 'gamma'},
          )
          ..putChunk(
            'row/d',
            _utf8('D'),
            intIndexes: const {'cat_score': (2 << 20) | 995},
            stringIndexes: const {'tag': 'delta'},
          );
      });

      expect(pack.intIndexNames.toSet(), equals({'score', 'cat_score'}));
      expect(pack.stringIndexNames.toSet(), equals({'tag', 'empty', 'note'}));

      expect(
        pack.queryIntIndex(
          'cat_score',
          min: (7 << 20) | 950,
          max: (7 << 20) | 0xFFFFF,
        ),
        equals(['row/a', 'row/b', 'row/c']),
      );
      expect(
        pack.queryIntIndex('score', min: -1, max: 1),
        equals(['row/b']),
      );
      expect(
        pack.queryStringIndex('tag', prefix: 'alpha'),
        equals(['row/a', 'row/b']),
      );
      expect(
        pack.queryStringIndex('empty', prefix: ''),
        equals(['row/a']),
      );
      expect(
        pack.queryStringIndex('note', prefix: 'прив'),
        equals(['row/b']),
      );

      // Overwrite 'row/b' removing 'tag'/'note', changing 'score', dropping 'cat_score'
      await pack.putChunk(
        'row/b',
        _utf8('B2'),
        intIndexes: const {'score': 42},
      );
      expect(
        pack.queryIntIndex(
          'cat_score',
          min: (7 << 20) | 950,
          max: (7 << 20) | 0xFFFFF,
        ),
        equals(['row/a', 'row/c']),
      );
      expect(pack.queryStringIndex('tag', prefix: 'alpha'), equals(['row/a']));
      expect(pack.queryIntIndex('score', min: 40, max: 50), equals(['row/b']));

      // Delete 'row/a' removes all its index entries.
      await pack.deleteChunk('row/a');
      expect(
        pack.queryIntIndex('score', max: 0),
        isEmpty,
      );

      // Compact persists Base Index; verify across fresh reopen.
      await pack.compact();
      await pack.close();

      final reopened = await WalPack.open(
        backend: MemoryStorageBackend.fromBytes(backend.toBytes()),
      );
      expect((await reopened.verifyIntegrity()).isValid, isTrue);
      expect(
        reopened.queryIntIndex(
          'cat_score',
          min: (7 << 20) | 950,
          max: (7 << 20) | 0xFFFFF,
        ),
        equals(['row/c']),
      );
      expect(
        await reopened.readIntIndex('score', min: 0),
        equals({'row/b': _utf8('B2'), 'row/c': _utf8('C')}),
      );
      expect(
        await reopened.readStringIndex('tag', prefix: 'gam'),
        equals({'row/c': _utf8('C')}),
      );

      // compact(rewrite: ...) preserves untouched chunk indexes and updates
      // rewritten chunks.
      await reopened.compact(
        rewrite: (b) {
          b
            ..deleteChunk('row/d')
            ..putChunk(
              'row/e',
              _utf8('E'),
              intIndexes: const {'score': 100},
            );
        },
      );
      expect(
        reopened.queryIntIndex('score', min: 10, max: 200),
        equals(['row/b', 'row/e']),
      );
      expect(reopened.queryStringIndex('tag', prefix: 'del'), isEmpty);
      expect((await reopened.verifyIntegrity()).isValid, isTrue);
      await reopened.close();
    });

    test(
      'multi-handle sync propagates WAL and compacted index updates',
      () async {
        final tempDir = Directory.systemTemp.createTempSync('walpack_idx_mp_');
        try {
          final path = '${tempDir.path}/indexed.wpk';
          final h1 = await WalPack.openFile(path);
          final h2 = await WalPack.openFile(path);

          await h1.putChunk(
            'doc/1',
            _utf8('v1'),
            intIndexes: const {'rev': 1},
            stringIndexes: const {'kind': 'scene'},
          );
          expect(await h2.sync(), isA<SyncAppended>());
          expect(h2.queryIntIndex('rev', min: 1), equals(['doc/1']));

          await h1.putChunk(
            'doc/1',
            _utf8('v2'),
            intIndexes: const {'rev': 2},
            stringIndexes: const {'kind': 'component'},
          );
          await h1.compact();

          expect(await h2.sync(), isA<SyncCompacted>());
          expect(h2.queryIntIndex('rev', min: 1, max: 1), isEmpty);
          expect(h2.queryIntIndex('rev', min: 2, max: 2), equals(['doc/1']));
          expect(h2.queryStringIndex('kind', prefix: 'com'), equals(['doc/1']));
          await h1.close();
          await h2.close();
        } finally {
          tempDir.deleteSync(recursive: true);
        }
      },
    );

    test(
      'verifyIntegrity detects corrupted Base Index CRC and respects limits',
      () async {
        final backend = MemoryStorageBackend();
        final pack = await WalPack.open(backend: backend);
        await pack.putChunk(
          'k1',
          _utf8('payload'),
          intIndexes: const {'rank': 99},
        );
        await pack.compact();
        final bytes = backend.toBytes();
        await pack.close();

        // Flip a byte inside the Base Index section (between tocEnd and EOF).
        final sb = decodeSuperblock(bytes);
        expect(sb.hasBaseIndex, isTrue);
        expect(sb.indexLength, greaterThan(4));
        final corrupt = Uint8List.fromList(bytes)
          ..[sb.indexOffset + sb.indexLength - 1] ^= 0xFF;

        final inspector = await WalPack.open(
          backend: MemoryStorageBackend.fromBytes(bytes),
          options: const WalPackOptions(readOnly: true),
        );
        expect((await inspector.verifyIntegrity()).isValid, isTrue);
        await inspector.close();

        await expectLater(
          () => WalPack.open(
            backend: MemoryStorageBackend.fromBytes(corrupt),
            options: const WalPackOptions(readOnly: true),
          ),
          throwsA(isA<WalPackCorruptException>()),
        );

        await expectLater(
          () => WalPack.open(
            backend: MemoryStorageBackend.fromBytes(bytes),
            options: const WalPackOptions(
              readOnly: true,
              limits: WalPackLimits(maxBaseIndexBytes: 2),
            ),
          ),
          throwsA(isA<WalPackCorruptException>()),
        );
      },
    );

    test(
      'readChunks coalesces nearby chunks into fewer backend reads',
      () async {
        final mem = MemoryStorageBackend();
        final seed = await WalPack.open(backend: mem);
        await seed.commit((tx) {
          for (var i = 0; i < 40; i++) {
            final id = i.toString().padLeft(2, '0');
            tx.putChunk(
              'r/$id',
              _utf8('row-payload-$id'),
              codecId: i.isEven ? codecIdNone : codecIdLz4,
            );
          }
        });
        await seed.compact();
        final snapshotBytes = mem.toBytes();
        await seed.close();

        final counting = _ReadCountingBackend(
          MemoryStorageBackend.fromBytes(snapshotBytes),
        );
        final reader = await WalPack.open(
          backend: counting,
          options: const WalPackOptions(readCacheBytes: 64 * 1024),
        );
        final openReads = counting.readCount;

        final batch = await reader.readPrefix('r/');
        final readCallsFor40Chunks = counting.readCount - openReads;
        expect(batch.length, 40);
        expect(batch['r/07'], equals(_utf8('row-payload-07')));
        expect(batch['r/12'], equals(_utf8('row-payload-12')));
        // All 40 contiguous small chunks should coalesce into 1 span read!
        expect(readCallsFor40Chunks, 1);

        // Returned cached slices are compact (not pinning any oversized buffer)
        // and cached reads perform 0 additional backend reads.
        expect(batch['r/12']!.buffer.lengthInBytes, 'row-payload-12'.length);
        final cachedHit = await reader.readChunk('r/12');
        expect(cachedHit, equals(_utf8('row-payload-12')));
        expect(counting.readCount - openReads, 1);

        await reader.close();
      },
    );

    test(
      'empty prefix/range/index reads return mutable maps and empty index '
      'names are pruned cleanly',
      () async {
        final pack = await WalPack.inMemory();
        await pack.putChunk(
          'row/1',
          _utf8('one'),
          intIndexes: const {'score': 10},
          stringIndexes: const {'tag': 'alpha'},
        );

        final emptyPrefix = await pack.readPrefix('missing/');
        final emptyRange = await pack.readRange(start: 'z', end: 'zz');
        final emptyInt = await pack.readIntIndex('score', min: 100);
        final emptyStr = await pack.readStringIndex('tag', prefix: 'zzz');
        expect(() => emptyPrefix['m'] = Uint8List(0), returnsNormally);
        expect(() => emptyRange['m'] = Uint8List(0), returnsNormally);
        expect(() => emptyInt['m'] = Uint8List(0), returnsNormally);
        expect(() => emptyStr['m'] = Uint8List(0), returnsNormally);

        expect(pack.intIndexNames, contains('score'));
        expect(pack.stringIndexNames, contains('tag'));

        // Removing the sole chunk owning an index prunes the index name right
        // away.
        await pack.deleteChunk('row/1');
        expect(pack.intIndexNames, isEmpty);
        expect(pack.stringIndexNames, isEmpty);
        expect(pack.queryIntIndex('score'), isEmpty);
        expect(pack.queryStringIndex('tag'), isEmpty);

        // Overwriting a chunk without indexes also prunes old index names.
        await pack.putChunk(
          'row/2',
          _utf8('two'),
          intIndexes: const {'temp': 1},
          stringIndexes: const {'label': 'beta'},
        );
        expect(pack.intIndexNames, equals(['temp']));
        await pack.putChunk('row/2', _utf8('two-plain'));
        expect(pack.intIndexNames, isEmpty);
        expect(pack.stringIndexNames, isEmpty);

        // Repeated WAL-only put+delete churn (> 600 cycles) never retains
        // phantom tombstones or returns deleted keys.
        for (var i = 0; i < 650; i++) {
          await pack.putChunk(
            'churn/$i',
            _utf8('v$i'),
            intIndexes: {'seq': i},
          );
          if (i.isEven) {
            await pack.deleteChunk('churn/$i');
          }
        }
        final oddMatches = pack.queryIntIndex('seq');
        expect(oddMatches.length, 325);
        expect(oddMatches.first, 'churn/1');
        expect(oddMatches.last, 'churn/649');
        await pack.compact();
        expect(pack.queryIntIndex('seq').length, 325);
        await pack.close();
      },
    );

    test(
      'decodeBaseIndex rejects duplicate (value, ordinal) and duplicate '
      'ordinals in an index',
      () {
        const meta = ChunkMeta(
          key: 'a',
          kind: chunkKindData,
          codecId: codecIdNone,
          flags: 0,
          offset: 64,
          storedLength: 1,
          rawLength: 1,
          payloadCrc32: 0,
          contentHash: ContentHash.zero,
          isInWal: false,
        );

        final dupPair = encodeBaseIndex(
          intIndexes: const [
            (name: 'k', values: [5, 5], ordinals: [0, 0]),
          ],
          stringIndexes: const [],
        );
        expect(
          () => decodeBaseIndex(dupPair, tocEntries: const [meta]),
          throwsA(isA<WalPackCorruptException>()),
        );

        final dupOrdinal = encodeBaseIndex(
          intIndexes: const [
            (name: 'k', values: [1, 2], ordinals: [0, 0]),
          ],
          stringIndexes: const [],
        );
        expect(
          () => decodeBaseIndex(dupOrdinal, tocEntries: const [meta]),
          throwsA(isA<WalPackCorruptException>()),
        );
      },
    );
  });
}
