import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/manifest_result.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';

import '../v3/normal_source_fixture.dart';

class _Probe implements CommunityUploader {
  _Probe(this.run);
  final Future<void> Function() run;
  @override
  Future<UploadRunResult> requestCommunityUpload(String trigger) async {
    await run();
    return const UploadRunResult(runId: 'synthetic', result: 'no_pending');
  }

  @override
  Future<DateTime?> nextDueAt() async => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() {
    CommunityUploadHooks.wakeUpload = null;
    CommunityUploadHooks.wakeParticipatingUpload = null;
    CommunityUploadHooks.prepareCollectionUploadPump = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    RuntimeDiagnostics.sink = null;
    RuntimeDiagnostics.enabled = true;
  });

  test('a collector permit is issued, handed and consumed in order; an ended '
      'permit is not handed or consumed', () async {
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    final f = NormalSourceFixture();
    await f.open();
    addTearDown(f.close);
    await f.store.setMeta('db_incarnation', 'participation-db');
    await f.store.setMeta(
      localCaptureOriginMetaKey,
      jsonEncode({
        'owner_id': f.scope.ownerId,
        'dataset_key': f.scope.datasetKey,
        'grant_id': f.scope.consentGrantId,
        'local_dataset_id': f.scope.localDatasetId,
        'db_incarnation': 'participation-db',
        'contributor_fingerprint': f.context['contributor_fingerprint'],
        'connection_id': f.context['connection_id'],
        'writer_epoch': f.context['writer_epoch'],
        'revocation_revision': 0,
      }),
    );
    f.sharing = SharingStatusService(
      store: f.store,
      serverCheck: () async => SharingServerDecision.allowed,
    );
    SyncEngine.openCommunityStoreForTest = () async => f.store;
    SyncEngine.projectNamespaceForTest = f.scope.projectNamespace;
    SyncEngine.retryFileForTest = File('${f.dir.path}/retry.json');

    final lines = <String>[];
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = lines.add;
    RuntimeDiagnostics.resetParticipationForTest();
    RuntimeDiagnostics.resetUploadStallsForTest();

    final controller = CommunityUploadController();
    addTearDown(controller.stop);
    final built = Completer<SyncSqlParticipation?>();
    var independent = 0;
    SyncSqlParticipation? permit;
    CommunityUploadHooks.prepareCollectionUploadPump = () async {
      if (controller.isStarted) return;
      controller.start(
        () async => _Probe(() async {}),
        sharing: f.sharing,
        buildParticipating: (value) async {
          if (value == null) {
            independent++;
          } else {
            permit = value;
            if (!built.isCompleted) built.complete(value);
          }
          return _Probe(() async {});
        },
      );
      CommunityUploadHooks.wakeParticipatingUpload =
          controller.wakeWithParticipation;
    };
    CommunityUploadHooks.wakeUpload = (_) =>
        throw StateError('legacy fallback forbidden');

    await SyncOperationAdmission.runPersonal(
      () => SyncEngine.withCollectionUploadPump(() async {
        await SyncEngine.finishCollectionUpload(isRebuild: true);
        final consumed = await built.future;
        expect(consumed, isNotNull);
        expect(consumed!.isLive, isTrue);
      }, sharing: f.sharing),
      null,
      openStore: () async => f.store,
    );
    await controller.idle();

    final issued = permit!;
    expect(issued.isLive, isFalse);
    final seq = issued.diagnosticSequence;
    final stages = lines
        .map((line) => jsonDecode(line.substring('SR_U2 '.length)) as Map)
        .where((row) => row['event'] == 'participation')
        .toList();
    final order = <String>[];
    for (final row in stages) {
      if (row['permit'] == seq) order.add(row['stage'] as String);
    }
    expect(order, containsAllInOrder(['issued', 'handed', 'consumed']));

    // The collector has ended. A queued wake with its permit must record
    // the end and continue with an independent attempt, not consume it.
    final before = independent;
    final consumedBefore = order.where((stage) => stage == 'consumed').length;
    controller.wakeWithParticipation('manual', participation: issued);
    await controller.idle();
    final after = lines
        .map((line) => jsonDecode(line.substring('SR_U2 '.length)) as Map)
        .where((row) => row['event'] == 'participation')
        .toList();
    expect(
      after.where((row) => row['permit'] == seq && row['stage'] == 'ended'),
      hasLength(1),
    );
    expect(
      after
          .where((row) => row['permit'] == seq && row['stage'] == 'consumed')
          .length,
      consumedBefore,
      reason: 'an ended permit is never consumed',
    );
    expect(independent, before + 1);

    // No lease owner, uuid or account text enters the permit records.
    final encoded = lines.join('\n');
    expect(
      RegExp(
        r'\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b',
      ).hasMatch(encoded),
      isFalse,
    );
    expect(encoded, isNot(contains('33333333')));
    expect(encoded, isNot(contains(f.scope.ownerId)));
  });

  test(
    'stopping while a busy retry timer holds a live permit discards it as stopped',
    () async {
      SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
      final f = NormalSourceFixture();
      await f.open();
      addTearDown(f.close);
      await f.store.setMeta('db_incarnation', 'participation-stop-db');
      await f.store.setMeta(
        localCaptureOriginMetaKey,
        jsonEncode({
          'owner_id': f.scope.ownerId,
          'dataset_key': f.scope.datasetKey,
          'grant_id': f.scope.consentGrantId,
          'local_dataset_id': f.scope.localDatasetId,
          'db_incarnation': 'participation-stop-db',
          'contributor_fingerprint': f.context['contributor_fingerprint'],
          'connection_id': f.context['connection_id'],
          'writer_epoch': f.context['writer_epoch'],
          'revocation_revision': 0,
        }),
      );
      f.sharing = SharingStatusService(
        store: f.store,
        serverCheck: () async => SharingServerDecision.allowed,
      );
      SyncEngine.openCommunityStoreForTest = () async => f.store;
      SyncEngine.projectNamespaceForTest = f.scope.projectNamespace;
      SyncEngine.retryFileForTest = File('${f.dir.path}/retry.json');

      final lines = <String>[];
      RuntimeDiagnostics.enabled = true;
      RuntimeDiagnostics.sink = lines.add;
      RuntimeDiagnostics.resetParticipationForTest();
      RuntimeDiagnostics.resetUploadStallsForTest();

      final controller = CommunityUploadController();
      addTearDown(controller.stop);
      SyncSqlParticipation? permit;
      var attempts = 0;
      CommunityUploadHooks.prepareCollectionUploadPump = () async {
        if (controller.isStarted) return;
        controller.start(
          () async => _Probe(() async {}),
          sharing: f.sharing,
          prepareSharing: () async {
            if (permit == null) {
              return const ManifestResult(ManifestStatus.ok);
            }
            attempts++;
            // Collection attempts stay contended while the collection holds the
            // permit, so the retry timer is armed with it.
            return const ManifestResult(ManifestStatus.busyUploadLease);
          },
          buildParticipating: (value) async {
            if (value != null) permit = value;
            return _Probe(() async {});
          },
        );
        CommunityUploadHooks.wakeParticipatingUpload =
            controller.wakeWithParticipation;
      };
      CommunityUploadHooks.wakeUpload = (_) =>
          throw StateError('legacy fallback forbidden');

      await SyncOperationAdmission.runPersonal(
        () => SyncEngine.withCollectionUploadPump(() async {
          await controller.idle();
          await SyncEngine.finishCollectionUpload(isRebuild: true);
          await controller.idle();
          expect(attempts, greaterThanOrEqualTo(1));
          expect(permit, isNotNull);
          expect(
            controller.scheduledAt,
            isNotNull,
            reason: 'the busy retry timer is waiting with the live permit',
          );
          controller.stop();
        }, sharing: f.sharing),
        null,
        openStore: () async => f.store,
      );

      final seq = permit!.diagnosticSequence;
      final records = lines
          .map((line) => jsonDecode(line.substring('SR_U2 '.length)) as Map)
          .where((row) => row['event'] == 'participation')
          .where((row) => row['permit'] == seq)
          .toList();
      expect(
        records.where(
          (row) =>
              row['stage'] == 'discarded' && row['reason'] == 'stopped',
        ),
        hasLength(1),
        reason: 'a permit armed on a timer is not silently lost on stop',
      );
    },
  );
}
