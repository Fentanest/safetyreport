import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'v3/normal_source_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'collection finish joins no HTTP; final HTTP drain starts only outside admission',
    () async {
      final f = NormalSourceFixture();
      await f.open();
      addTearDown(f.close);
      addTearDown(() {
        CommunityUploadHooks.uploadBeforeSync = null;
        CommunityUploadHooks.wakeUpload = null;
      });
      final started = Completer<void>(), http = Completer<void>();
      var requests = 0, wakes = 0;
      CommunityUploadHooks.wakeUpload = (_) {
        wakes++;
      };
      CommunityUploadHooks.uploadBeforeSync = () async {
        requests++;
        expect(SyncOperationAdmission.ownsCurrentSync, isFalse);
        expect(await f.store.leaseRow('personal_sync'), isNull);
        started.complete();
        await http.future;
        return (
          run: const UploadRunResult(runId: 'synthetic', result: 'sent'),
          remaining: 0,
        );
      };
      await SyncOperationAdmission.run(
        () async {
          final before = await f.store.leaseRow('personal_sync');
          expect(before, isNotNull);
          await SyncEngine.finishCollectionUpload(isRebuild: false);
          await SyncEngine.uploadCapturedAfterSync();
          expect(requests, 0);
          expect(wakes, 2);
          expect(await f.store.leaseRow('personal_sync'), before);
        },
        null,
        openStore: () async => f.store,
      );
      final drain = SyncEngine.finishCollectionUpload(isRebuild: false);
      await started.future;
      expect(requests, 1);
      // Another personal operation can acquire/save while upload HTTP is held.
      await SyncOperationAdmission.run(
        () async {
          await f.personal.insert('reports', {
            'ID': 'personal-during-shared-http',
          });
        },
        null,
        openStore: () async => f.store,
      );
      expect(
        await f.personal.query(
          'reports',
          where: 'ID=?',
          whereArgs: ['personal-during-shared-http'],
        ),
        hasLength(1),
      );
      http.complete();
      await drain;
    },
  );
}
