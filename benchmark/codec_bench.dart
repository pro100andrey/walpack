import 'dart:io';
import 'dart:typed_data';

import 'package:benchmark_harness/benchmark_harness.dart';
import 'package:walpack/walpack.dart';
import 'package:walpack/walpack_io.dart';

Uint8List _makeStructuredPageData(int targetBytes) {
  final w = BinaryWriter(initialBufferSize: targetBytes);
  var i = 0;
  while (w.bytesWritten < targetBytes) {
    w
      ..writeVarUint(i)
      ..writeVarString('node_${i % 64}')
      ..writeUint8(i & 0x0F)
      ..writeFloat32((i % 500) * 1.25)
      ..writeFloat32((i % 300) * 0.75)
      ..writeUint32(0xFF1A202C)
      ..writeBool(i.isEven);
    i++;
  }
  final all = w.takeBytes();
  return Uint8List.sublistView(all, 0, targetBytes);
}

final class CodecEncodeBenchmark extends BenchmarkBase {
  CodecEncodeBenchmark(this.codec, this.raw, String label)
    : super('${codec.name} encode ($label)');

  final ChunkCodec codec;
  final Uint8List raw;
  var sink = 0;

  @override
  void run() {
    sink ^= codec.encode(raw).length;
  }
}

final class CodecDecodeBenchmark extends BenchmarkBase {
  CodecDecodeBenchmark(this.codec, this.raw, String label)
    : super('${codec.name} decode ($label)');

  final ChunkCodec codec;
  final Uint8List raw;
  late Uint8List compressed;
  var sink = 0;

  @override
  void setup() {
    compressed = codec.encode(raw);
  }

  @override
  void run() {
    final out = codec.decode(compressed, raw.length);
    sink ^= out[0];
  }
}

void _printLine(
  String label,
  double measureScoreUs,
  int rawBytes,
  int storedBytes,
) {
  // BenchmarkBase.exercise() invokes run() 10 times per measurement unit.
  final usPerOp = measureScoreUs / 10.0;
  final mbPerSec = (rawBytes / (1024 * 1024)) / (usPerOp / 1000000.0);
  final ratio = (rawBytes / storedBytes).toStringAsFixed(2);
  stdout.writeln(
    '${label.padRight(28)} '
    '${usPerOp.toStringAsFixed(2).padLeft(10)} us/op | '
    '${mbPerSec.toStringAsFixed(1).padLeft(8)} MiB/s | '
    'ratio ${ratio}x',
  );
}

void main() {
  stdout.writeln('=== walpack Codec Benchmarks ===');
  final raw64 = _makeStructuredPageData(64 * 1024);
  final raw512 = _makeStructuredPageData(512 * 1024);

  final lz4 = Lz4BlockCodec();
  final zlib = ZLibChunkCodec();

  for (final pair in [(raw64, '64 KiB'), (raw512, '512 KiB')]) {
    final raw = pair.$1;
    final tag = pair.$2;

    for (final codec in <ChunkCodec>[lz4, zlib]) {
      final enc = CodecEncodeBenchmark(codec, raw, tag);
      final dec = CodecDecodeBenchmark(codec, raw, tag)..setup();
      _printLine(enc.name, enc.measure(), raw.length, dec.compressed.length);
      _printLine(dec.name, dec.measure(), raw.length, dec.compressed.length);
    }
  }
}
