import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/sqlite_connection.dart';
// ignore: implementation_imports
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
// ignore: implementation_imports
import 'package:sqflite_common/src/mixin/factory.dart'
    show SqfliteInvokeHandler;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/method_call.dart'
    show srControlScopeZoneKey;
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/sqflite_ffi_exception.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const capability = 'bootstrap-capability';
  final quiesced = throwsA(
    isA<SqfliteFfiException>().having((e) => e.code, 'code', 'sr_quiesced'),
  );
  late String communityPath;
  late String personalPath;
  late DatabaseFactory factory;
  late SqfliteInvokeHandler helper;

  setUpAll(sqfliteFfiInit);
  setUp(() async {
    final root = await Directory.systemTemp.createTemp('bootstrap-scope-');
    addTearDown(() => root.delete(recursive: true));
    communityPath = '${root.path}/community.db';
    personalPath = '${root.path}/standalone_reports.db';
    factory = createDatabaseFactoryFfi();
    helper = factory as SqfliteInvokeHandler;
    for (final (path, value) in [(communityPath, 1), (personalPath, 2)]) {
      final db = await factory.openDatabase(path);
      try {
        await db.execute('CREATE TABLE t(v INTEGER)');
        await db.insert('t', {'v': value});
      } finally {
        await db.close();
      }
    }
  });

  Future<Map> reserve(String path) async {
    final reply =
        await helper.invokeMethod<dynamic>('srOpenReserve', {'path': path})
            as Map;
    addTearDown(() async {
      await helper.invokeMethod<dynamic>('srForgetReservation', {
        'reservation': reply['reservation'],
      });
    });
    return reply;
  }

  Future<int> reservationCount() async =>
      (await helper.invokeMethod<dynamic>('srOpenStats') as Map)['reservations']
          as int;

  Future<Map> settleOpen(int rid) async {
    final reply =
        await helper.invokeMethod<dynamic>('srSettleOpens', {
              'reservations': [rid],
            })
            as Map;
    return (reply['status'] as Map)['$rid'] as Map;
  }

  Future<void> seal(int rid) async {
    final reply =
        await helper.invokeMethod<dynamic>('srSettleScope', {
              'scopes': [rid],
            })
            as Map;
    expect((reply['status'] as Map)['$rid'], 'quiescent');
  }

  test(
    'bootstrap consumes its reservation once and only for its family',
    () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      DatabaseStorage.debugNativeBridge = true;
      final addedScopeKey = DatabaseStorage.propagatedZoneKeys.add(
        srControlScopeZoneKey,
      );
      addTearDown(() {
        if (addedScopeKey) {
          DatabaseStorage.propagatedZoneKeys.remove(srControlScopeZoneKey);
        }
        DatabaseStorage.debugNativeBridge = false;
        messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
      });

      final initialCount = await reservationCount();
      final scope = await reserve(communityPath);
      final rid = scope['reservation'] as int;
      final liveTokens = <String>{};
      final pending = <Map>[];
      final activities = <Map>[];
      var sequence = 0;
      String takeToken() {
        final token = 'token-${++sequence}';
        liveTokens.add(token);
        return token;
      }

      messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
        final args = call.arguments as Map?;
        switch (call.method) {
          case 'dbResolve':
            final path = args!['path'] as String;
            final family = path.replaceFirst('/./', '/');
            return {'path': family, 'family': family};
          case 'dbConnect':
            if (args!['role'] == 'activity') {
              activities.add(args);
            } else {
              pending.add(args);
            }
            return takeToken();
          case 'dbWrite':
            return takeToken();
          case 'dbCheck':
          case 'dbTag':
            return null;
          case 'dbRelease':
            liveTokens.remove(args!['token']);
            return null;
          case 'transferCommunityOpenAllowed':
            return true;
        }
        throw StateError('Unexpected storage call ${call.method}');
      });

      Future<int> read(String path, int value) async {
        final db = await openAppDatabase(
          path,
          factory: factory,
          readOnly: true,
          singleInstance: false,
        );
        try {
          expect(await db.query('t'), [
            {'v': value},
          ]);
          return (db as SqfliteDatabase).id!;
        } finally {
          await db.close();
        }
      }

      final alias = communityPath.replaceFirst(
        '/community.db',
        '/./community.db',
      );
      await DatabaseStorage.readActivity(
        communityPath,
        () => runZoned(() async {
          await read(personalPath, 2);
          final firstCommunity = await read(alias, 1);
          expect(pending[0]['reservation'], isNot(rid));
          expect(pending[1]['reservation'], rid);
          expect(await settleOpen(rid), {
            'state': 'opened',
            'dbId': firstCommunity,
          });

          await read(communityPath, 1);
          await read(communityPath, 1);
          final concurrent = await Future.wait([
            read(communityPath, 1),
            read(communityPath, 1),
          ]);
          expect(concurrent.toSet(), hasLength(2));
          final reservations = pending.map((args) => args['reservation']);
          expect(reservations, everyElement(isA<int>()));
          expect(reservations.toSet(), hasLength(6));
          expect(await reservationCount(), initialCount + 1);

          await seal(rid);
          await expectLater(read(communityPath, 1), quiesced);
          expect(await reservationCount(), initialCount + 1);
        }, zoneValues: {srControlScopeZoneKey: rid}),
        scopeHost: scope['hostId'] as String,
        scopeReservation: rid,
        controlBootstrap: capability,
      );
      expect(liveTokens, isEmpty);
      expect(activities.single['controlBootstrap'], capability);
      expect(activities.single['scopeReservation'], rid);
      expect(await settleOpen(rid), containsPair('state', 'opened'));
      await helper.invokeMethod<dynamic>('srForgetReservation', {
        'reservation': rid,
      });
      expect(await reservationCount(), initialCount);
    },
  );

  test('a sealed helper scope refuses a new reservation', () async {
    final rid = (await reserve(communityPath))['reservation'] as int;
    final count = await reservationCount();
    await seal(rid);
    await expectLater(
      runZoned(
        () => reserve(communityPath),
        zoneValues: {srControlScopeZoneKey: rid},
      ),
      quiesced,
    );
    expect(await reservationCount(), count);
  });

  test(
    'a sealed scope refuses an open reserved earlier and cancels its reservation',
    () async {
      final rid = (await reserve(communityPath))['reservation'] as int;
      final ownRid = (await reserve(communityPath))['reservation'] as int;
      Future<void> openReserved() async {
        final reply =
            await helper.invokeMethod<dynamic>('openDatabase', {
                  'path': communityPath,
                  'singleInstance': false,
                  'srReservation': ownRid,
                })
                as Map;
        await helper.invokeMethod<dynamic>('closeDatabase', {
          'id': reply['id'],
        });
      }

      await seal(rid);
      await expectLater(
        runZoned(openReserved, zoneValues: {srControlScopeZoneKey: rid}),
        quiesced,
      );
      await expectLater(openReserved(), quiesced);
      expect(await settleOpen(ownRid), {'state': 'cancelled', 'dbId': null});
    },
  );
}
