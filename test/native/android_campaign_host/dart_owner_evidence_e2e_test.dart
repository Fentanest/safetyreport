// D274 D2+ end condition (O3 review gap): the evidence v2 reply the ACTUAL Kotlin plugin produces is parsed and
// judged by the product's Dart side, with nothing hand-built in between. The recovery host runs the real
// app_file_storage plugin (`storage_attach`) and the real community_attestation control (`status`) in one OS process;
// the product `TransferIntakeRunner.run()` talks to that plugin through its own MethodChannel (routed to the host's
// `storage_call`), so the reply it parses is the plugin's reply.
//
// ① same phone, never-bound control row, shared DB present, no receipt (a v2.7.5 phone that never finished
//    linking) → NotTransferred.
// ② moved phone: a never-bound ledger, a v2 receipt naming another installation, no creation record → TransferredIn.
// ③ every case of packages/app_file_storage/test/fixtures/community_rows_envelope_v1.json: the envelope the actual
//    Kotlin builds from that DB = the fixture, and its Dart decoding = what Dart reads from the same DB directly.
//
// The current installation identity is the attestation-channel answer of the D2 driver convention (the host has
// no attestation plugin on its messenger). A step whose native half is not composed in the host is a
// NOT_IMPLEMENTED failure with what the host answered — never a pass. Without the host: NOT_RUN.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/recovery_golden_driver.dart';
import '../../support/recovery_host_generation.dart';

