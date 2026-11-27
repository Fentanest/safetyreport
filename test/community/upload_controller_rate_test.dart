import 'dart:async';
import 'dart:convert';
import 'sharing_fixture.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart'
    show AuthFenceWait;
import 'package:safetyreport/community/capture/community_capture.dart'
    show CaptureStoreUnavailable;
import 'package:safetyreport/community/manifest_result.dart';
// D124 (U2 S20): the upload controller must not re-run at once when the next-due time computed from state is
// already past after a run that could not act on it (observed ~143 runs/min on the device).
// ignore_for_file: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';

class _Fake implements CommunityUploader {
  _Fake(this.result, this.due, this.onRun);
  final String result;
  final DateTime? Function() due;
  final void Function() onRun;
  int runs = 0;
  final triggers = <String>[];
  @override
  Future<UploadRunResult> requestCommunityUpload(String trigger) async {
    runs++;
    triggers.add(trigger);
    onRun();
    return UploadRunResult(runId: 'r$runs', result: result);
  }

  @override
  Future<DateTime?> nextDueAt() async => due();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PendingSharing extends AllowedSharing {
  Completer<SharingStatus>? pending;

  @override
  Future<SharingStatus> check() => pending?.future ?? super.check();
}

void main() {
  final base = DateTime.utc(2026, 11, 5, 0, 0);
  setUp(RuntimeDiagnostics.resetUploadStallsForTest);

  for (final stopBeforeReplacing in [false, true]) {
    test(
      'rewiring preserves the manual trigger unless the pump was stopped ($stopBeforeReplacing)',
      () async {
        final uploader = _Fake('sent', () => null, () {});
        final controller = CommunityUploadController();
        addTearDown(controller.stop);
        final oldSharing = _PendingSharing();
        controller.start(() async => uploader, sharing: oldSharing);
        await controller.idle();
        uploader.triggers.clear();
        final pending = oldSharing.pending = Completer<SharingStatus>();
        controller.wake('manual');
        if (stopBeforeReplacing) controller.stop();
        controller.start(() async => uploader, sharing: AllowedSharing());
        pending.complete(
          const SharingStatus(
            mayQueryServer: true,
            server: SharingServerDecision.denied,
          ),
        );
        await controller.idle();
        expect(uploader.triggers, [
          stopBeforeReplacing ? 'recovery' : 'manual',
        ]);
      },
    );
  }

  test(
    'a delayed writer rechecks with back-off until the connection is ready',
    () {
      fakeAsync((fa) {
        final uploader = _Fake('sent', () => null, () {});
        final controller = CommunityUploadController(
          now: () => base.add(fa.elapsed),
        );
        var writer = SharingServerDecision.unknown;
        controller.start(
          () async => uploader,
          sharing: AllowedSharing(),
          writerDecision: () => writer,
        );
        fa.flushMicrotasks();
        expect(uploader.runs, 0);
        expect(controller.scheduledAt, base.add(const Duration(seconds: 30)));
        fa.elapse(const Duration(seconds: 30));
        expect(uploader.runs, 0);
        expect(controller.scheduledAt, base.add(const Duration(seconds: 90)));
        writer = SharingServerDecision.allowed;
        fa.elapse(const Duration(seconds: 60));
        expect(uploader.runs, 1);
        expect(controller.scheduledAt, isNull);
        controller.stop();
      });
    },
  );

  for (final jobDueFailed in [false, true]) {
    test(
      'recovers a ${jobDueFailed ? 'sharing job' : 'normal queue'} due read failure',
      () {
        fakeAsync((fa) {
          var failures = 0;
          final errors = <Object>[];
          final failure = StateError('synthetic unavailable due');
          final uploader = _Fake('sent', () {
            if (!jobDueFailed && failures++ == 0) throw failure;
            return null;
          }, () {});
          final controller = CommunityUploadController(
            now: () => base.add(fa.elapsed),
            onFailure: (error, _) => errors.add(error),
          );
          controller.start(
            () async => uploader,
            sharing: AllowedSharing(),
            nextSharingJobDue: jobDueFailed
                ? () async {
                    if (failures++ == 0) throw failure;
                    return null;
                  }
                : null,
          );
          fa.flushMicrotasks();
          expect(errors, [failure]);
          expect(controller.scheduledAt, base.add(const Duration(seconds: 30)));
          fa.elapse(const Duration(seconds: 30));
          expect(uploader.runs, 2);
          expect(controller.scheduledAt, isNull);
          controller.stop();
        });
      },
    );
  }

  test('reports each blocked pump phase before upload with bounded repetition', () {
    final lines = <String>[];
    RuntimeDiagnostics.sink = lines.add;
    addTearDown(() => RuntimeDiagnostics.sink = null);
    fakeAsync((fa) {
      final uploader = _Fake('sent', () => base, () {});
      final errors = <Object>[];
      final controller = CommunityUploadController(onFailure: (e, _) => errors.add(e));
      controller.start(() async => uploader, sharing: AllowedSharing(allowed: false));
      fa.flushMicrotasks();
      for (var i = 0; i < 4; i++) {
        controller.wake();
        fa.flushMicrotasks();
      }
      controller.stop();

      const jobError = AuthFenceWait('sharing_job_admission_busy');
      controller.start(
        () async => uploader,
        sharing: AllowedSharing(),
        recoverSharingJobs: () async => throw jobError,
      );
      fa.flushMicrotasks();
      controller.stop();
      expect(errors, [jobError]);

      controller.start(
        () async => uploader,
        sharing: AllowedSharing(),
        prepareSharing: () async => const ManifestResult(
          ManifestStatus.invalidResponse,
          serverCode: 'private-token-canary',
        ),
      );
      fa.flushMicrotasks();
      controller.stop();
      expect(uploader.runs, 0);
    });
    final stalls = lines.map((line) => jsonDecode(line.substring('SR_U2 '.length)) as Map)
        .where((row) => row['event'] == 'uploadStall');
    expect(stalls.map((row) => (row['phase'], row['code'])), [
      ('sharingActive', 'sharing_not_allowed'),
      ('jobRecovery', 'sharing_job_admission_busy'),
      ('manifest', 'manifest_invalid_response'),
    ]);
    expect(lines.join('\n'), isNot(contains('private-token-canary')));
  });

  test(
    'a sharing job due lookup failure reports the error and keeps the retry timer',
    () {
      final lines = <String>[];
      RuntimeDiagnostics.sink = lines.add;
      addTearDown(() => RuntimeDiagnostics.sink = null);
      final failure = CaptureStoreUnavailable('local_capture_scope_unavailable');
      final errors = <Object>[];
      final stacks = <StackTrace>[];

      fakeAsync((fa) {
        final uploader = _Fake('failed', () => base, () {});
        final controller = CommunityUploadController(
          now: () => base.add(fa.elapsed),
          onFailure: (error, stack) {
            errors.add(error);
            stacks.add(stack);
          },
        );
        var lookups = 0;
        controller.start(
          () async => uploader,
          sharing: AllowedSharing(),
          nextSharingJobDue: () async {
            if (++lookups == 1) throw failure;
            return null;
          },
        );
        fa.flushMicrotasks();

        expect(errors.single, same(failure));
        expect(stacks.single.toString(), isNotEmpty);
        expect(controller.scheduledAt, base.add(const Duration(seconds: 60)));
        fa.elapse(const Duration(seconds: 59));
        expect(uploader.runs, 1);
        fa.elapse(const Duration(seconds: 1));
        expect(uploader.runs, 2);
        expect(lookups, 2);
        controller.stop();
      });

      final stall = lines
          .where((line) => line.startsWith('SR_U2 '))
          .map((line) => jsonDecode(line.substring('SR_U2 '.length)) as Map)
          .singleWhere((row) => row['event'] == 'uploadStall');
      expect(stall['phase'], 'jobRecovery');
      expect(stall['code'], 'unexpected');
    },
  );

  test(
    'superseded stops the timer even with overdue pending rows; explicit recovery wakes it',
    () {
      fakeAsync((fa) {
        final uploader = _Fake('writer_superseded', () => base, () {});
        final controller = CommunityUploadController(
          now: () => base.add(fa.elapsed),
        );
        controller.start(() async => uploader, sharing:AllowedSharing());
        fa.flushMicrotasks();
        expect(controller.scheduledAt, isNull);
        fa.elapse(const Duration(days: 1));
        expect(uploader.runs, 1);
        controller.wake('recovery');
        fa.flushMicrotasks();
        expect(uploader.runs, 2);
        controller.stop();
      });
    },
  );


  test('partial result with an already-past next-due time: one hour of wall time, bounded runs', () {
    fakeAsync((fa) {
      DateTime now() => base.add(fa.elapsed);
      late CommunityUploadController controller;
      late _Fake uploader;
      uploader = _Fake('partial', () => now().subtract(const Duration(minutes: 1)), () {
        if (uploader.runs > 400) controller.stop(); // the pre-fix loop would spin forever
      });
      controller = CommunityUploadController(now: now);
      controller.start(() async => uploader, sharing:AllowedSharing());
      fa.elapse(const Duration(hours: 1));
      controller.stop();
      expect(uploader.runs, lessThan(20), reason: 'was ~143/min on the device');
      expect(uploader.runs, greaterThanOrEqualTo(4), reason: 'still retries, with back-off');
    });
  });

  test('back-off grows 30s, 60s, ... and is capped at 15 minutes', () {
    fakeAsync((fa) {
      DateTime now() => base.add(fa.elapsed);
      late CommunityUploadController controller;
      final gaps = <Duration>[];
      DateTime? last;
      late _Fake uploader;
      uploader = _Fake('partial', () => now().subtract(const Duration(seconds: 5)), () {
        final t = now();
        if (last != null) gaps.add(t.difference(last!));
        last = t;
        if (uploader.runs > 400) controller.stop();
      });
      controller = CommunityUploadController(now: now);
      controller.start(() async => uploader, sharing:AllowedSharing());
      fa.elapse(const Duration(hours: 3));
      controller.stop();
      expect(gaps.first, const Duration(seconds: 30));
      expect(gaps[1], const Duration(seconds: 60));
      expect(gaps[2], const Duration(seconds: 120));
      expect(gaps.reduce((a, b) => a > b ? a : b), const Duration(minutes: 15));
    });
  });

  test('a future due time is honored and resets the streak (no extra delay)', () {
    fakeAsync((fa) {
      DateTime now() => base.add(fa.elapsed);
      late CommunityUploadController controller;
      late _Fake uploader;
      var toggle = 0;
      DateTime due() => (toggle++).isEven
          ? now().subtract(const Duration(seconds: 5)) // past -> back-off
          : now().add(const Duration(minutes: 2)); // future -> exactly that
      uploader = _Fake('sent', due, () {
        if (uploader.runs > 400) controller.stop();
      });
      controller = CommunityUploadController(now: now);
      controller.start(() async => uploader, sharing:AllowedSharing());
      fa.elapse(const Duration(hours: 1));
      controller.stop();
      expect(uploader.runs, inInclusiveRange(40, 60), reason: '30 s after a past due, then exactly the 2 minutes asked');
    });
  });
}
