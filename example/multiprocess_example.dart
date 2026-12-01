import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:walpack/walpack.dart';

Uint8List _utf8(String text) => Uint8List.fromList(utf8.encode(text));

Future<void> main() async {
  final dir = Directory.systemTemp.createTempSync('walpack_mp_');
  final path = '${dir.path}/shared.wpk';

  try {
    final editor = await WalPack.openFile(
      path,
      options: const WalPackOptions(appId: 'SYNC'),
    );
    final mcpAgent = await WalPack.openFile(
      path,
      options: const WalPackOptions(expectedAppId: 'SYNC'),
    );

    await editor.putChunk('doc/state', _utf8('v1'));

    // Synchronize the external handle incrementally without reloading snapshot.
    final sync1 = await mcpAgent.sync();
    stdout.writeln('Agent sync #1: $sync1');

    // Optimistic Concurrency Control (OCC) detects stale expectedSeq.
    await editor.putChunk('doc/state', _utf8('v2-from-editor'));
    final staleResult = await mcpAgent.commit(
      expectedSeq: 1,
      (tx) => tx.putChunk('doc/state', _utf8('v2-from-agent')),
    );
    if (staleResult case CommitConflict(
      :final actualSeq,
      :final missingFrames,
    )) {
      stdout.writeln(
        'Conflict detected! missed ${missingFrames.length} frame(s), '
        'retrying cleanly on seq=$actualSeq',
      );
      await mcpAgent.commit(
        expectedSeq: actualSeq,
        (tx) => tx.putChunk('doc/state', _utf8('v3-merged')),
      );
    }

    await editor.sync();
    stdout.writeln(
      'Converged doc/state = ${utf8.decode((await editor.readChunk('doc/state'))!)} '
      '(seq=${editor.lastSeq})',
    );

    await editor.close();
    await mcpAgent.close();
  } finally {
    if (dir.existsSync()) {
      dir.deleteSync(recursive: true);
    }
  }
}
