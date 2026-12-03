import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/server_completed.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _secure = FlutterSecureStorage();
const _id = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _at = '2026-12-02T00:00:00.000Z';

Map<String, Object?> _session({
  int expires = 1893456000,
  bool reauth = false,
}) => {
  'v': 1,
  'user_id': _id,
  'access_token': reauth ? '' : 'fixture-access',
  'refresh_token': reauth ? '' : 'fixture-refresh',
  'expires_at': reauth ? 0 : expires,
  'display_name': 'fixture',
  'has_email': false,
  'connected_at': _at,
  'state': reauth ? 'reauth_required' : 'active',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  Future<SharedUploadObligations> read([String? path]) async =>
      readSharedUploadObligations(
        path,
        _secure,
        prefs: await SharedPreferences.getInstance(),
      );

  test(
    'normal and expired sessions with refresh evidence are both idle',
    () async {
      for (final expires in [1893456000, 1]) {
        FlutterSecureStorage.setMockInitialValues({
          CommunityAuthService.sessionKey: jsonEncode(
            _session(expires: expires),
          ),
          CommunityAuthService.consumedCallbackKey: 'a' * 64,
          'community_connection_v1': jsonEncode({
            'v': 1,
            'connection_id': _id,
            'connection_secret': 'fixture',
            'dataset_key': 'b' * 64,
            'writer_epoch': 2,
            'project_namespace': 'c' * 16,
          }),
        });
        expect(await read(), SharedUploadObligations.idle);
      }
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: jsonEncode(_session(reauth: true)),
      });
      expect(await read(), SharedUploadObligations.outstanding);
    },
  );

  test(
    'malformed secure writer values remain unreadable and unchanged',
    () async {
      for (final (key, value) in [
        (CommunityAuthService.consumedCallbackKey, 'A' * 64),
        (CommunityAuthService.sessionKey, '{"v":1,"state":"active"}'),
        ('community_connection_v1', '{"v":1}'),
        ('community_consent_history_v1:fixture', '{"local_revoke":"true"}'),
        (CommunityAuthService.kakaoUnlinkProbeKey, '{bad json'),
      ]) {
        FlutterSecureStorage.setMockInitialValues({key: value});
        expect(await read(), SharedUploadObligations.unknown, reason: key);
        expect(await _secure.readAll(), {key: value});
      }
    },
  );

  test('withdrawal and live unlink remain obligations until settled', () async {
    final consentKey = 'community_consent_history_v1:fixture';
    FlutterSecureStorage.setMockInitialValues({
      consentKey: '{"result":"consent_required","local_revoke":true}',
    });
    expect(await read(), SharedUploadObligations.outstanding);
    // A legacy record with reset_completed_at but no transition-count binding
    // cannot prove which revoke completed and stays pending.
    await _secure.write(
      key: consentKey,
      value: jsonEncode({
        'result': 'consent_required',
        'local_revoke': true,
        'reset_completed_at': _at,
      }),
    );
    expect(await read(), SharedUploadObligations.outstanding);
    // A writer-bound completion (event(localRevoke: true) -> clearG1) settles it.
    await _secure.write(
      key: consentKey,
      value: jsonEncode({
        'result': 'consent_required',
        'consent_state': 'revoked',
        'grant_id': _id,
        'local_revoke': true,
        'suspended': false,
        'catchup_grant': null,
        'catchup_lineage_changed': false,
        'transitions': [
          {
            'state': 'consent_required',
            'consent_state': 'revoked',
            'source': 'local-revoke',
            'at': _at,
            'grant_id': _id,
          },
        ],
        'reset_completed_at': _at,
        'reset_completed_transition_count': 1,
      }),
    );
    expect(await read(), SharedUploadObligations.idle);

    for (final stage in ['ask', 'confirmed', 'notice']) {
      final raw = jsonEncode({
        'v': 1,
        'user_id': _id,
        'stage': stage,
        if (stage == 'ask') 'access_token': 'fixture',
      });
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.kakaoUnlinkProbeKey: raw,
      });
      expect(
        await read(),
        stage == 'notice'
            ? SharedUploadObligations.idle
            : SharedUploadObligations.outstanding,
      );
      expect(
        await _secure.read(key: CommunityAuthService.kakaoUnlinkProbeKey),
        raw,
      );
    }
  });

  test(
    'unacknowledged diagnostic prefs block even without community.db',
    () async {
      final key = 'diagnostics_health_pending:$_id';
      final body = jsonEncode({
        'contract_version': 1,
        'kind': 'health',
        'owner_user_id': _id,
        'report_id': _id,
        'observed_at_client': _at,
      });
      SharedPreferences.setMockInitialValues({key: body});
      expect(await read(), SharedUploadObligations.outstanding);
      expect((await SharedPreferences.getInstance()).getString(key), body);
      SharedPreferences.setMockInitialValues({key: '{"kind":"health"}'});
      expect(await read(), SharedUploadObligations.unknown);
    },
  );

  Future<CommunityStore> open() async {
    final dir = await Directory.systemTemp.createTemp('restart-writer-fixture');
    final store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      scopeRoot: '${dir.path}/scope',
      factory: databaseFactoryFfi,
    );
    addTearDown(() async {
      await store.db.close();
      await dir.delete(recursive: true);
    });
    return store;
  }

  test(
    'real manifest writer produces idle evidence, malformed scope does not',
    () async {
      final store = await open();
      final dataset = 'd' * 64;
      expect(
        await refreshServerCompleted(
          datasetKey: dataset,
          writerEpoch: 4,
          store: store,
          fetchPage: (_, _) async => ManifestPage(
            keys: ['b' * 24],
            manifestToken: 'fixture',
            total: 1,
            datasetKey: dataset,
            writerEpoch: 4,
          ),
        ),
        isTrue,
      );
      expect(await read(store.db.path), SharedUploadObligations.idle);
      await store.setMeta('manifest_scope', '$dataset:04');
      expect(await read(store.db.path), SharedUploadObligations.unknown);
      await store.setMeta('manifest_scope', '$dataset:4');
      await store.db.insert('context', {
        'id': 1,
        'state': 'active',
        'dataset_key': dataset,
        'writer_epoch': 5,
      });
      expect(await read(store.db.path), SharedUploadObligations.unknown);
    },
  );

  test(
    'cooldown history can be idle, an unfinished probe or run cannot',
    () async {
      final store = await open();
      final scope = 'service:${'b' * 16}';
      await store.db.insert('upload_control', {
        'scope': scope,
        'state': 'ready',
        'updated_at': _at,
      });
      expect(await read(store.db.path), SharedUploadObligations.idle);
      await store.db.update('upload_control', {
        'state': 'cooling_down',
        'next_attempt_at': _at,
        'consecutive_failures': 1,
      });
      expect(await read(store.db.path), SharedUploadObligations.idle);
      await store.db.insert('upload_runs', {
        'run_id': _id,
        'trigger': 'manual',
        'result': 'running',
        'started_at': _at,
      });
      expect(await read(store.db.path), SharedUploadObligations.outstanding);
      await store.db.update('upload_runs', {
        'result': 'sent',
        'finished_at': _at,
      });
      expect(await read(store.db.path), SharedUploadObligations.idle);
      await store.db.update('upload_control', {'state': 'probing'});
      expect(await read(store.db.path), SharedUploadObligations.outstanding);
      await store.db.update('upload_control', {'next_attempt_at': 'broken'});
      expect(await read(store.db.path), SharedUploadObligations.unknown);
    },
  );

  test(
    'an orphan rebuild item is unknown regardless of its local state',
    () async {
      final store = await open();
      await store.db.insert('rebuild_items', {
        'run_id': _id,
        'source_report_id': 'fixture',
        'state': 'fetched',
      });
      expect(await read(store.db.path), SharedUploadObligations.unknown);
      await store.db.insert('rebuild_jobs', {
        'run_id': _id,
        'required_version': '2.7.14',
        'local_dataset_id': _id,
        'source_account_namespace': 'fixture',
        'state': 'completed',
        'updated_at': _at,
        'completed_at': _at,
      });
      expect(await read(store.db.path), SharedUploadObligations.idle);
    },
  );

  test(
    'completed writer caches do not block an otherwise idle store',
    () async {
      final store = await open();
      final who = 'a' * 32;
      await store.setMeta(
        'v3_status:$who',
        jsonEncode({
          'context': {
            'contributor_fingerprint': who,
            'dataset_key': 'b' * 64,
            'connection_id': _id,
            'consent_grant_id': _id,
            'writer_epoch': 3,
          },
          'counts': {
            'acked': 1,
            'published': 1,
            'waiting': 0,
            'blocked': 0,
            'not_public': 0,
          },
          'acked_at': _at,
          'next_retry_at': null,
        }),
      );
      const version = '2026-10-13.2|mobile-parser-13';
      await store.setMeta('fine_estimate_resend_done', version);
      await store.setMeta('fine_estimate_resend_cursor_version', version);
      await store.setMeta('fine_estimate_resend_cursor', 'fixture');
      final local = await store.localDatasetId();
      await store.setMeta('rebuild_guide_ack:fixture-version|$local|', _at);
      expect(await read(store.db.path), SharedUploadObligations.idle);
      await store.setMeta(
        'fine_estimate_resend_cursor_version',
        '2026-10-13.3|mobile-parser-13',
      );
      expect(await read(store.db.path), SharedUploadObligations.outstanding);
      await store.setMeta('v3_status:$who', '{"counts":{}}');
      expect(await read(store.db.path), SharedUploadObligations.unknown);
    },
  );
}
