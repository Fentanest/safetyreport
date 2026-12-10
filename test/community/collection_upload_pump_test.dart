import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/manifest_result.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_background.dart'
    show ActiveUploadLease;
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'v3/normal_source_fixture.dart';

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

class _ThrowingCheckSharing extends SharingStatusService {
  _ThrowingCheckSharing(this.error);

  final Object error;

  @override
  Future<SharingStatus> check() async => throw error;

  @override
  Future<bool> mayQueryServer() async => true;
}

List<Map<String, Object?>> _records(List<String> lines) => lines
    .map(
      (line) =>
          (jsonDecode(line.substring('SR_U2 '.length)) as Map)
              .cast<String, Object?>(),
    )
    .toList();

Map<String, Object?>? _lastStall(List<String> lines, String code) {
  final stalls = _records(
    lines,
  ).where((row) => row['event'] == 'uploadStall' && row['code'] == code);
  return stalls.isEmpty ? null : stalls.last;
}

/// A timer that only fires when the test says so.
class _ManualTimer implements Timer {
  _ManualTimer(this.delay, this.callback);
  final Duration delay;
  final void Function() callback;
  var _active = true;

  @override
  bool get isActive => _active;
  @override
  int get tick => 0;
  @override
  void cancel() => _active = false;

  void fire() {
    if (!_active) return;
    _active = false;
    callback();
  }
}

