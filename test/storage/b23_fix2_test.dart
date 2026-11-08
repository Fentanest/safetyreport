// B2-3 fix round 2 (Reviewer(sol) c781de7c P2): a held exchange whose recovery succeeded but whose release
// failed keeps its state; the next reclaim releases what is left (no second recovery) and reports success only
// after both leases are released. Native bridge branch against a mocked channel (DatabaseStorage.debugNativeBridge).
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';

class _Scope extends ReceiptLeaseSource implements ExchangeAdoptingSource {
  var adopted = 0;
  @override
  Future<List<Map<String, Object?>>> detachedOwners(String f) async =>
      adopted > 0
      ? []
      : [
          {
            'owner': 'old',
            'handles': <Object>[],
            'reservations': <Object>[],
            'exchange': true,
            'provable': false,
          },
        ];
  @override
  Future<int> releaseDetached(String o, String f) async =>
      throw UnsupportedError('receipt');
  @override
  Future<int> finish(
    ReclaimClaim c,
    String o,
    String f,
    String h,
    List<int> ids, {
    List<int> closedWorkers = const [],
    List<int> closedReservations = const [],
  }) async => 0;
  @override
  Future<Map<String, String>> adopt(ReclaimClaim c, String o, String f) async {
    adopted++;
    return {'drain': 'd', 'exchange': 'e'};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'recovered but the release failed: the scope is kept and run again; success only after both releases',
    () async {
      final root = await Directory.systemTemp.createTemp('b23-fix2-');
      final path = '${root.path}/standalone_reports.db';
      final source = _Scope();
      final released = <String>[];
      var failExchangeRelease = true;
      DatabaseStorage.debugNativeBridge = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(DatabaseStorage.channel, (c) async {
        switch (c.method) {
          case 'dbResolve':
            return {'path': path, 'family': path};
          case 'dbCheck':
            return null;
          case 'dbRelease':
            final token = (c.arguments as Map)['token'] as String;
            if (token == 'e' && failExchangeRelease) {
              failExchangeRelease = false;
              throw PlatformException(code: 'FILE_STORAGE');
            }
            released.add(token);
            return null;
        }
        throw StateError('unexpected ${c.method}');
      });
      final old = (
        OrphanDbRecovery.source,
        OrphanDbRecovery.recoverExchange,
        OrphanDbRecovery.runAdopted,
        OrphanDbRecovery.sink,
      );
      OrphanDbRecovery.source = source;
      OrphanDbRecovery.sink = (_) {};
      var recoveries = 0;
      OrphanDbRecovery.recoverExchange = (_) async => recoveries++;
      OrphanDbRecovery.runAdopted = (f, t, b) =>
          DatabaseStorage.withAdoptedExchange(
            f,
            t['drain']!,
            t['exchange']!,
            b,
          );
      try {
        expect(
          await OrphanDbRecovery.reclaim(path),
          isFalse,
          reason: 'recovered, but the scope could not be released',
        );
        expect(released, isEmpty);
        expect(await OrphanDbRecovery.reclaim(path), isTrue);
        expect(released, ['e', 'd']);
        expect(
          source.adopted,
          1,
          reason: 'the same tokens, no second handover',
        );
        expect(
          recoveries,
          1,
          reason:
              'the scope already ended: the retry only releases what is left (Reviewer(sol) b24-62b8e296 P2)',
        );
      } finally {
        OrphanDbRecovery.source = old.$1;
        OrphanDbRecovery.recoverExchange = old.$2;
        OrphanDbRecovery.runAdopted = old.$3;
        OrphanDbRecovery.sink = old.$4;
        DatabaseStorage.debugNativeBridge = false;
        messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
        await root.delete(recursive: true);
      }
    },
  );
}
