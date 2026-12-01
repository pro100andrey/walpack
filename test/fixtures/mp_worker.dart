import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:walpack/walpack.dart';
import 'package:walpack/walpack_io.dart';

/// Child worker spawned by `io_and_multiprocess_test.dart`.
///
/// Arguments: `<filePath> <workerId> <iterations> <lockMode> <compactEvery>`
Future<void> main(List<String> args) async {
  final path = args[0];
  final workerId = args[1];
  final iterations = int.parse(args[2]);
  final lockMode = args[3];
  final compactEvery = int.parse(args[4]);

  final LockStrategy lockStrategy = switch (lockMode) {
    'adjacent' => AdjacentLockStrategy(path),
    _ => TempDirLockStrategy(path),
  };

  final pack = await WalPack.openFile(
    path,
    options: WalPackOptions(
      lockStrategy: lockStrategy,
      expectedAppId: 'MPRC',
    ),
  );

  try {
    for (var i = 0; i < iterations; i++) {
      // Optimistic retry loop until this worker lands its commit cleanly.
      var expected = pack.lastSeq;
      while (true) {
        final res = await pack.commit(
          expectedSeq: expected,
          (tx) {
            final key = 'worker/$workerId/item/$i';
            final val = Uint8List.fromList(utf8.encode('payload-$workerId-$i'));
            tx
              ..putChunk(key, val)
              ..appendOp(
                opType: 1,
                payload: Uint8List.fromList(utf8.encode('$workerId:$i')),
              );
          },
        );
        switch (res) {
          case CommitCommitted():
            break;
          case CommitNoOp():
            break;
          case CommitConflict(:final actualSeq):
            expected = actualSeq;
            continue;
        }
        break;
      }

      if (compactEvery > 0 && (i + 1) % compactEvery == 0) {
        await pack.compact();
      }
    }
  } finally {
    await pack.close();
  }
  exit(0);
}
