// ignore_for_file: implementation_imports, depend_on_referenced_packages
// B2-3·B2-4 integrated review fix (Reviewer(sol) b24-62b8e296): the edges around the five P2 fixes.
// - A raw guard native never granted frees the helper's worker record (only a failed release keeps it).
// - P10c: an owner helper's port is published only once ready; callers share one creation result.
// - ensureCurrent: a factory without an owner helper keeps the plain guard; an owner helper whose watch was
//   refused fails the first ordinary open's guard instead of issuing one without a reservation.
import '../support/darwin_host_storage.dart';
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/src/mixin/factory.dart'
    show SqfliteInvokeHandler;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
import 'package:safetyreport/services/plate_group_sql.dart';

class _NoHelperFactory implements DatabaseFactory {
  var asked = 0;
  @override
  Future<bool> databaseExists(String path) async {
    asked++;
    throw MissingPluginException('no plugin on host');
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a raw guard native never granted frees the worker record (nothing to prove later)',
    () async {
      final root = await Directory.systemTemp.createTemp('b24r2-refused-');
      final path = '${root.path}/standalone_reports.db';
      sqlite.sqlite3.open(path)
        ..execute('CREATE TABLE t(v)')
        ..close();
      DatabaseStorage.debugNativeBridge = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(DatabaseStorage.channel, (c) async {
        switch (c.method) {
          case 'dbResolve':
            return {'path': path, 'family': path};
          case 'dbConnect':
            throw PlatformException(code: 'FILE_STORAGE', message: 'refused');
        }
        throw StateError('unexpected ${c.method}');
      });
      sqfliteFfiInit();
      final f = createDatabaseFactoryFfi(
        isolatePortServer: OwnerHelperPortServer('b24r2-refused'),
      );
      await (f as SqfliteInvokeHandler).invokeMethod<dynamic>('srRawStats');
      try {
        Object? failure;
        try {
          await PlateGroupSql.selectAsync(path, 'SELECT 1 AS n');
        } catch (e) {
          failure = e;
        }
        expect(failure, isA<PlatformException>());
        final stats =
            await SqfliteIsolate(
                  sendPort: OwnerHelperPortServer.currentPort!,
                ).handle(const FfiMethodCall('srRawStats'))
                as Map;
        expect(stats['records'], 0, reason: 'no guard, no evidence to keep');
      } finally {
        DatabaseStorage.debugNativeBridge = false;
        messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'ensureCurrent: a factory without an owner helper keeps the plain guard (null, no error)',
    () async {
      final saved = OwnerHelperPortServer.currentPort;
      OwnerHelperPortServer.currentPort = null;
      try {
        final f = _NoHelperFactory();
        expect(await OwnerHelperPortServer.ensureCurrent(f, '/x.db'), isNull);
        expect(f.asked, 1);
      } finally {
        OwnerHelperPortServer.currentPort = saved;
      }
    },
  );

  test('ensureCurrent: an owner helper whose watch is refused fails (no guard without a reservation); a later '
      'call with a working observer creates the helper', () async {
    final root = await Directory.systemTemp.createTemp('b24r2-ensure-');
    final saved = OwnerHelperPortServer.currentPort;
    final requests = ReceivePort();
    var refuse = true;
    // A stand-in observer that refuses the first watch, then accepts.
    final real = IsolateNameServer.lookupPortByName(
      HelperExitObserver.portName,
    );
    IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
    IsolateNameServer.registerPortWithName(
      requests.sendPort,
      HelperExitObserver.portName,
    );
    requests.listen((m) {
      if (m is! List) return;
      switch (m[0]) {
        case 'ping':
          (m[1] as SendPort).send(true);
        case 'watch':
          (m[3] as SendPort).send(!refuse);
        case 'prepare':
          (m[3] as SendPort).send(true);
      }
    });
    final owner = 'b24r2-ensure-${DateTime.now().microsecondsSinceEpoch}';
    final dbPath = '${root.path}/a.db';
    final gate = ReceivePort();
    final steps = StreamIterator(gate);
    final toTest = gate.sendPort;
    // Its own isolate: the FFI factory keeps one helper per isolate, and this one must create its own.
    final engine = Isolate.run(() async {
  configureDarwinHostForTest();
      sqfliteFfiInit();
      final f = createDatabaseFactoryFfi(
        isolatePortServer: OwnerHelperPortServer(owner),
      );
      Object? error;
      try {
        await OwnerHelperPortServer.ensureCurrent(f, dbPath);
      } catch (e) {
        error = e;
      }
      final afterRefusal = [
        error != null,
        OwnerHelperPortServer.currentPort == null,
        OrphanDbRecovery.lookupHelper(owner) == null,
      ];
      final next = ReceivePort();
      toTest.send(next.sendPort);
      await next.first; // the observer accepts from now on
      next.close();
      final port = await OwnerHelperPortServer.ensureCurrent(f, dbPath);
      return [
        ...afterRefusal,
        port != null,
        port != null && OrphanDbRecovery.lookupHelper(owner) == port,
      ];
    });
    try {
      await steps.moveNext();
      refuse = false;
      (steps.current as SendPort).send(true);
      final r = await engine;
      expect(r[0], isTrue, reason: 'the refused watch fails the guard');
      expect(r[1], isTrue);
      expect(r[2], isTrue, reason: 'no stale name');
      expect(r[3], isTrue, reason: 'the next open tries again');
      expect(r[4], isTrue);
    } finally {
      // Its creator (the Isolate.run isolate) has ended: on host the helper retires by itself (P9) once it
      // handed its (empty) evidence over, so it may already be gone here.
      final p = OrphanDbRecovery.lookupHelper(owner);
      if (p != null &&
          await SqfliteIsolate(
            sendPort: p,
          ).ping(timeout: const Duration(milliseconds: 500))) {
        final done = ReceivePort();
        try {
          final c =
              await SqfliteIsolate(sendPort: p)
                      .handle(const FfiMethodCall('srControl'))
                      .timeout(const Duration(seconds: 1))
                  as List;
          Isolate(c[0] as SendPort, terminateCapability: c[1] as Capability)
            ..addOnExitListener(done.sendPort)
            ..kill(priority: Isolate.beforeNextEvent);
          await done.first.timeout(const Duration(seconds: 3));
        } on TimeoutException {
          // ended on its own meanwhile
        } finally {
          done.close();
        }
      }
      IsolateNameServer.removePortNameMapping('$sqliteHelperPortPrefix$owner');
      IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
      if (real != null) {
        IsolateNameServer.registerPortWithName(
          real,
          HelperExitObserver.portName,
        );
      }
      requests.close();
      gate.close();
      OwnerHelperPortServer.currentPort = saved;
      await root.delete(recursive: true);
    }
  });

  test(
    'P10c: while the outside watch is unconfirmed the port is not published and every caller waits for the '
    'same result; a refusal fails them all; the next request creates a ready helper',
    () async {
      final observer = ReceivePort();
      final watches = StreamController<SendPort>();
      final real = IsolateNameServer.lookupPortByName(
        HelperExitObserver.portName,
      );
      IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
      IsolateNameServer.registerPortWithName(
        observer.sendPort,
        HelperExitObserver.portName,
      );
      observer.listen((m) {
        if (m is! List) return;
        switch (m[0]) {
          case 'ping':
            (m[1] as SendPort).send(true);
          case 'watch':
            watches.add(m[3] as SendPort); // the test answers
          case 'prepare':
            (m[3] as SendPort).send(true);
        }
      });
      final owner = 'b24r3-shared-${DateTime.now().microsecondsSinceEpoch}';
      final root = await Directory.systemTemp.createTemp('b24r3-shared-');
      final dbPath = '${root.path}/a.db';
      final events = ReceivePort();
      final toTest = events.sendPort;
      final inbox = StreamIterator(events);
      final pendingWatch = StreamIterator(watches.stream);
      final engine = Isolate.run(() async {
  configureDarwinHostForTest();
        sqfliteFfiInit();
        final f = createDatabaseFactoryFfi(
          isolatePortServer: OwnerHelperPortServer(owner),
        );
        Future<String> attempt() =>
            OwnerHelperPortServer.ensureCurrent(f, dbPath).then(
              (p) => p == null ? 'null' : 'ready',
              onError: (Object e) => 'failed',
            );
        final a = attempt(), b = attempt();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        toTest.send([
          OwnerHelperPortServer.currentPort == null,
          OrphanDbRecovery.lookupHelper(owner) == null,
        ]);
        final first = [await a, await b];
        final next = await attempt();
        return [
          ...first,
          next,
          OrphanDbRecovery.lookupHelper(owner) ==
              OwnerHelperPortServer.currentPort,
        ];
      });
      try {
        expect(await pendingWatch.moveNext(), isTrue);
        expect(await inbox.moveNext(), isTrue);
        expect(inbox.current, [true, true], reason: 'nothing published yet');
        pendingWatch.current.send(false); // refuse the first creation
        expect(
          await pendingWatch.moveNext(),
          isTrue,
        ); // the next request creates again
        pendingWatch.current.send(true);
        final r = await engine;
        expect(r[0], 'failed');
        expect(r[1], 'failed', reason: 'the waiting caller shares the refusal');
        expect(r[2], 'ready');
        expect(r[3], isTrue, reason: 'port and name published together');
      } finally {
        final p = OrphanDbRecovery.lookupHelper(owner);
        if (p != null &&
            await SqfliteIsolate(
              sendPort: p,
            ).ping(timeout: const Duration(milliseconds: 500))) {
          final done = ReceivePort();
          try {
            final c =
                await SqfliteIsolate(sendPort: p)
                        .handle(const FfiMethodCall('srControl'))
                        .timeout(const Duration(seconds: 1))
                    as List;
            Isolate(c[0] as SendPort, terminateCapability: c[1] as Capability)
              ..addOnExitListener(done.sendPort)
              ..kill(priority: Isolate.beforeNextEvent);
            await done.first.timeout(const Duration(seconds: 3));
          } on TimeoutException {
            // ended on its own meanwhile
          } finally {
            done.close();
          }
        }
        IsolateNameServer.removePortNameMapping(
          '$sqliteHelperPortPrefix$owner',
        );
        IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
        if (real != null) {
          IsolateNameServer.registerPortWithName(
            real,
            HelperExitObserver.portName,
          );
        }
        observer.close();
        events.close();
        unawaited(watches.close());
        await root.delete(recursive: true);
      }
    },
  );
}
