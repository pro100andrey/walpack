import 'dart:io';
import 'dart:typed_data';

import 'package:benchmark_harness/benchmark_harness.dart';
import 'package:walpack/walpack.dart';

Uint8List _makeData(int length) => Uint8List.fromList(
  List<int>.generate(length, (i) => (i * 31 + 17) & 0xFF),
);

final class Crc32cBenchmark extends BenchmarkBase {
  Crc32cBenchmark(this.sizeBytes, String label) : super('CRC32-C ($label)');

  final int sizeBytes;
  late Uint8List data;
  var sink = 0;

  @override
  void setup() {
    data = _makeData(sizeBytes);
  }

  @override
  void run() {
    sink ^= crc32c(data);
  }
}

final class Xxh32Benchmark extends BenchmarkBase {
  Xxh32Benchmark(this.sizeBytes, String label) : super('XXH32 ($label)');

  final int sizeBytes;
  late Uint8List data;
  var sink = 0;

  @override
  void setup() {
    data = _makeData(sizeBytes);
  }

  @override
  void run() {
    sink ^= xxh32(data);
  }
}

void _reportThroughput(String name, double measureScoreUs, int bytes) {
  // BenchmarkBase.exercise() invokes run() 10 times per measurement unit.
  final usPerOp = measureScoreUs / 10.0;
  final mbPerSec = (bytes / (1024 * 1024)) / (usPerOp / 1000000.0);
  stdout.writeln(
    '${name.padRight(28)} '
    '${usPerOp.toStringAsFixed(2).padLeft(10)} us/op | '
    '${mbPerSec.toStringAsFixed(1).padLeft(8)} MiB/s',
  );
}

void main() {
  stdout.writeln('=== walpack Integrity Benchmarks ===');
  for (final entry in [
    (4 * 1024, '4 KiB'),
    (64 * 1024, '64 KiB'),
    (1024 * 1024, '1 MiB'),
  ]) {
    final crcBench = Crc32cBenchmark(entry.$1, entry.$2);
    _reportThroughput(crcBench.name, crcBench.measure(), entry.$1);

    final xxhBench = Xxh32Benchmark(entry.$1, entry.$2);
    _reportThroughput(xxhBench.name, xxhBench.measure(), entry.$1);
  }
}