const _files = MethodChannel('com.fentanest.app_file_storage/files');
const _attestation = MethodChannel('com.fentanest.mysafetyreport/attestation');
const _thisPhone = '77777777-7777-4777-8777-777777777701';
const _otherPhone = '77777777-7777-4777-8777-777777777702';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  bool notRun() {
    final host = Platform.environment['SR_CONTROL_RECOVERY_HOST'];
    if (host != null && File(host).existsSync()) return false;
    markTestSkipped(
      'NOT_RUN: SR_CONTROL_RECOVERY_HOST must name the actual recovery host',
    );
    return true;
  }

  late Directory scenario;
  RecoveryHostGeneration? host;
  var installId = _thisPhone;

  setUp(() async {
    scenario = await Directory.systemTemp.createTemp('d274-evidence-');
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    installId = _thisPhone;
    messenger.setMockMethodCallHandler(_attestation, (call) async {
      if (call.method == 'inspectExistingInstallation') {
        return {'status': 'present', 'installId': installId};
      }
      throw MissingPluginException(call.method);
    });
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(_files, null);
    messenger.setMockMethodCallHandler(_attestation, null);
    await host?.close();
    host = null;
    if (scenario.existsSync()) await scenario.delete(recursive: true);
  });

  /// One host OS process with the real storage plugin attached; returns the community DB path it resolves.
  Future<String> startHost() async {
    final h = host = await RecoveryHostGeneration.start(scenario);
    await h.command({'op': 'storage_attach'});
    final path =
        (await h.command({
              'op': 'db_path',
              'name': communityStoreFileName,
            }))!['path']
            as String;
    await Directory(File(path).parent.path).create(recursive: true);
    await databaseFactory.setDatabasesPath(File(path).parent.path);
    return path;
  }

  /// Route the product's files channel to the host plugin (replies unwrapped the way the host wrapped them).
  void routeFilesToHost() {
    messenger.setMockMethodCallHandler(_files, (call) async {
      Object? plain(Object? v) => v is Uint8List ? v.toList() : v;
      final args = call.arguments is Map
          ? {
              for (final e in (call.arguments as Map).entries)
                '${e.key}': plain(e.value),
            }
          : <String, Object?>{};
      final reply = await host!.command({
        'op': 'storage_call',
        'method': call.method,
        'args': args,
      });
      if (reply == null) return null;
      if (reply.containsKey('storageError')) {
        throw PlatformException(code: '${reply['storageError']}');
      }
      if (reply.keys.length == 1 && reply.containsKey('value')) {
        return reply['value'];
      }
      return reply;
    });
  }

  /// A community DB made by the product's own genesis (CommunityStore.open) in a scratch creation scope that is
  /// NOT this phone's no-backup scope: the SQL v2 receipt names [maker]; no record reaches this phone.
  Future<void> productCommunityDb(String path, String maker) async {
    installId = maker;
    final scratch = await Directory('${scenario.path}-scratch').create();
    try {
      final store = await CommunityStore.open(
        path: path,
        factory: databaseFactoryFfi,
        scopeRoot: scratch.path,
      );
      await CommunityStore.closeForTest(store.path);
    } finally {
      await scratch.delete(recursive: true);
    }
  }

  Future<TransferIntakeOutcome> runProduct() async {
    routeFilesToHost();
    return TransferIntakeRunner(
      android: true,
      restartRequests: SharingRestartRequestStore(noBackupRoot: scenario.path),
    ).run();
  }

  /// The native half of T2 is composed by CommunityAttestationPlugin (TransferDecisiveEvidence.install(),
  /// CommunityAttestationPlugin.kt:55). If the host never composed it, every native decisive read and the ledger
  /// come back unreadable from the actual reply: that is a host gap, reported, never a pass.
  void requireNativeHalf(TransferIntakeOutcome outcome, String step) {
    final e = outcome.evidence;
    if (e == null) {
      throw StateError('$step: evidence rejected: ${outcome.failure}');
    }
    final native = [
      e.nativeControlFamily,
      e.attestationSequence,
      e.nativeWorkState,
    ];
    if (native.every((r) => r == TransferRead.unreadable) &&
        e.ledger == TransferLedger.unreadable) {
      throw ControlV2GoldenNotImplemented(
        '$step: actual evidence v2 → Dart decision',
        RecoveryGoldenGap.hostDecisiveReader,
        evidence:
            'native decisive reads all unreadable, ledger unreadable — the host does not install '
            'TransferDecisive.reader (CommunityAttestationPlugin.kt:55 composition is not in '
            'ControlRecoveryNativeHost.kt); decision=${outcome.decision.runtimeType}',
      );
    }
  }

  test(
    '① same phone, never-bound row, shared DB without receipt → NotTransferred',
    () async {
      if (notRun()) return;
      final path = await startHost();
      expect(
        (await host!.invoke('status', {'protocol': 2}))?['code'],
        isNotNull,
      );
      await productCommunityDb(path, _thisPhone);
      await databaseFactoryFfi.openDatabase(path).then((db) async {
        await db.delete(
          'meta',
          where: 'key=?',
          whereArgs: ['creation_receipt'],
        );
        await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
        await db.close();
      });
      installId = _thisPhone;
      final outcome = await runProduct();
      // ignore: avoid_print
      print(
        'MEASURED ①: ${outcome.decision.runtimeType} failure=${outcome.failure}',
      );
      requireNativeHalf(outcome, '①');
      final e = outcome.evidence!;
      expect(e.ledger, TransferLedger.neverBound);
      expect(
        e.sharedFiles['databases/$communityStoreFileName'],
        TransferRead.present,
      );
      expect(e.cRowMismatch, TransferRead.absent);
      expect(outcome.decision, isA<NotTransferred>());
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    '② moved phone: never-bound ledger, v2 receipt of another install, no record → TransferredIn',
    () async {
      if (notRun()) return;
      final path = await startHost();
      expect(
        (await host!.invoke('status', {'protocol': 2}))?['code'],
        isNotNull,
      );
      await productCommunityDb(path, _otherPhone);
      installId = _thisPhone;
      final outcome = await runProduct();
      // ignore: avoid_print
      print(
        'MEASURED ②: ${outcome.decision.runtimeType} failure=${outcome.failure}',
      );
      requireNativeHalf(outcome, '②');
      final e = outcome.evidence!;
      expect(e.ledger, TransferLedger.neverBound);
      expect(e.ownerCreationRecord, TransferRead.absent);
      expect(e.cRowMismatch, TransferRead.present);
      expect(outcome.decision, isA<TransferredIn>());
      expect(
        (outcome.decision as TransferredIn).route,
        TransferRoute.cRowNeverBound,
      );
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  final fixture =
      jsonDecode(
            File(
              'packages/app_file_storage/test/fixtures/community_rows_envelope_v1.json',
            ).readAsStringSync(),
          )
          as Map;

  /// Value + Dart type, so int/String/null/double/Uint8List are compared as types too.
  Object? typed(Object? v) => switch (v) {
    null => const ['null'],
    final Uint8List b => ['blob', base64Encode(b)],
    final int i => ['int', '$i'],
    final double d => ['real', '$d'],
    final String s => ['text', s],
    final Map m => {for (final e in m.entries) '${e.key}': typed(e.value)},
    final List l => [for (final x in l) typed(x)],
    _ => ['unexpected ${v.runtimeType}', '$v'],
  };
  List<Map> byKey(List rows) =>
      [...rows.cast<Map>()]
        ..sort((a, b) => '${a['key']}'.compareTo('${b['key']}'));

  for (final c in (fixture['cases'] as List).cast<Map>()) {
    test(
      '③ envelope ${c['name']}: actual Kotlin = fixture, decoded = direct Dart read',
      () async {
        if (notRun()) return;
        final path = await startHost();
        final db = await databaseFactoryFfi.openDatabase(path);
        for (final sql in (c['sql'] as List).cast<String>()) {
          await db.execute(sql);
        }
        await db.close();
        final wire = await host!.command({
          'op': 'storage_call',
          'method': 'transferEvidence',
          'args': {'sharedFiles': transferSharedFiles},
        });
        final rows = (wire!['communityRows'] as Map).cast<String, Object?>();
        final want = (c['expected'] as Map).cast<String, Object?>();
        // (a) the actual Kotlin envelope is the fixture. JSON object key order and the deletionPending row order
        // are not contract: compared as maps (order-free) with deletionPending sorted by key.
        Map<String, Object?> canonical(Map<String, Object?> m) => {
          ...m,
          'deletionPending': byKey(m['deletionPending'] as List),
        };
        expect(canonical(rows), equals(canonical(want)));
        // (b) the product's Dart decoding of that reply = the same DB read directly by sqflite.
        final decoded = TransferEvidence.communityRowsOf(wire);
        final direct = await databaseFactoryFfi.openDatabase(
          path,
          options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
        );
        try {
          final table = (await direct.rawQuery(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='auth_authority'",
          )).isNotEmpty;
          expect(decoded.state, TransferRead.present);
          expect(decoded.authorityTable, table);
          expect(
            typed(decoded.authority),
            typed(
              table
                  ? await direct.query('auth_authority', where: 'id=1')
                  : const [],
            ),
          );
          expect(
            typed(byKey(decoded.deletionPending!)),
            typed(
              byKey(
                await direct.rawQuery(
                  "SELECT key, value FROM meta WHERE substr(key,1,17)='deletion_pending:'",
                ),
              ),
            ),
          );
          expect(
            typed(decoded.creationReceipt),
            typed([
              for (final r in await direct.query(
                'meta',
                columns: ['value'],
                where: 'key=?',
                whereArgs: ['creation_receipt'],
              ))
                r['value'],
            ]),
          );
        } finally {
          await direct.close();
        }
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }
}
