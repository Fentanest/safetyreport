// runPersonal 진행 중 검사: 공유 전용 revision·context로는 중단되지 않고,
// DB·공식 계정·cancelAll로는 기존과 같이 중단된다. 실제 저장소로 돈다(일반 async).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/ownership/admission.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> _setContext(
  CommunityStore store, {
  String fingerprint = 'fp',
  String connection = 'conn-1',
  int epoch = 1,
  String grant = 'grant-1',
  String dataset = 'dataset-1',
}) async {
  await store.db.delete('context');
  await store.db.insert('context', {
    'id': 1,
    'state': 'active',
    'contributor_fingerprint': fingerprint,
    'connection_id': connection,
    'writer_epoch': epoch,
    'consent_grant_id': grant,
    'dataset_key': dataset,
  });
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late CommunityStore store;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('personal-admission-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
  });

  tearDown(() async {
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<T> personal<T>(Future<T> Function() body) =>
      SyncOperationAdmission.runPersonal(
        body,
        'busy' as T,
        openStore: () async => store,
      );

  Future<T> shared<T>(Future<T> Function() body) =>
      SyncOperationAdmission.run(
        body,
        'busy' as T,
        openStore: () async => store,
      );

  test('personalDenialStops splits sharing from personal reasons', () {
    for (final reason in const [
      'consent_required',
      'consent_revoked',
      'consent_outdated',
      'revoke_pending',
      'suspended',
      'contributor_suspended',
      'kakao_required',
      'kakao_reauth_required',
      'auth_required',
      'login_required',
      'kakao_missing',
      'reauth_required',
      'writer_superseded',
      'connection_superseded',
      'connection_suspended',
      'needs_foreground',
      'gate:consent_required',
    ]) {
      expect(personalDenialStops(reason), isFalse, reason: reason);
    }
    for (final reason in const [
      'db_owner_mismatch',
      'official_account_mismatch',
      'official_account_taken',
      'official_account_change_required',
      'logout',
      'ownership_blocked',
      'ownership_excluded',
      'update_required',
      'client_upgrade_required',
      'gate:db_owner_mismatch',
      null,
      '',
      'something_new',
    ]) {
      expect(personalDenialStops(reason), isTrue, reason: '$reason');
    }
  });

  test('personal run continues across sharing-only denial revision', () async {
    final result = await personal(() async {
      await store.setMeta('access_denial_revision_v1', '7');
      await store.setMeta('access_explicit_denial_v1', 'consent_required');
      await SyncOperationAdmission.checkOwnership();
      // 저장이 성공한다.
      final saved = await SyncOperationAdmission.protectWrite(
        () async => 'saved',
      );
      expect(saved, 'saved');
      return 'continued';
    });
    expect(result, 'continued');
  });

  test('personal run stops on a personal denial revision', () async {
    await expectLater(
      personal(() async {
        await store.setMeta('access_denial_revision_v1', '8');
        await store.setMeta('access_explicit_denial_v1', 'db_owner_mismatch');
        await SyncOperationAdmission.checkOwnership();
        return 'unreached';
      }),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'sync_access_denied',
        ),
      ),
    );
  });

  test('personal run continues across grant/connection/epoch change', () async {
    await _setContext(store);
    final result = await personal(() async {
      await _setContext(store, grant: 'grant-2', connection: 'conn-2', epoch: 2);
      await SyncOperationAdmission.checkOwnership();
      return 'continued';
    });
    expect(result, 'continued');
  });

  test('personal run stops when the official dataset changes', () async {
    await _setContext(store);
    await expectLater(
      personal(() async {
        await _setContext(store, dataset: 'dataset-2');
        await SyncOperationAdmission.checkOwnership();
        return 'unreached';
      }),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'sync_context_changed',
        ),
      ),
    );
  });

  test('shared run still stops on a grant change', () async {
    await _setContext(store);
    await expectLater(
      shared(() async {
        await _setContext(store, grant: 'grant-2');
        await SyncOperationAdmission.checkOwnership();
        return 'unreached';
      }),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'sync_context_changed',
        ),
      ),
    );
  });

  test('cancelAll stops personal runs like before', () async {
    await expectLater(
      personal(() async {
        await SyncOperationAdmission.cancelAll(store);
        await SyncOperationAdmission.checkOwnership();
        return 'unreached';
      }),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'sync_cancelled',
        ),
      ),
    );
  });

  test('D220: ownership hold blocks shared run, not personal run', () async {
    await store.setMeta('db_incarnation', 'db-1');
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'db-1',
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': 'B',
      'login_instance': 'B-login',
    });
    SyncOperationAdmission.ownershipSessionsForTest = _OwnerReader();
    addTearDown(
      () => SyncOperationAdmission.ownershipSessionsForTest = null,
    );
    await store.setMeta(
      ownershipUploadKey('db-1', 'B'),
      '{"state":"blocked","reason":"ownership_conflict","inquiry_id":"OB1-ABCDEFGHIJKLMNOPQRSTUVWXYZ","revision":"7","blocked_at":"2026-11-03T08:00:00Z"}',
    );
    // 개인 수집은 보류 중에도 돈다.
    expect(await personal(() async => 'p-ok'), 'p-ok');
    // 공유는 막힌다.
    await expectLater(
      shared(() async => 'x'),
      throwsA(
        isA<SyncAdmissionDenied>().having(
          (e) => e.reason,
          'reason',
          SyncAdmissionReason.ownershipBlocked,
        ),
      ),
    );
  });
}

class _OwnerReader implements auth.AuthSessionReader {
  @override
  Future<auth.AuthSessionIdentity?> readIdentity() async =>
      auth.AuthSessionIdentity(owner: 'B', loginInstance: 'B-login');
}
