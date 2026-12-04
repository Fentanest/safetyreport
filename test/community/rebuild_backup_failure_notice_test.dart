import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/personal_rebuild_state.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';

class _NeverCollect extends RebuildEngine {
  int calls = 0;
  @override
  Future<RebuildRunOutcome> run({required String runId}) async {
    calls++;
    throw StateError('backup must precede collection');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  final cases = <({Object error, RebuildBackupFailureKind kind, String text})>[
    (
      error: const FileSystemException(
        'no space',
        'synthetic',
        OSError('ENOSPC', 28),
      ),
      kind: RebuildBackupFailureKind.storageFull,
      text: '휴대폰 저장공간이 부족해 백업을 만들지 못했어요. 공간을 확보한 뒤 다시 시도해 주세요.',
    ),
    (
      error: const DatabaseStorageBusy(),
      kind: RebuildBackupFailureKind.inUse,
      text: '다른 작업이 자료를 사용 중이라 백업을 만들지 못했어요. 그 작업이 끝난 뒤 다시 시도해 주세요.',
    ),
    (
      error: const FileSystemException(
        'unreadable',
        'synthetic',
        OSError('EACCES', 13),
      ),
      kind: RebuildBackupFailureKind.readWrite,
      text: '신고 내용을 읽거나 백업에 저장하지 못해 시작하지 않았어요. 다시 시도해도 같으면 오류 내용과 함께 문의해 주세요.',
    ),
    (
      error: const FormatException('snapshot values did not match'),
      kind: RebuildBackupFailureKind.validation,
      text:
          '백업을 제대로 확인하지 못해 시작하지 않았어요. 기존 자료와 백업은 그대로 두었어요. 다시 시도해도 같으면 오류 내용과 함께 문의해 주세요.',
    ),
    (
      error: StateError('rebuild_personal_db_changed'),
      kind: RebuildBackupFailureKind.sourceUnavailable,
      text:
          '백업할 신고 내용을 확인하지 못해 시작하지 않았어요. 다시 확인해 주세요. 계속 같으면 오류 내용과 함께 문의해 주세요.',
    ),
    (
      error: StateError('synthetic unknown'),
      kind: RebuildBackupFailureKind.unknown,
      text:
          '백업을 만들지 못해 다시 불러오기를 시작하지 않았어요. 기존 신고는 그대로예요. 다시 시도해도 같으면 오류 내용과 함께 문의해 주세요.',
    ),
  ];
  for (final c in cases) {
    test(
      'actual backup failure ${c.kind.name}: correct reason persists and collector starts zero',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'rebuild-backup-message-',
        );
        SharedPreferences.setMockInitialValues({});
        databaseFactory = databaseFactoryFfi;
        await databaseFactory.setDatabasesPath(dir.path);
        final store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
          path: '${dir.path}/community.db',
          factory: databaseFactoryFfi,
        );
        final engine = _NeverCollect();
        final rebuild = CommunityRebuild(
          store: store,
          localDatasetId: store.localDatasetId,
          sourceNamespace: () async => 'synthetic-official',
          personalCheck: () async => RebuildPersonalAccess.ready,
          gateFresh: () async => throw StateError('shared gate'),
          engine: engine,
          backup: (_) async => throw c.error,
        );
        try {
          expect(await rebuild.start(confirmedBy: 'test'), isFalse);
          expect(rebuild.state, RebuildStates.failed);
          expect(engine.calls, 0);
          expect(rebuild.job!['backup_ref'], isNull);
          expect(rebuild.notice, c.text);
          expect(rebuild.job!['last_error'], 'backup_failure:${c.kind.name}');
          await rebuild.refresh();
          expect(rebuild.notice, c.text);
          expect(
            await PersonalRebuildState.itemCounts(
              await LocalDbService.db,
              rebuild.job!['run_id'] as String,
            ),
            isEmpty,
          );
        } finally {
          rebuild.dispose();
          CommunityRebuildGuard.active = false;
          await LocalDbService.closeDb();
          await CommunityStore.closeForTest(store.path);
          await dir.delete(recursive: true);
        }
      },
    );
  }
  test(
    'legacy invalid backup code remains a validation failure, unknown text never means storage full',
    () {
      expect(
        const RebuildBackupResult(
          ok: false,
          error: 'backup_missing_or_invalid',
        ).failureKind,
        RebuildBackupFailureKind.validation,
      );
      expect(
        const RebuildBackupResult(ok: false, error: 'unclassified').failureKind,
        RebuildBackupFailureKind.unknown,
      );
    },
  );
}
