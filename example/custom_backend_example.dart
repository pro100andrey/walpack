import 'dart:convert';
import 'dart:typed_data';

import 'package:walpack/walpack.dart';

/// Pure-Dart Web-safe example (no `dart:io` imports) demonstrating in-memory
/// containers and deterministic fault-injection testing.
Future<void> main() async {
  final inner = MemoryStorageBackend();
  final faulty = FaultInjectionBackend(inner);

  final pack = await WalPack.open(
    backend: faulty,
    options: WalPackOptions(
      appId: 'WEB1',
      codecs: CodecRegistry.core(),
    ),
  );

  await pack.putChunk(
    'scene/root',
    Uint8List.fromList(utf8.encode('{"root":"frame_0"}')),
  );

  // 1. Live partial-write rollback preserves integrity cleanly.
  faulty.failAfterBytesInNextWrite = 12;
  try {
    await pack.putChunk('scene/uncommitted', Uint8List.fromList([1, 2, 3, 4]));
  } on InjectedFaultException {
    // Expected simulated failure; WalPack rolled back the partial tail write.
  }
  await pack.close();

  // 2. Simulate hard power loss with unrecovered torn tail bytes at EOF.
  final cleanBytes = inner.toBytes();
  final corruptedBytes = Uint8List.fromList([
    ...cleanBytes,
    ...List<int>.filled(12, 0xAA),
  ]);

  // Reopen the raw byte buffer: torn tail is detected and truncated cleanly.
  final recovered = await WalPack.inMemory(
    initialBytes: corruptedBytes,
    options: WalPackOptions(codecs: CodecRegistry.core()),
  );
  final verification = await recovered.verifyIntegrity();
  assert(verification.isValid, 'Verification must succeed after recovery');
  assert(
    recovered.stats.recoveredTornBytes == 12,
    'Should trim 12 torn tail bytes',
  );
  assert(recovered.containsChunk('scene/root'), 'Root chunk must survive');
  assert(
    !recovered.containsChunk('scene/uncommitted'),
    'Uncommitted chunk must be discarded',
  );
  await recovered.close();
}
