// OWNER creation guard lock through the boundary module (file_write_boundary): PrivateFiles.holdExclusiveLock.
// Review condition 4: one holder per path in the whole process, identity compared at every transition (a
// re-created file is detected even with a restored mtime), another process's non-blocking attempt is BLOCKED.
// Android goes to native through the injectable storage platform (DatabaseStorage.debugNativeBridge).
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/file_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late File lock;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('hold-');
    lock = File('${root.path}/x.creation-record.json.lock');
  });
  tearDown(() async => root.delete(recursive: true));

  String otherProcess() {
    final r = Process.runSync('python3', [
      '-c',
      "import fcntl,sys\nf=open(sys.argv[1],'a')\ntry:\n fcntl.lockf(f,fcntl.LOCK_EX|fcntl.LOCK_NB);print('ACQUIRED')\nexcept OSError:\n print('BLOCKED')\n",
      lock.path,
    ]);
    return '${r.stdout}'.trim();
  }

  group('local (non-Android) hold', () {
    test('one holder per path in this process; released → again', () async {
      final first = await PrivateFiles.holdExclusiveLock(lock);
      await expectLater(
        PrivateFiles.holdExclusiveLock(lock),
        throwsA(isA<PrivateFileHoldBusy>()),
      );
      await first.release();
      final again = await PrivateFiles.holdExclusiveLock(lock);
      await again.release();
    });

    test('another process is BLOCKED while held, and acquires after release', () async {
      final hold = await PrivateFiles.holdExclusiveLock(lock);
      expect(otherProcess(), 'BLOCKED');
      await hold.release();
      expect(otherProcess(), 'ACQUIRED');
    });

    test('verify detects a re-created lock file even with the same modified time', () async {
      final hold = await PrivateFiles.holdExclusiveLock(lock);
      addTearDown(hold.release);
      await hold.verify();
      final mtime = lock.lastModifiedSync();
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      lock.deleteSync();
      lock.writeAsStringSync('');
      lock.setLastModifiedSync(mtime);
      await expectLater(hold.verify(), throwsA(isA<PrivateFileHoldChanged>()));
    });
  });

  group('Android (native bridge) hold', () {
    late List<MethodCall> calls;
    late Object? Function(MethodCall) answer;
    setUp(() {
      calls = [];
      DatabaseStorage.debugNativeBridge = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(DatabaseStorage.channel, (c) async {
            calls.add(c);
            return answer(c);
          });
    });
    tearDown(() {
      DatabaseStorage.debugNativeBridge = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(DatabaseStorage.channel, null);
    });

    test('acquire/verify/release go to native with the hold id; no local file is opened', () async {
      answer = (c) => c.method == 'holdExclusiveLock' ? 'hold-1' : null;
      final hold = await PrivateFiles.holdExclusiveLock(lock);
      await hold.verify();
      await hold.release();
      expect([for (final c in calls) c.method],
          ['holdExclusiveLock', 'verifyExclusiveLock', 'releaseExclusiveLock']);
      expect((calls.first.arguments as Map)['path'], lock.absolute.path);
      expect((calls[1].arguments as Map)['id'], 'hold-1');
      expect(lock.existsSync(), isFalse, reason: 'native owns the lock file');
    });

    test('native busy and changed are typed', () async {
      answer = (c) => throw PlatformException(code: 'HOLD_BUSY');
      await expectLater(
        PrivateFiles.holdExclusiveLock(lock),
        throwsA(isA<PrivateFileHoldBusy>()),
      );
      answer = (c) => c.method == 'holdExclusiveLock'
          ? 'hold-2'
          : c.method == 'verifyExclusiveLock'
              ? throw PlatformException(code: 'HOLD_CHANGED')
              : null;
      final hold = await PrivateFiles.holdExclusiveLock(lock);
      await expectLater(hold.verify(), throwsA(isA<PrivateFileHoldChanged>()));
      await hold.release();
    });
  });
}
