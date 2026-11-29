import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/raw_ingest.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/gate/status_verification.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common/src/mixin/factory.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../background_status_fallback_test.dart' show control, owner;
import '../sharing_fixture.dart';
import '../uploader_test.dart' as legacy;

enum _HoldAt { scopeRead, claimTransaction, submission }

class _BeforeIngest extends CloudAvailability {
  _BeforeIngest(super.store, super.url, this.beforeIngest);

  final Future<void> Function() beforeIngest;

  @override
  Future<CloudPass> admit(
    http.BaseRequest request, {
    CloudWriteRequirement requirement = CloudWriteRequirement.legacy,
  }) async {
    if (request.url.path.endsWith('/community-ingest')) {
      await beforeIngest();
    }
    return super.admit(request, requirement: requirement);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final checkpoint in _HoldAt.values) {
    test('in-flight status hold at ${checkpoint.name}', () async {
      const origin = 'https://example.supabase.co';
      const username = 'synthetic-official';
      final dataset = datasetKeyForOfficialId(username);
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: AppMode.standalone.name,
        AppPrefsKeys.standaloneUsername: username,
      });
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: jsonEncode({
          'v': 1,
          'state': 'active',
          'user_id': owner,
          'login_instance': 'login-1',
          'access_token': 'synthetic',
          'refresh_token': 'synthetic',
          'expires_at': 9999999999,
          'connected_at': '2026-11-08T00:00:00Z',
          'kakao_id': 'synthetic-member',
        }),
      });
      var clock = DateTime.now().toUtc();
      var claiming = false;
      var claimWrites = 0;
      Future<void> Function()? installHold;
      final transport = databaseFactoryFfi as SqfliteInvokeHandler;
      final factory = buildDatabaseFactory(
        invokeMethod: (method, [args]) async {
          final sql = (args as Map?)?['sql']?.toString() ?? '';
          if (sql.contains("SET state='in_flight', attempt_count")) {
            claimWrites++;
          }
          final hold = installHold;
          if (hold != null &&
              ((checkpoint == _HoldAt.scopeRead &&
                      sql.contains('m.value AS status_verification')) ||
                  (checkpoint == _HoldAt.claimTransaction &&
                      claiming &&
                      sql.startsWith('BEGIN')))) {
            installHold = null;
            await hold();
          }
          return transport.invokeMethod<Object?>(method, args);
        },
      );
      final store = await legacy.openStore(factory: factory);
      addTearDown(() => legacy.closeStore(store));
      final fingerprint = (await CommunityAuthService.instance
          .sessionFingerprint())!;
      final previousContext = (await store.context())!;
      await store.setContext({
        for (final key in contextFields) key: previousContext[key],
        'contributor_fingerprint': fingerprint,
        'dataset_key': dataset,
      });
      await seedBoundWriterAuthority(store, owner: owner, login: 'login-1');
      final context = (await store.context())!;
      final scope = (await OwnershipUploadGate.forStore(store))!;
      expect(
        await scope.acceptSnapshot(
          OwnershipSnapshot('3', control('3'), [], []),
        ),
        isTrue,
      );
      await store.setMeta(
        'ingest_status',
        jsonEncode({
          'consent': {
            'state': 'active',
            'grant_id': context['consent_grant_id'],
            'policy_version': context['policy_version'],
          },
          'ingest': {
            'contracts': [1, 2],
            'raw_policy_version': context['policy_version'],
          },
        }),
      );
      final captured = await capture(
        legacy.adapter('수용'),
        scope: await UploadScope.read(
          projectNamespace: legacy.kNs,
          store: store,
        ),
        sourceReportId: 'synthetic-report',
        trigger: 'realtime',
        store: store,
        rawDetailSnapshot: rawSnapshot(
          '{"result":{"C_NO":"synthetic-report"}}',
          '2026-11-08T00:00:00Z',
          'synthetic',
          {},
        ),
      );
      final event = captured.eventId!;
      await markPersonalSave(event, true, store: store);

      // The status checker is a second engine with a separate SQLite handle.
      final statusDb = await databaseFactoryFfi.openDatabase(
        store.path,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      addTearDown(statusDb.close);
      final statusStore = CommunityStore.attached(statusDb);
      final prefs = await SharedPreferences.getInstance();
      final evidence = AccessEvidence(statusStore, prefs);
      final binding = AccessBinding(
        namespace: legacy.kNs,
        owner: fingerprint,
        memberKey: 'synthetic-member',
        dataset: dataset,
        local: await store.localDatasetId(),
        database: (await store.meta('db_incarnation'))!,
        login: 'login-1',
        configuration: 0,
        context: context,
      );
      Future<void> confirmWriter() async {
        expect(
          await evidence.confirm(
            binding,
            await evidence.begin(),
            clock,
            current: () async => true,
            uploadVerified: true,
            liveStatus: true,
          ),
          isTrue,
        );
      }

      await confirmWriter();

      Future<Map<String, Object?>> outbox() async => (await statusDb.query(
        'outbox',
        where: 'event_id=?',
        whereArgs: [event],
      )).single;
      Future<Object?> ack() async => (await statusDb.query(
        'source_journal',
        columns: ['ack_status'],
        where: 'event_id=?',
        whereArgs: [event],
      )).single['ack_status'];

      var holds = 0, ingests = 0;
      Future<void> holdStatus() async {
        holds++;
        final upload = await statusStore.leaseRow('upload');
        expect(upload, isNotNull);
        final row = await outbox();
        if (checkpoint == _HoldAt.submission) {
          expect(row['state'], 'in_flight');
          expect(row['lease_owner'], upload!['owner']);
        } else {
          expect(row['state'], 'pending');
        }
        expect(ingests, 0);
        final attempt = await evidence.begin();
        expect(await evidence.markStatusUnknown(attempt), isNotNull);
        expect(await hasPendingStatusVerification(statusDb), isTrue);
      }

      final previousCloud = CloudAvailability.shared;
      final cloud = _BeforeIngest(store, origin, () async {
        if (checkpoint == _HoldAt.submission && holds == 0) await holdStatus();
      });
      CloudAvailability.shared = cloud;
      addTearDown(() {
        CloudAvailability.shared = previousCloud;
        cloud.dispose();
      });
      if (checkpoint != _HoldAt.submission) installHold = holdStatus;
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/community-account/status')) {
          return http.Response(
            jsonEncode({
              'connection': {
                'status': 'active',
                'bound_to_current_session': true,
                'writer_epoch': context['writer_epoch'],
              },
              'official_account': {'dataset_key': dataset},
              'account': {'fingerprint': fingerprint},
              'account_upload': control('3'),
            }),
            200,
          );
        }
        expect(request.url.path, endsWith('/community-ingest'));
        ingests++;
        return http.Response(
          jsonEncode({
            'protocol': 2,
            'request_id': 'synthetic',
            'results': [legacy.ackFor(event, 'stored')],
          }),
          200,
        );
      });
      addTearDown(client.close);
      final previousStaging = CommunityUploader.stagingBranchForTest;
      CommunityUploader.stagingBranchForTest = false;
      addTearDown(
        () => CommunityUploader.stagingBranchForTest = previousStaging,
      );
      final uploader = CommunityUploader(
        sharing: AllowedSharing(),
        // The admission snapshot remains allowed while the other engine writes
        // a hold. This exercises the sender's own SQL and submission fences.
        gate: legacy.FakeGate(),
        tokens: legacy.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: origin,
        publishableKey: 'sb_publishable_test',
        clientVersion: '2.7.9',
        openStore: () async => store,
        httpClient: client,
        now: () {
          // The clock is consulted synchronously just before the claim
          // transaction starts. Pause before BEGIN takes SQLite's write lock.
          if (checkpoint == _HoldAt.claimTransaction &&
              installHold != null &&
              StackTrace.current.toString().contains(
                'CommunityUploader._markInFlight',
              )) {
            claiming = true;
          }
          return clock;
        },
      );
      final result = await uploader.requestCommunityUpload('recovery');
      expect(holds, 1);
      expect(ingests, 0);
      expect(await ack(), isNull);
      expect(await store.leaseRow('upload'), isNull);

      final retained = await outbox();
      if (checkpoint != _HoldAt.submission) {
        expect(claimWrites, 0, reason: 'the hold must stop the claim itself');
        expect(retained['state'], 'pending');
        expect(retained['attempt_count'], 0);
        expect(result.result, 'blocked_gate');
        return;
      }
      expect(claimWrites, 1);
      expect(retained['state'], isIn(['pending', 'retry_wait', 'in_flight']));

      // Use the stored due time and leave the lease and retry limits as-is.
      // Normal recovery must retry this exact row and apply its ACK.
      await confirmWriter();
      final due = retained['lease_until'] ?? retained['next_retry_at'];
      if (due is String) {
        clock = DateTime.parse(due).add(const Duration(milliseconds: 1));
      }
      expect(
        (await uploader.requestCommunityUpload('recovery')).result,
        'sent',
      );
      expect(ingests, 1);
      expect(await ack(), 'stored');
    });
  }
}
