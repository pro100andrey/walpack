import 'dart:io';

/// Holds an exclusive OS lock on `args[0]` until stdin closes.
Future<void> main(List<String> args) async {
  final raf = File(args[0]).openSync(mode: FileMode.append)..lockSync();
  stdout.writeln('locked');
  await stdin.drain<void>();
  raf
    ..unlockSync()
    ..closeSync();
}
