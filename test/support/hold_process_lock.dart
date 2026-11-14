// Helper for T31 live-lock tests: contends the same OS file lock primitive
// (exclusive flock on the lock path) from a second real OS process, without
// importing any product code. The product behavior under test (exclusion and
// Cold boot) is asserted in the main test process against real product code.
import 'dart:io';

Future<void> main(List<String> args) async {
  final path = args[0];
  RandomAccessFile? fd;
  bool acquired = false;
  try {
    fd = await File(path).open(mode: FileMode.append);
    await fd.lock(FileLock.exclusive);
    acquired = true;
  } catch (_) {
    await fd?.close();
    fd = null;
  }
  if (args[1] == 'try') {
    stdout.writeln(acquired ? 'acquired' : 'denied');
    await fd?.close();
    return;
  }
  if (args[1] == 'hold') {
    if (!acquired) {
      stdout.writeln('denied');
      await fd?.close();
      return;
    }
    stdout.writeln('held');
    await stdout.flush();
    await stdin.drain();
    await fd?.close();
  }
}
