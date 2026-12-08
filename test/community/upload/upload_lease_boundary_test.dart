import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart'
    show DatabaseFactory, databaseFactoryFfi;
import 'package:safetyreport/community/capture/community_capture.dart'
    show capture, markPersonalSave;
import 'package:safetyreport/community/capture/upload_scope.dart'
    show UploadScope;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/lease_liveness.dart';
import 'package:safetyreport/community/manifest_result.dart';
import 'package:safetyreport/community/upload/community_ingest_client.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload_pause.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/file_storage.dart' show DatabaseStorage;

import '../../support/sharing_fixture.dart' show bindSelectedSharingFixture;
import '../auth/auth_fence_fixture.dart';
import '../sharing_fixture.dart' show AllowedSharing;
import '../uploader_test.dart' as legacy;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture fixture;
  late CommunityStore store;

  setUp(() async {
    fixture = FenceFixture();
    await fixture.open(seed: false);
    store = fixture.store;
  });

  tearDown(() => fixture.close());

  test('the upload lease outlives two response windows', () {
    expect(uploadLeaseDuration, const Duration(seconds: 120));
    expect(uploadLeaseRenewBefore, lessThan(uploadLeaseDuration));
    expect(
      uploadLeaseDuration.inMilliseconds,
      greaterThan(uploadRequestResponseLimit.inMilliseconds * 2),
    );
  });

  test('acquireLease records the shared duration', () async {
    final owner = LeaseLiveness.system.mint();
    expect(
      await store.acquireLease('upload', owner, uploadLeaseDuration),
      isTrue,
    );
    final until = DateTime.parse(
      (await store.leaseRow('upload'))!['until'] as String,
    );
    expect(
      until.difference(DateTime.now().toUtc()).inSeconds,
      closeTo(uploadLeaseDuration.inSeconds, 2),
    );
  });

  test(
    'a live owner keeps the lease; only expiry lets a successor in',
    () async {
      final owner = LeaseLiveness.system.mint();
      final successor = LeaseLiveness.system.mint();
      expect(
        await store.acquireLease('upload', owner, uploadLeaseDuration),
        isTrue,
      );
      expect(
        await store.acquireLease('upload', successor, uploadLeaseDuration),
        isFalse,
        reason: 'a same-process live owner must not be stolen',
      );
      expect(
        await store.renewLease('upload', owner, uploadLeaseDuration),
        isTrue,
      );
      expect(
        await store.acquireLease('upload', successor, uploadLeaseDuration),
        isFalse,
      );

      await store.db.update(
        'leases',
        {'until': isoUtc(DateTime.now().subtract(const Duration(seconds: 1)))},
        where: 'name=?',
        whereArgs: ['upload'],
      );
      expect(
        await store.acquireLease('upload', successor, uploadLeaseDuration),
        isTrue,
        reason: 'an expired lease is the recovery boundary',
      );
      expect(
        await store.renewLease('upload', owner, uploadLeaseDuration),
        isFalse,
        reason: 'the frozen original must not renew after takeover',
      );
    },
  );

  // The direct acquireLease/renewLease checks above cannot see hard-coded
  // durations inside the real product paths. Watch the SQL those paths issue
  // and require every upload lease write to use uploadLeaseDuration. Reverting
  // any of community_uploader.dart (early acquire, preflight acquire, stillValid
  // and per-send renewals) or community_wiring.dart (manifest acquire/renew) to
  // five minutes fails here.
  group('product paths write the shared upload lease duration', () {
    late _LeaseWrites writes;
    late DatabaseFactory factory;
    late CommunityStore productStore;
    String? rawPath;

    setUp(() {
      writes = _LeaseWrites();
      rawPath = null;
      // ignore: experimental_member_use
      factory = DatabaseStorage.decorateFactory(
        databaseFactoryFfi,
        // ignore: experimental_member_use
        (coordinated) => SqfliteDatabaseFactoryLogger(
          coordinated,
          options: SqfliteLoggerOptions(
            type: SqfliteDatabaseFactoryLoggerType.all,
            log: writes.onEvent,
          ),
        ),
      );
    });

    tearDown(() async {
      final path = rawPath;
      if (path != null) {
        await CommunityStore.closeForTest(path);
        return;
      }
      await legacy.closeStore(productStore);
    });

    void expectEveryUploadWriteIsSharedLease() {
      expect(writes.upload, isNotEmpty);
      for (final seconds in writes.upload) {
        expect(seconds, closeTo(uploadLeaseDuration.inSeconds, 3));
      }
    }

    test('CommunityUploader.requestCommunityUpload', () async {
      SharedPreferences.setMockInitialValues({});
      productStore = await legacy.openStore(factory: factory);
      final event = await capture(
        {...legacy.adapter('수용'), 'report_number': 'SPP-2612-8000001'},
        scope: await UploadScope.read(
          projectNamespace: legacy.kNs,
          store: productStore,
        ),
        sourceReportId: 'R1',
        trigger: 'realtime',
        store: productStore,
      );
      final eventId = event.eventId!;
      await markPersonalSave(eventId, true, store: productStore);
      writes.upload.clear();

      final uploader = CommunityUploader(
        sharing: AllowedSharing(),
        gate: legacy.FakeGate(),
        tokens: legacy.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'sb_publishable_test',
        clientVersion: '1.3.5',
        httpClient: MockClient((request) async {
          return http.Response(
            jsonEncode({
              'protocol': 1,
              'request_id': 'lease-boundary',
              'results': [legacy.ackFor(eventId, 'accepted')],
            }),
            200,
          );
        }),
        openStore: () async => productStore,
        random: Random(1),
      );
      final result = await uploader.requestCommunityUpload('realtime');
      expect(result.result, 'sent', reason: 'result=$result');
      expectEveryUploadWriteIsSharedLease();
    });

    test('CommunityWiring.refreshManifest', () async {
      bindSelectedSharingFixture();
      UploadPause.current.value = null;
      final dir = await Directory.systemTemp.createTemp('lease-manifest-');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/community.db';
      rawPath = path;
      productStore = await CommunityStore.open(
        scopeRoot: '$path.scope',
        path: path,
        factory: factory,
      );
      await productStore.setContext({
        'dataset_key': 'dataset',
        'connection_id': 'connection',
        'writer_epoch': 1,
        'contributor_fingerprint': 'synthetic',
        'consent_grant_id': 'grant',
      });
      writes.upload.clear();
      final client = CommunityIngestClient(
        supabaseUrl: 'https://synthetic.invalid',
        publishableKey: 'synthetic',
        httpClient: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'protocol': 1,
              'dataset_key': 'dataset',
              'writer_epoch': 1,
              'total': 0,
              'manifest_token': '1',
              'key_prefixes': <Object?>[],
              'next_after': null,
            }),
            200,
          ),
        ),
      );
      final result = await CommunityWiring.refreshManifest(
        productStore,
        client: client,
        token: () async => 'token',
      );
      expect(result.status, ManifestStatus.ok, reason: 'result=$result');
      expectEveryUploadWriteIsSharedLease();
    });
  });
}