/// A real collector-issued permit fixture. The collection is still running
/// while the returned body awaits, so its permit is live.
Future<NormalSourceFixture> _openCollectionFixture() async {
  final f = NormalSourceFixture();
  await f.open();
  await f.store.setMeta('db_incarnation', 'pump-participation-db');
  await f.store.setMeta(
    localCaptureOriginMetaKey,
    jsonEncode({
      'owner_id': f.scope.ownerId,
      'dataset_key': f.scope.datasetKey,
      'grant_id': f.scope.consentGrantId,
      'local_dataset_id': f.scope.localDatasetId,
      'db_incarnation': 'pump-participation-db',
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
  return f;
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
  });
  test(
    'unassembled or unselected pump has no builder, upload or timer',
    () async {
      SharedPreferences.setMockInitialValues({});
      var builds = 0;
      final controller = CommunityUploadController();
      controller.start(() async {
        builds++;
        return _Probe(() async {});
      });
      await controller.idle();
      expect(builds, 0);
      expect(controller.isStarted, isFalse);
      controller.start(() async {
        builds++;
        return _Probe(() async {});
      }, sharing: SharingStatusService());
      await controller.idle();
      expect(builds, 0);
      expect(controller.scheduledAt, isNull);
      controller.stop();
    },
  );
  test('a live upload lease defers before readiness or manifest', () async {
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    final now = DateTime.utc(2026, 12, 5, 12);
    final controller = CommunityUploadController(now: () => now);
    addTearDown(controller.stop);
    var builds = 0, readiness = 0, manifests = 0;
    final sharing = SharingStatusService(
      serverCheck: () async {
        readiness++;
        return SharingServerDecision.allowed;
      },
    );
    controller.start(
      () async {
        builds++;
        return _Probe(() async {});
      },
      sharing: sharing,
      prepareSharing: () async {
        manifests++;
        return const ManifestResult(ManifestStatus.ok);
      },
      activeLeaseUntil: () async => now.add(const Duration(minutes: 1)),
    );
    await controller.idle();
    expect(builds, 0);
    expect(readiness, 0);
    expect(manifests, 0);
    expect(
      controller.scheduledAt,
      now.add(CommunityUploadController.busyRetryDelay),
    );
  });
  test('manifest busy lease retries in five seconds, not the cooldown', () async {
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    final now = DateTime.utc(2026, 12, 5, 12);
    final controller = CommunityUploadController(now: () => now);
    addTearDown(controller.stop);
    var uploads = 0, builds = 0;
    final sharing = SharingStatusService(
      serverCheck: () async => SharingServerDecision.allowed,
    );
    controller.start(
      () async {
        builds++;
        return _Probe(() async {
          uploads++;
        });
      },
      sharing: sharing,
      prepareSharing: () async =>
          const ManifestResult(ManifestStatus.busyUploadLease),
      activeLeaseUntil: () async => null,
      nextSharingJobDue: () async => null,
    );
    await controller.idle();
    expect(builds, 1);
    expect(uploads, 0);
    expect(
      controller.scheduledAt,
      now.add(CommunityUploadController.busyRetryDelay),
    );
  });
  test(
    'headless collector gets same-isolate pump and real permit; HTTP is detached and seal rejects late SQL',
    () async {
      final f = NormalSourceFixture();
      await f.open();
      addTearDown(f.close);
      await f.store.setMeta('db_incarnation', 'headless-pump-db');
      await f.store.setMeta(
        localCaptureOriginMetaKey,
        jsonEncode({
          'owner_id': f.scope.ownerId,
          'dataset_key': f.scope.datasetKey,
          'grant_id': f.scope.consentGrantId,
          'local_dataset_id': f.scope.localDatasetId,
          'db_incarnation': 'headless-pump-db',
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
      final controller = CommunityUploadController();
      addTearDown(controller.stop);
      final rawStarted = Completer<void>(),
          rawRelease = Completer<void>(),
          lateDenied = Completer<void>();
      SyncSqlParticipation? original;
      int raw = 0, joined = 0, lateWrites = 0, prepared = 0;
      var independent = 0;
      CommunityUploadHooks.prepareCollectionUploadPump = () async {
        prepared++;
        if (controller.isStarted) return;
        controller.start(
          () async => _Probe(() async {}),
          sharing: f.sharing,
          buildParticipating: (permit) async => _Probe(() async {
            if (permit == null) {
              independent++;
              return;
            }
            original = permit;
            expect(SyncOperationAdmission.ownsCurrentSync, isFalse);
            expect(SyncOperationAdmission.hasOwner, isTrue);
            await permit.runSql(() async {
              expect(SyncOperationAdmission.ownsCurrentSync, isTrue);
              joined++;
            });
            raw++;
            rawStarted.complete();
            await rawRelease.future;
            try {
              await permit.runSql(() async {
                lateWrites++;
              });
            } on StateError {
              lateDenied.complete();
            }
          }),
        );
        CommunityUploadHooks.wakeParticipatingUpload =
            controller.wakeWithParticipation;
      };
      CommunityUploadHooks.wakeUpload = (_) =>
          throw StateError('legacy fallback forbidden');
      await SyncOperationAdmission.runPersonal(
        () => SyncEngine.withCollectionUploadPump(() async {
          final lease = await f.store.leaseRow('personal_sync');
          // This is the normal store boundary's wake hook. The real permit comes
          // from the wrapper's FLOW owner, never a caller-created token.
          await SyncEngine.finishCollectionUpload(isRebuild: true);
          await rawStarted.future;
          expect(raw, 1);
          expect(joined, 1);
          expect(original!.isLive, isTrue);
          await f.personal.insert('reports', {
            'ID': 'private-saved-during-raw-http',
          });
          expect(
            await f.store.leaseRow('personal_sync'),
            lease,
            reason: 'uploader acquires/renews/releases no extra personal lease',
          );
          expect(lateWrites, 0);
          final before = independent;
          controller.wakeWithParticipation('manual', participation: original);
          expect(independent, before, reason: 'the original HTTP is still held');
        }, sharing: f.sharing),
        null,
        openStore: () async => f.store,
      );
      expect(prepared, 1);
      expect(original!.isLive, isFalse);
      expect(await f.store.leaseRow('personal_sync'), isNull);
      final beforeRelease = independent;
      rawRelease.complete();
      await lateDenied.future;
      await controller.idle();
      expect(lateWrites, 0);
      expect(raw, 1);
      expect(independent, beforeRelease + 1);
      expect(await f.personal.query('reports'), hasLength(1));
    },
  );

  test('an unselected pump never reads either lease reader', () async {
    SharedPreferences.setMockInitialValues({});
    final controller = CommunityUploadController();
    addTearDown(controller.stop);
    var builds = 0, untilReads = 0, leaseReads = 0;
    controller.start(
      () async {
        builds++;
        return _Probe(() async {});
      },
      sharing: SharingStatusService(),
      activeLeaseUntil: () async {
        untilReads++;
        return null;
      },
      activeLease: () async {
        leaseReads++;
        return null;
      },
    );
    await controller.idle();
    expect(builds, 0, reason: 'never selected means no upload attempt');
    expect(untilReads, 0);
    expect(leaseReads, 0);
  });

  test('a busy manifest retry keeps the live collector permit', () async {
    final f = await _openCollectionFixture();
    addTearDown(f.close);
    final timers = <_ManualTimer>[];
    final controller = CommunityUploadController(
      makeTimer: (delay, callback) {
        final timer = _ManualTimer(delay, callback);
        timers.add(timer);
        return timer;
      },
    );
    addTearDown(controller.stop);
    var permitsHanded = 0;
    final permits = <SyncSqlParticipation?>[];
    CommunityUploadHooks.prepareCollectionUploadPump = () async {
      if (controller.isStarted) return;
      controller.start(
        () async => _Probe(() async {}),
        sharing: f.sharing,
        prepareSharing: () async {
          // Startup has no permit and finishes cleanly; the first collection
          // attempt hits a busy lease, and its retry proceeds with the permit.
          return permitsHanded == 1
              ? const ManifestResult(ManifestStatus.busyUploadLease)
              : const ManifestResult(ManifestStatus.ok);
        },
        buildParticipating: (permit) async {
          permits.add(permit);
          if (permit != null) permitsHanded++;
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
        // Let the pump's own startup attempt finish before the collection wake,
        // so the permit is handed to a fresh attempt, not the running one.
        await controller.idle();
        await SyncEngine.finishCollectionUpload(isRebuild: true);
        await controller.idle();
        final participating = permits.where((permit) => permit != null).toList();
        expect(
          participating.map((permit) => permit!.diagnosticSequence).toList(),
          hasLength(1),
        );
        final retry = timers.last;
        expect(retry.isActive, isTrue);
        expect(retry.delay, CommunityUploadController.busyRetryDelay);

        // The retry runs while the collection still holds its permit.
        retry.fire();
        await controller.idle();
        final afterRetry = permits
            .where((permit) => permit != null)
            .toList();
        expect(afterRetry, hasLength(2));
        expect(
          afterRetry[1]!.diagnosticSequence,
          afterRetry[0]!.diagnosticSequence,
          reason: 'the retry must reuse the live collector permit',
        );
        expect(afterRetry[1]!.isLive, isTrue);
      }, sharing: f.sharing),
      null,
      openStore: () async => f.store,
    );
  });

  test(
    'a non-participating wake during a participating run keeps the live permit',
    () async {
      final f = await _openCollectionFixture();
      addTearDown(f.close);
      final controller = CommunityUploadController();
      addTearDown(controller.stop);
      final permits = <SyncSqlParticipation?>[];
      var independent = 0;
      var woke = false;
      CommunityUploadHooks.prepareCollectionUploadPump = () async {
        if (controller.isStarted) return;
        controller.start(
          () async => _Probe(() async {}),
          sharing: f.sharing,
          buildParticipating: (permit) async {
            permits.add(permit);
            if (permit == null) independent++;
            return _Probe(() async {
              if (permit != null && !woke) {
                woke = true;
                controller.wake('recovery');
              }
            });
          },
        );
        CommunityUploadHooks.wakeParticipatingUpload =
            controller.wakeWithParticipation;
      };
      CommunityUploadHooks.wakeUpload = (_) =>
          throw StateError('legacy fallback forbidden');

      await SyncOperationAdmission.runPersonal(
        () => SyncEngine.withCollectionUploadPump(() async {
          // Let the pump's own startup attempt finish first so the collection
          // permit is handed to a fresh attempt.
          await controller.idle();
          await SyncEngine.finishCollectionUpload(isRebuild: true);
          await controller.idle();
          final participating = permits
              .where((permit) => permit != null)
              .toList();
          expect(
            participating,
            hasLength(2),
            reason: 'the queued wake runs one more attempt',
          );
          expect(
            participating[1]!.diagnosticSequence,
            participating[0]!.diagnosticSequence,
            reason: 'the running collection keeps its permit across the wake',
          );
          expect(independent, 1, reason: 'only the startup attempt is independent');
          expect(permits, hasLength(3));
        }, sharing: f.sharing),
        null,
        openStore: () async => f.store,
      );
    },
  );

  test(
    'requestWakeAt moving an armed busy retry keeps its live permit',
    () async {
      final f = await _openCollectionFixture();
      addTearDown(f.close);
      final timers = <_ManualTimer>[];
      final controller = CommunityUploadController(
        makeTimer: (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        },
      );
      addTearDown(controller.stop);
      final permits = <SyncSqlParticipation?>[];
      CommunityUploadHooks.prepareCollectionUploadPump = () async {
        if (controller.isStarted) return;
        controller.start(
          () async => _Probe(() async {}),
          sharing: f.sharing,
          prepareSharing: () async => permits.any((p) => p != null)
              ? const ManifestResult(ManifestStatus.busyUploadLease)
              : const ManifestResult(ManifestStatus.ok),
          buildParticipating: (permit) async {
            permits.add(permit);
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
          final armed = permits.where((permit) => permit != null).toList();
          expect(armed, hasLength(1));
          final due = controller.scheduledAt;
          expect(due, isNotNull);

          // A durable job moves the retry earlier while the permit waits on it.
          controller.requestWakeAt(due!.subtract(const Duration(seconds: 1)));
          final moved = timers.last;
          expect(moved.isActive, isTrue);
          moved.fire();
          await controller.idle();

          final after = permits.where((permit) => permit != null).toList();
          expect(
            after.map((permit) => permit!.diagnosticSequence).toList(),
            hasLength(2),
            reason: 'the earlier wake must still carry the live permit',
          );
          expect(
            after[1]!.diagnosticSequence,
            after[0]!.diagnosticSequence,
          );
          expect(after[1]!.isLive, isTrue);
        }, sharing: f.sharing),
        null,
        openStore: () async => f.store,
      );
    },
  );

  test(
    'a newer collector permit replaces the armed one and is the one consumed',
    () async {
      final f = await _openCollectionFixture();
      addTearDown(f.close);
      final timers = <_ManualTimer>[];
      final controller = CommunityUploadController(
        makeTimer: (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        },
      );
      addTearDown(controller.stop);
      final lines = <String>[];
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.resetParticipationForTest();
      RuntimeDiagnostics.resetUploadStallsForTest();
      RuntimeDiagnostics.sink = (line) {
        previousSink?.call(line);
        lines.add(line);
      };
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);

      final permits = <SyncSqlParticipation?>[];
      CommunityUploadHooks.prepareCollectionUploadPump = () async {
        if (controller.isStarted) return;
        controller.start(
          () async => _Probe(() async {}),
          sharing: f.sharing,
          prepareSharing: () async => permits.any((p) => p != null)
              ? const ManifestResult(ManifestStatus.busyUploadLease)
              : const ManifestResult(ManifestStatus.ok),
          buildParticipating: (permit) async {
            permits.add(permit);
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
          final armed = permits.singleWhere(
            (permit) => permit != null,
          )!;
          expect(controller.scheduledAt, isNotNull);

          // A second, distinct live permit arrives while the first waits on the
          // timer. The old one is dropped, never queued next to the new one.
          final newer = SyncOperationAdmission.issueSqlParticipation();
          expect(newer, isNotNull);
          expect(
            newer!.diagnosticSequence,
            isNot(armed.diagnosticSequence),
          );
          controller.wakeWithParticipation('manual', participation: newer);
          await controller.idle();

          final newerBuilds = permits
              .where(
                (permit) =>
                    permit?.diagnosticSequence == newer.diagnosticSequence,
              )
              .toList();
          expect(newerBuilds, hasLength(1));

          final records = lines
              .map(
                (line) =>
                    jsonDecode(line.substring('SR_U2 '.length)) as Map,
              )
              .where((row) => row['event'] == 'participation')
              .where(
                (row) => row['permit'] == armed.diagnosticSequence,
              )
              .toList();
          expect(
            records.where(
              (row) =>
                  row['stage'] == 'discarded' && row['reason'] == 'replaced',
            ),
            hasLength(1),
            reason: 'the replaced permit is discarded, not carried',
          );

          // The timer now holds the newer permit: firing it consumes the newer
          // one, so the replaced permit never runs again.
          timers.last.fire();
          await controller.idle();
          expect(
            permits
                .where(
                  (permit) =>
                      permit?.diagnosticSequence == newer.diagnosticSequence,
                )
                .length,
            2,
          );
          expect(
            permits
                .where(
                  (permit) =>
                      permit?.diagnosticSequence ==
                      armed.diagnosticSequence,
                )
                .length,
            1,
            reason: 'the replaced permit is never handed to a later attempt',
          );
        }, sharing: f.sharing),
        null,
        openStore: () async => f.store,
      );
    },
  );

  test(
    'an unselected sharing wait is observed, not an error, with no retry',
    () async {
      SharedPreferences.setMockInitialValues({});
      RuntimeDiagnostics.resetUploadStallsForTest();
      final lines = <String>[];
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.sink = (line) {
        previousSink?.call(line);
        lines.add(line);
      };
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);
      final controller = CommunityUploadController();
      addTearDown(controller.stop);
      var builds = 0, serverChecks = 0;
      controller.start(
        () async {
          builds++;
          return _Probe(() async {});
        },
        sharing: SharingStatusService(
          serverCheck: () async {
            serverChecks++;
            return SharingServerDecision.allowed;
          },
        ),
      );
      await controller.idle();
      expect(builds, 0);
      expect(serverChecks, 0, reason: 'an unselected phone performs no server read');
      expect(controller.scheduledAt, isNull);
      final stall = _lastStall(lines, 'sharing_not_allowed')!;
      expect(stall['stage'], 'observed');
      expect(stall.containsKey('error'), isFalse);
    },
  );

  test('a pump started without the assembled service is a wiring error', () async {
    SharedPreferences.setMockInitialValues({});
    RuntimeDiagnostics.resetUploadStallsForTest();
    final lines = <String>[];
    final previousSink = RuntimeDiagnostics.sink;
    RuntimeDiagnostics.sink = (line) {
      previousSink?.call(line);
      lines.add(line);
    };
    addTearDown(() => RuntimeDiagnostics.sink = previousSink);
    final controller = CommunityUploadController();
    addTearDown(controller.stop);
    var builds = 0;
    controller.start(() async {
      builds++;
      return _Probe(() async {});
    });
    await controller.idle();
    expect(builds, 0);
    expect(controller.scheduledAt, isNull);
    final stall = _lastStall(lines, 'upload_sharing_unbound')!;
    expect(stall['stage'], 'error');
  });

  test('a sharing.check exception is an upload stall error, not a wait', () async {
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    RuntimeDiagnostics.resetUploadStallsForTest();
    final lines = <String>[];
    final previousSink = RuntimeDiagnostics.sink;
    RuntimeDiagnostics.sink = (line) {
      previousSink?.call(line);
      lines.add(line);
    };
    addTearDown(() => RuntimeDiagnostics.sink = previousSink);
    final controller = CommunityUploadController();
    addTearDown(controller.stop);
    final failure = StateError('check_failed');
    var builds = 0;
    controller.start(
      () async {
        builds++;
        return _Probe(() async {});
      },
      sharing: _ThrowingCheckSharing(failure),
    );
    await controller.idle();
    expect(builds, 0);
    final stall = _records(
      lines,
    ).lastWhere(
      (row) =>
          row['event'] == 'uploadStall' &&
          row['phase'] == 'sharingActive' &&
          row['error'] == 'state',
    );
    expect(stall['stage'], 'error');
    expect(stall['code'], 'unexpected');
  });

  test(
    'realtime wakes inside a busy retry window join one five-second wait',
    () async {
      final f = await _openCollectionFixture();
      addTearDown(f.close);
      SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
      RuntimeDiagnostics.resetUploadStallsForTest();
      final lines = <String>[];
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.sink = (line) {
        previousSink?.call(line);
        lines.add(line);
      };
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);

      var now = DateTime.utc(2026, 12, 9, 12);
      var leaseActive = true;
      final leaseUntil = now.add(const Duration(minutes: 1));
      final timers = <_ManualTimer>[];
      final controller = CommunityUploadController(
        now: () => now,
        makeTimer: (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        },
      );
      addTearDown(controller.stop);
      var leaseReads = 0, uploads = 0;
      final permits = <SyncSqlParticipation?>[];

      await SyncOperationAdmission.runPersonal(
        () async {
          controller.start(
            () async => _Probe(() async {}),
            sharing: f.sharing,
            prepareSharing: () async => const ManifestResult(ManifestStatus.ok),
            activeLease: () async {
              leaseReads++;
              return leaseActive
                  ? ActiveUploadLease(
                      until: leaseUntil,
                      scope: UploadLeaseScope.sameProcess,
                    )
                  : null;
            },
            buildParticipating: (permit) async {
              permits.add(permit);
              return _Probe(() async {
                uploads++;
              });
            },
            nextSharingJobDue: () async => null,
          );
          await controller.idle();

          // The first attempt saw the other run's upload lease once and armed
          // the single five-second retry.
          expect(leaseReads, 1);
          expect(timers, hasLength(1));
          expect(timers.single.delay, CommunityUploadController.busyRetryDelay);
          expect(
            _records(
              lines,
            ).where((row) => row['event'] == 'uploadRun' && row['stage'] == 'ended' && row['reason'] == 'busy_other_run'),
            hasLength(1),
          );

          // Five realtime wakes, one second apart, each handing a live permit.
          // They must not cancel the busy timer or read the lease again.
          SyncSqlParticipation? lastPermit;
          for (var i = 0; i < 5; i++) {
            now = now.add(const Duration(seconds: 1));
            final permit = SyncOperationAdmission.issueSqlParticipation();
            expect(permit, isNotNull);
            lastPermit = permit;
            controller.wakeWithParticipation('realtime', participation: permit);
            await controller.idle();
          }
          expect(leaseReads, 1, reason: 'no extra lease read while waiting');
          expect(timers, hasLength(1), reason: 'the five-second timer survived');
          expect(
            _records(
              lines,
            ).where((row) => row['event'] == 'uploadRun' && row['stage'] == 'ended' && row['reason'] == 'busy_other_run'),
            hasLength(1),
            reason: 'only the first attempt recorded busy_other_run',
          );

          // The busy window expires and the lease is gone: the newest live
          // permit is the one that uploads.
          leaseActive = false;
          now = now.add(const Duration(seconds: 1));
          timers.single.fire();
          await controller.idle();
          expect(leaseReads, 2);
          expect(uploads, 1);
          expect(permits.where((p) => p != null), hasLength(1));
          expect(
            permits.singleWhere((p) => p != null)!.diagnosticSequence,
            lastPermit!.diagnosticSequence,
          );
        },
        null,
        openStore: () async => f.store,
      );
    },
  );

  test('a manual wake bypasses a live busy retry window', () async {
    final f = await _openCollectionFixture();
    addTearDown(f.close);
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    var now = DateTime.utc(2026, 12, 9, 13);
    var leaseActive = true;
    final leaseUntil = now.add(const Duration(minutes: 1));
    final timers = <_ManualTimer>[];
    final controller = CommunityUploadController(
      now: () => now,
      makeTimer: (delay, callback) {
        final timer = _ManualTimer(delay, callback);
        timers.add(timer);
        return timer;
      },
    );
    addTearDown(controller.stop);
    var leaseReads = 0, uploads = 0;

    await SyncOperationAdmission.runPersonal(
      () async {
        controller.start(
          () async => _Probe(() async {}),
          sharing: f.sharing,
          prepareSharing: () async => const ManifestResult(ManifestStatus.ok),
          activeLease: () async {
            leaseReads++;
            return leaseActive
                ? ActiveUploadLease(
                    until: leaseUntil,
                    scope: UploadLeaseScope.sameProcess,
                  )
                : null;
          },
          buildParticipating: (permit) async =>
              _Probe(() async => uploads++),
          nextSharingJobDue: () async => null,
        );
        await controller.idle();
        expect(leaseReads, 1);
        expect(timers, hasLength(1));

        // The user presses the manual retry: it must re-check now, not wait
        // for the busy timer.
        leaseActive = false;
        controller.wakeWithParticipation('manual');
        await controller.idle();
        expect(leaseReads, 2, reason: 'manual re-checks immediately');
        expect(uploads, 1);
        expect(timers.single.isActive, isFalse);
      },
      null,
      openStore: () async => f.store,
    );
  });

  test(
    'S20U 2.7.24 18:02 boundary: first cross-isolate lease contention still logs one busy_other_run while intra-window wakes join it',
    () async {
      final f = await _openCollectionFixture();
      addTearDown(f.close);
      SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
      RecentFailureBuffer.resetForTest();
      addTearDown(RecentFailureBuffer.resetForTest);
      var now = DateTime.utc(2026, 12, 9, 9, 2, 16);
      final leaseUntil = now.add(const Duration(seconds: 112));
      final timers = <_ManualTimer>[];
      final lines = <String>[];
      RuntimeDiagnostics.resetUploadStallsForTest();
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.sink = lines.add;
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);
      final controller = CommunityUploadController(
        now: () => now,
        makeTimer: (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        },
      );
      addTearDown(controller.stop);

      controller.start(
        () async => _Probe(() async {}),
        sharing: f.sharing,
        prepareSharing: () async => const ManifestResult(ManifestStatus.ok),
        activeLease: () async => ActiveUploadLease(
          until: leaseUntil,
          scope: UploadLeaseScope.sameProcess,
        ),
        nextSharingJobDue: () async => null,
      );
      await controller.idle();
      // Repeated realtime/recovery wakes inside the 5s busy window must not add
      // extra busy_other_run stalls, while the initial contention stays visible.
      now = now.add(const Duration(seconds: 1));
      controller.wakeWithParticipation('realtime');
      now = now.add(const Duration(seconds: 1));
      controller.wakeWithParticipation('recovery');
      await controller.idle();

      final stalls = lines
          .map((l) => jsonDecode(l.substring('SR_U2 '.length)) as Map)
          .where((m) => m['event'] == 'uploadStall' && m['code'] == 'busy_other_run')
          .toList();
      expect(stalls, hasLength(1));
      expect(RecentFailureBuffer.summary(), contains('uploadStall/preflight | code=busy_other_run (1건)'));
      expect(timers, hasLength(1));
    },
  );

  test(
    'S20U 2.7.24 18:22 boundary: superseded device (mayQuery=true, writerDecision=denied) keeps uploadStall error while unselected (!mayQuery) stays observed and out of RecentFailureBuffer',
    () async {
      final f = await _openCollectionFixture();
      addTearDown(f.close);
      RecentFailureBuffer.resetForTest();
      addTearDown(RecentFailureBuffer.resetForTest);
      final lines = <String>[];
      RuntimeDiagnostics.resetUploadStallsForTest();
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.sink = lines.add;
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);

      // Case 1: unselected device (!mayQuery) — expected local choice, no error
      SharedPreferences.setMockInitialValues({'sharing_selected_v1': false});
      final unselected = CommunityUploadController(
        makeTimer: (delay, cb) => _ManualTimer(delay, cb),
      );
      addTearDown(unselected.stop);
      unselected.start(
        () async => _Probe(() async {}),
        sharing: f.sharing,
        writerDecision: () => SharingServerDecision.denied,
        nextSharingJobDue: () async => null,
      );
      await unselected.idle();
      final unselectedStalls = lines
          .map((l) => jsonDecode(l.substring('SR_U2 '.length)) as Map)
          .where((m) => m['event'] == 'uploadStall')
          .toList();
      expect(unselectedStalls, hasLength(1));
      expect(unselectedStalls.single['stage'], 'observed');
      expect(unselectedStalls.single['code'], 'sharing_not_allowed');
      expect(RecentFailureBuffer.summary(), isEmpty);

      // Case 2: selected device superseded by another phone (mayQuery=true,
      // writerDecision=denied) — real server refusal, not covered up by #39.
      lines.clear();
      RuntimeDiagnostics.resetUploadStallsForTest();
      SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
      final f2 = await _openCollectionFixture();
      addTearDown(f2.close);
      final superseded = CommunityUploadController(
        makeTimer: (delay, cb) => _ManualTimer(delay, cb),
      );
      addTearDown(superseded.stop);
      superseded.start(
        () async => _Probe(() async {}),
        sharing: f2.sharing,
        writerDecision: () => SharingServerDecision.denied,
        nextSharingJobDue: () async => null,
      );
      await superseded.idle();
      final stalls = lines
          .map((l) => jsonDecode(l.substring('SR_U2 '.length)) as Map)
          .where(
            (m) =>
                m['event'] == 'uploadStall' &&
                m['stage'] == 'error' &&
                m['phase'] == 'sharingActive' &&
                m['code'] == 'sharing_not_allowed',
          )
          .toList();
      expect(stalls, hasLength(1));
      expect(
        RecentFailureBuffer.summary(),
        contains('uploadStall/sharingActive | code=sharing_not_allowed (1건)'),
      );
    },
  );
}
