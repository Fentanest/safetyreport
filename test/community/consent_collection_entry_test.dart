import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Uploads implements ShareUploadService {
  final calls = <(ShareUploadScope, ShareUploadStartReason)>[];
  Object? failure;
  @override
  Future<ShareUploadProgress?> startOrResume(
    ShareUploadScope scope, {
    required ShareUploadStartReason reason,
  }) async {
    calls.add((scope, reason));
    if (failure != null) throw failure!;
    return null; // no progress is asserted by this delegate-only test double
  }

  @override
  Future<ShareUploadProgress?> readProgress(ShareUploadScope scope) async =>
      null;
  @override
  Future<ShareUploadProgress?> pause(ShareUploadScope scope) async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharingStatusService sharing;
  late _Uploads uploads;
  final scope = ShareUploadScope(
    projectNamespace: 'project',
    ownerId: 'owner',
    datasetKey: 'dataset',
    localDatasetId: 'local',
    consentGrantId: 'new-grant',
  );
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    uploads = _Uploads();
    sharing = SharingStatusService(
      serverCheck: () async => SharingServerDecision.allowed,
    );
  });
  test(
    'unselected entry calls no server and creates no full-sync job',
    () async {
      var checks = 0;
      sharing = SharingStatusService(
        serverCheck: () async {
          checks++;
          return SharingServerDecision.allowed;
        },
      );
      await expectLater(
        ConsentCatchup(
          sharing: sharing,
          uploads: uploads,
        ).startOrResume(scope, reason: ShareUploadStartReason.consentGranted),
        throwsA(isA<AuthFenceWait>()),
      );
      expect(uploads.calls, isEmpty);
      expect(checks, 0);
    },
  );
  test(
    'final consent and pending recovery delegate exact scope/reason to one service',
    () async {
      await sharing.markSharingSelected();
      final entry = ConsentCatchup(sharing: sharing, uploads: uploads);
      for (final reason in [
        ShareUploadStartReason.consentGranted,
        ShareUploadStartReason.recoverPending,
      ]) {
        expect(await entry.startOrResume(scope, reason: reason), isNull);
        expect(identical(uploads.calls.last.$1, scope), isTrue);
        expect(uploads.calls.last.$2, reason);
      }
      expect(uploads.calls, hasLength(2));
    },
  );
  test(
    'new-grant entry never copies or rewrites old-grant raw, queue or receipt evidence',
    () async {
      sqfliteFfiInit();
      final dir = await Directory.systemTemp.createTemp('consent-entry-');
      final store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
        path: '${dir.path}/community.db',
        factory: databaseFactoryFfi,
      );
      try {
        await store.setMeta(
          'old-grant-frozen-evidence',
          'immutable-old-request-and-ack',
        );
        await store.setMeta(
          'consent_catchup:old-account:old-grant:dataset',
          'pending-old-job',
        );
        await store.db.insert('source_journal', {
          'event_id': 'old-event',
          'project_namespace': 'project',
          'local_dataset_id': 'local',
          'source_report_id': 'old-report',
          'source_revision': 1,
          'event_type': 'observed',
          'captured_at': '2026-11-14T00:00:00Z',
          'capture_trigger': 'fixture',
          'schema_version': 1,
          'parser_version': 1,
          'payload_json': '{"fixture":"old"}',
          'payload_sha256': 'a' * 64,
          'eligible': 0,
          'personal_save_state': 'saved',
          'consent_grant_id': 'old-grant',
          'connection_id': 'old-connection',
          'writer_epoch': 1,
          'raw_event_json': '{"fixture":"immutable-old-raw"}',
          'ack_status': 'published',
          'receipt_id': 'old-receipt',
        });
        await store.db.insert('outbox', {
          'event_id': 'old-event',
          'state': 'pending',
          'attempt_count': 0,
          'enqueued_trigger': 'fixture',
          'enqueued_at': '2026-11-14T00:00:00Z',
        });
        final before = await store.db.query('meta', orderBy: 'key');
        final oldJournal = await store.db.query('source_journal');
        final oldOutbox = await store.db.query('outbox');
        await sharing.markSharingSelected();
        await ConsentCatchup(
          sharing: sharing,
          uploads: uploads,
        ).startOrResume(scope, reason: ShareUploadStartReason.consentGranted);
        expect(await store.db.query('meta', orderBy: 'key'), before);
        expect(await store.db.query('source_journal'), oldJournal);
        expect(await store.db.query('outbox'), oldOutbox);
        expect(uploads.calls.single.$1.consentGrantId, 'new-grant');
      } finally {
        await CommunityStore.closeForTest(store.path);
        await dir.delete(recursive: true);
      }
    },
  );
  test('original service failure is not a fake completion', () async {
    await sharing.markSharingSelected();
    final error = StateError('original-service-failure');
    uploads.failure = error;
    await expectLater(
      ConsentCatchup(
        sharing: sharing,
        uploads: uploads,
      ).startOrResume(scope, reason: ShareUploadStartReason.consentGranted),
      throwsA(same(error)),
    );
  });
}