/// Records every insert/update of the `upload` row in the leases table from the
/// SQL the product code actually issues. Values are the remaining lifetime in
/// seconds measured when the statement runs.
class _LeaseWrites {
  final upload = <double>[];

  void onEvent(SqfliteLoggerEvent event) {
    if (event is SqfliteLoggerBatchEvent) {
      for (final operation in event.operations) {
        _record(operation);
      }
    } else if (event is SqfliteLoggerSqlEvent) {
      _record(event);
    }
  }

  void _record(Object command) {
    final dynamic sql = command;
    final String statement = (sql.sql as String).toUpperCase().replaceAll(
      '`',
      '',
    );
    if (!RegExp(r'\bLEASES\b').hasMatch(statement) ||
        !RegExp(r'^\s*(INSERT|REPLACE|UPDATE)\b').hasMatch(statement)) {
      return;
    }
    final arguments = sql.arguments;
    if (arguments is! List || !arguments.contains('upload')) return;
    DateTime? until;
    if (statement.trimLeft().startsWith('UPDATE')) {
      final first = arguments.isEmpty ? null : arguments.first;
      until = first is String ? DateTime.tryParse(first) : null;
    } else {
      for (final value in arguments) {
        if (value is String) {
          final parsed = DateTime.tryParse(value);
          if (parsed != null) {
            until = parsed;
            break;
          }
        }
      }
    }
    if (until == null) return;
    upload.add(until.difference(DateTime.now().toUtc()).inMilliseconds / 1000);
  }
}
