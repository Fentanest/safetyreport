// Reviewer(sol) b23-0dcb5821 "재검수 c781de7c" test, brought in as a regression test (.team/reviews/b23-c781de7c-evidence/recovery_completion_review_test.dart).
// ignore_for_file: implementation_imports, depend_on_referenced_packages, avoid_print, annotate_overrides, unnecessary_underscores, curly_braces_in_flow_control_structures, unused_import, duplicate_import, unnecessary_import
// Reviewer: exact native-bridge path with asynchronous release acknowledgement. No product edits.
import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';

class _Scope extends ReceiptLeaseSource implements ExchangeAdoptingSource {
  bool adopted = false;
  Future<List<Map<String, Object?>>> detachedOwners(String f) async => adopted
      ? []
      : [
          {
            'owner': 'old',
            'handles': [],
            'reservations': [],
            'exchange': true,
            'provable': false,
          },
        ];
  Future<int> releaseDetached(String o, String f) async =>
      throw UnsupportedError('receipt');
  Future<int> finish(
    ReclaimClaim c,
    String o,
    String f,
    String h,
    List<int> ids, {
    List<int> closedWorkers = const [],
    List<int> closedReservations = const [],
  }) async => 0;
  Future<Map<String, String>> adopt(ReclaimClaim c, String o, String f) async {
    adopted = true;
    return {'drain': 'd', 'exchange': 'e'};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'review retry success is returned only after native scope release ACK',
    () async {
      final root = await Directory.systemTemp.createTemp('b23-complete-');
      final path = '${root.path}/standalone_reports.db';
      final oldSource = OrphanDbRecovery.source,
          oldRecover = OrphanDbRecovery.recoverExchange,
          oldRun = OrphanDbRecovery.runAdopted,
          oldSink = OrphanDbRecovery.sink;
      final releaseStarted = Completer<void>(),
          releaseAllowed = Completer<void>(),
          allReleased = Completer<void>();
      final released = <String>[];
      bool canRecover = false;
      bool? answer;
      Future<bool>? retry;
      DatabaseStorage.debugNativeBridge = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(DatabaseStorage.channel, (c) async {
            switch (c.method) {
              case 'dbResolve':
                return {'path': path, 'family': path};
              case 'dbCheck':
                return null;
              case 'dbRelease':
                final token = (c.arguments as Map)['token'] as String;
                if (token == 'e') {
                  if (!releaseStarted.isCompleted) releaseStarted.complete();
                  await releaseAllowed.future;
                }
                released.add(token);
                if (token == 'd' && !allReleased.isCompleted)
                  allReleased.complete();
                return null;
              default:
                throw StateError('unexpected ${c.method}');
            }
          });
      OrphanDbRecovery.source = _Scope();
      OrphanDbRecovery.sink = (_) {};
      OrphanDbRecovery.recoverExchange = (_) async {
        if (!canRecover) throw const FormatException('not ready');
      };
      OrphanDbRecovery.runAdopted = (f, t, b) =>
          DatabaseStorage.withAdoptedExchange(
            f,
            t['drain']!,
            t['exchange']!,
            b,
          );
      try {
        expect(await OrphanDbRecovery.reclaim(path), isFalse);
        expect(released, isEmpty);
        canRecover = true;
        retry = OrphanDbRecovery.reclaim(path).then((v) {
          answer = v;
          return v;
        });
        await releaseStarted.future.timeout(const Duration(seconds: 3));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        print(
          'REVIEW recovery success pending native ACK: answer=$answer released=$released',
        );
        expect(
          answer,
          isNull,
          reason:
              'the one retry must not be sent while the drain still blocks admission',
        );
      } finally {
        canRecover = true;
        if (!releaseAllowed.isCompleted) releaseAllowed.complete();
        if (retry != null) await retry;
        await allReleased.future.timeout(const Duration(seconds: 3));
        await Future<void>.delayed(Duration.zero);
        OrphanDbRecovery.source = oldSource;
        OrphanDbRecovery.recoverExchange = oldRecover;
        OrphanDbRecovery.runAdopted = oldRun;
        OrphanDbRecovery.sink = oldSink;
        DatabaseStorage.debugNativeBridge = false;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(DatabaseStorage.channel, null);
        await root.delete(recursive: true);
      }
    },
  );
  test(
    'review an ordinary operation after held recovery does not spend its retry before drain release',
    () async {
      final root = await Directory.systemTemp.createTemp('b23-admit-');
      final path = '${root.path}/standalone_reports.db';
      final oldSource = OrphanDbRecovery.source,
          oldRecover = OrphanDbRecovery.recoverExchange,
          oldRun = OrphanDbRecovery.runAdopted,
          oldSink = OrphanDbRecovery.sink,
          oldReclaim = DatabaseStorage.reclaimOrphans;
      final exchangeReleased = Completer<void>(),
          exchangeAck = Completer<void>(),
          drainReleased = Completer<void>();
      bool canRecover = false, drainHeld = true;
      var connections = 0;
      Object? result;
      Future<void>? operation;
      DatabaseStorage.debugNativeBridge = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(DatabaseStorage.channel, (c) async {
            switch (c.method) {
              case 'dbResolve':
                return {'path': path, 'family': path};
              case 'dbCheck':
                return null;
              case 'dbConnect':
                connections++;
                if (drainHeld) throw PlatformException(code: 'DATABASE_BUSY');
                return 'c';
              case 'dbWrite':
                return 'w';
              case 'dbTag':
                return null;
              case 'dbRelease':
                final t = (c.arguments as Map)['token'];
                if (t == 'e') {
                  if (!exchangeReleased.isCompleted)
                    exchangeReleased.complete();
                  await exchangeAck.future;
                }
                if (t == 'd') {
                  drainHeld = false;
                  if (!drainReleased.isCompleted) drainReleased.complete();
                }
                return null;
              default:
                throw StateError('unexpected ${c.method}');
            }
          });
      OrphanDbRecovery.source = _Scope();
      OrphanDbRecovery.sink = (_) {};
      OrphanDbRecovery.recoverExchange = (_) async {
        if (!canRecover) throw const FormatException('not ready');
      };
      OrphanDbRecovery.runAdopted = (f, t, b) =>
          DatabaseStorage.withAdoptedExchange(
            f,
            t['drain']!,
            t['exchange']!,
            b,
          );
      DatabaseStorage.reclaimOrphans = OrphanDbRecovery.reclaim;
      try {
        expect(await OrphanDbRecovery.reclaim(path), isFalse);
        canRecover = true;
        operation = DatabaseStorage.readActivity(path, () async => 'ok')
            .then<void>(
              (v) {
                result = v;
              },
              onError: (Object e) {
                result = e;
              },
            );
        await exchangeReleased.future.timeout(const Duration(seconds: 3));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        print(
          'REVIEW actual admission retry before drain ACK: result=$result connectCalls=$connections drainHeld=$drainHeld',
        );
        final early = result;
        exchangeAck.complete();
        await drainReleased.future.timeout(const Duration(seconds: 3));
        await operation;
        expect(
          await DatabaseStorage.readActivity(path, () async => 'ok'),
          'ok',
        );
        expect(
          early,
          isNull,
          reason:
              'the ordinary operation must wait for held-scope cleanup, not exhaust its one retry while the drain remains held',
        );
      } finally {
        canRecover = true;
        if (!exchangeAck.isCompleted) exchangeAck.complete();
        if (operation != null) await operation;
        await drainReleased.future.timeout(const Duration(seconds: 3));
        await Future<void>.delayed(Duration.zero);
        OrphanDbRecovery.source = oldSource;
        OrphanDbRecovery.recoverExchange = oldRecover;
        OrphanDbRecovery.runAdopted = oldRun;
        OrphanDbRecovery.sink = oldSink;
        DatabaseStorage.reclaimOrphans = oldReclaim;
        DatabaseStorage.debugNativeBridge = false;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(DatabaseStorage.channel, null);
        await root.delete(recursive: true);
      }
    },
  );
}
