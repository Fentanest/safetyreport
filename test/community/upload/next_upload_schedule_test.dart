import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/manifest_result.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/next_upload_schedule.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/v3/normal_observation.dart'
    show normalContributor;
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';

import '../fake_account.dart';
import '../sharing_fixture.dart';
import '../v3/normal_source_fixture.dart';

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

class _StubUploader implements CommunityUploader {
  _StubUploader({
    required this.onUpload,
    this.onNextDue,
  });

  final Future<UploadRunResult> Function(String trigger) onUpload;
  final Future<DateTime?> Function()? onNextDue;

  @override
  Future<UploadRunResult> requestCommunityUpload(String trigger) =>
      onUpload(trigger);

  @override
  Future<DateTime?> nextDueAt() async => onNextDue?.call();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _AllowGate implements CommunityGateCheck {
  @override
  Future<bool> requireFresh() async => true;

  @override
  String? get blockedState => null;

  @override
  void invalidate(String reason) {}
}

class _OkTokens implements CommunityTokenSource {
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      const CommunityTokenResult(CommunityTokenStatus.ok, 'tok');
}

class _V3Auth extends StubAuthService {
  @override
  Future<String?> sessionFingerprint() async =>
      normalContributor(NormalSourceFixture.owner);

  @override
  Future<String?> sessionUserId() async => NormalSourceFixture.owner;
}

class _FreshStatusRequiredBgGate
    implements CommunityGateCheck, BackgroundUploadGateCheck {
  @override
  Future<bool> requireFresh() async => true;

  @override
  String? get blockedState => null;

  @override
  void invalidate(String reason) {}

  @override
  Future<bool> allowStatusFailure() async => false;

  @override
  Future<bool> permitsV3() async => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final base = DateTime.utc(2026, 12, 11, 10, 0, 0);

  setUp(() {
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    RuntimeDiagnostics.resetUploadStallsForTest();
    RuntimeDiagnostics.resetParticipationForTest();
  });

  tearDown(() {
    CloudAvailability.shared = null;
    debugDefaultTargetPlatformOverride = null;
  });

  group('pure helpers', () {
    test('earliestDue picks the earlier non-null instant', () {
      final t1 = base.add(const Duration(seconds: 10));
      final t2 = base.add(const Duration(seconds: 20));
      expect(earliestDue(null, null), isNull);
      expect(earliestDue(t1, null), t1);
      expect(earliestDue(null, t2), t2);
      expect(earliestDue(t1, t2), t1);
      expect(earliestDue(t2, t1), t1);
      expect(earliestDue(t1, t1), t1);
    });

    test('clampBlockingDue raises candidate to active blocking deadline only', () {
      final candidate = base.add(const Duration(seconds: 5));
      final blocking = base.add(const Duration(minutes: 30));
      final expired = base.subtract(const Duration(seconds: 1));
      final earlierBlocking = base.add(const Duration(seconds: 2));

      expect(
        clampBlockingDue(candidate: null, blockingUntil: blocking, now: base),
        isNull,
      );
      expect(
        clampBlockingDue(candidate: candidate, blockingUntil: null, now: base),
        candidate,
      );
      expect(
        clampBlockingDue(
          candidate: candidate,
          blockingUntil: expired,
          now: base,
        ),
        candidate,
      );
      expect(
        clampBlockingDue(
          candidate: candidate,
          blockingUntil: earlierBlocking,
          now: base,
        ),
        candidate,
      );
      expect(
        clampBlockingDue(
          candidate: candidate,
          blockingUntil: blocking,
          now: base,
        ),
        blocking,
      );
      // Local blocking instant aligns to UTC when candidate is UTC.
      expect(
        clampBlockingDue(
          candidate: candidate,
          blockingUntil: blocking.toLocal(),
          now: base,
        ),
        blocking,
      );
    });

    test('computeCloudRetryDelay matches CommunityGate._scheduleCloudRetry rules', () {
      expect(
        computeCloudRetryDelay(now: base, nextCloudAttempt: null),
        const Duration(minutes: 5),
      );
      expect(
        computeCloudRetryDelay(
          now: base,
          nextCloudAttempt: base.add(const Duration(minutes: 12)),
        ),
        const Duration(minutes: 12),
      );
      expect(
        computeCloudRetryDelay(
          now: base,
          nextCloudAttempt: base.subtract(const Duration(seconds: 10)),
        ),
        const Duration(seconds: 1),
      );
      expect(
        computeCloudRetryDelay(now: base, nextCloudAttempt: base),
        const Duration(seconds: 1),
      );
      expect(
        computeCloudRetryDelay(
          now: base,
          nextCloudAttempt: base.add(const Duration(milliseconds: 250)),
        ),
        const Duration(seconds: 1),
      );
    });
  });

  group('decideNextUploadSchedule', () {
    test('normal completion with no pending work schedules nothing', () {
      for (final outcome in ['sent', 'no_pending']) {
        final schedule = decideNextUploadSchedule(
          now: base,
          outcome: outcome,
          readinessDecision: SharingServerDecision.allowed,
        );
        expect(schedule.reason, NextUploadWaitReason.none, reason: outcome);
        expect(schedule.hasWake, isFalse);
        expect(schedule.due, isNull);
        expect(schedule.discardPermit, isFalse);
        expect(schedule.nextPastDueStreak, 0);
      }
    });

    test('normal completion with future ordinaryDue schedules scheduledWork and respects cloudCooldownUntil', () {
      final future = base.add(const Duration(minutes: 4));
      final normal = decideNextUploadSchedule(
        now: base,
        outcome: 'sent',
        readinessDecision: SharingServerDecision.allowed,
        ordinaryDue: future,
      );
      expect(normal.reason, NextUploadWaitReason.scheduledWork);
      expect(normal.due, future);
      expect(normal.delay, const Duration(minutes: 4));
      expect(normal.trigger, 'recovery');
      expect(normal.busyRetry, isFalse);

      final cloud = base.add(const Duration(minutes: 30));
      final clamped = decideNextUploadSchedule(
        now: base,
        outcome: 'sent',
        readinessDecision: SharingServerDecision.allowed,
        ordinaryDue: future,
        cloudCooldownUntil: cloud,
      );
      expect(clamped.reason, NextUploadWaitReason.scheduledWork);
      expect(clamped.due, cloud);
      expect(clamped.delay, const Duration(minutes: 30));
    });

    test('jobDue wins when earlier than ordinaryDue but never beats cloudCooldownUntil', () {
      final ordinary = base.add(const Duration(minutes: 10));
      final job = base.add(const Duration(seconds: 20));
      final jobWin = decideNextUploadSchedule(
        now: base,
        outcome: 'no_pending',
        readinessDecision: SharingServerDecision.allowed,
        ordinaryDue: ordinary,
        jobDue: job,
      );
      expect(jobWin.reason, NextUploadWaitReason.jobRecovery);
      expect(jobWin.due, job);
      expect(jobWin.delay, const Duration(seconds: 20));
      expect(jobWin.busyRetry, isFalse);

      final cloud = base.add(const Duration(minutes: 30));
      final clamped = decideNextUploadSchedule(
        now: base,
        outcome: 'no_pending',
        readinessDecision: SharingServerDecision.allowed,
        ordinaryDue: ordinary,
        jobDue: job,
        cloudCooldownUntil: cloud,
      );
      expect(clamped.reason, NextUploadWaitReason.jobRecovery);
      expect(clamped.due, cloud);
      expect(clamped.delay, const Duration(minutes: 30));
    });

    test('busy_other_run keeps 5s + busyRetry:true normally and yields to 30m cloudCooldownUntil', () {
      final normalBusy = decideNextUploadSchedule(
        now: base,
        outcome: 'busy_other_run',
      );
      expect(normalBusy.reason, NextUploadWaitReason.busyOtherRun);
      expect(normalBusy.due, base.add(const Duration(seconds: 5)));
      expect(normalBusy.delay, const Duration(seconds: 5));
      expect(normalBusy.trigger, 'recovery');
      expect(normalBusy.busyRetry, isTrue);
      expect(normalBusy.nextPastDueStreak, 0);

      // Expired or shorter cloud cooldown does not displace normal 5s contention.
      final shorterCloud = decideNextUploadSchedule(
        now: base,
        outcome: 'busy_other_run',
        cloudCooldownUntil: base.add(const Duration(seconds: 2)),
      );
      expect(shorterCloud.due, base.add(const Duration(seconds: 5)));
      expect(shorterCloud.busyRetry, isTrue);

      // 30m cloud cooldown overrides the 5s wake and clears busyRetry.
      final cloud30m = base.add(const Duration(minutes: 30));
      final cloudClamped = decideNextUploadSchedule(
        now: base,
        outcome: 'busy_other_run',
        cloudCooldownUntil: cloud30m,
      );
      expect(cloudClamped.reason, NextUploadWaitReason.busyOtherRun);
      expect(cloudClamped.due, cloud30m);
      expect(cloudClamped.delay, const Duration(minutes: 30));
      expect(cloudClamped.busyRetry, isFalse);
    });

    test('cooldown handles fresh_status_required null nextAttemptAt, maintenance pause, manifest 60s vs cloud 30m, and blocking vs jobDue', () {
      final overdue = base.subtract(const Duration(minutes: 2));
      final earlyJob = base.add(const Duration(seconds: 5));
      final cloud30m = base.add(const Duration(minutes: 30));

      // fresh_status_required with nextAttemptAt == null never falls through to overdue ordinaryDue or earlyJob.
      final freshNoCloud = decideNextUploadSchedule(
        now: base,
        outcome: 'cooldown',
        errorCode: 'fresh_status_required',
        resultNextAttemptAt: null,
        readinessDecision: SharingServerDecision.allowed,
        ordinaryDue: overdue,
        jobDue: earlyJob,
      );
      expect(freshNoCloud.reason, NextUploadWaitReason.cooldown);
      expect(freshNoCloud.due, base.add(const Duration(seconds: 60)));
      expect(freshNoCloud.delay, const Duration(seconds: 60));

      final freshWithCloud = decideNextUploadSchedule(
        now: base,
        outcome: 'cooldown',
        errorCode: 'fresh_status_required',
        resultNextAttemptAt: null,
        readinessDecision: SharingServerDecision.allowed,
        ordinaryDue: overdue,
        jobDue: earlyJob,
        cloudCooldownUntil: cloud30m,
      );
      expect(freshWithCloud.reason, NextUploadWaitReason.cooldown);
      expect(freshWithCloud.due, cloud30m);

      // UploadPause with wake == null (maintenance, nextAttemptAt == null) does not arm a timer or fall through.
      final maintenanceNoWake = decideNextUploadSchedule(
        now: base,
        outcome: 'cooldown',
        errorCode: 'maintenance',
        resultNextAttemptAt: null,
        readinessDecision: SharingServerDecision.allowed,
        ordinaryDue: overdue,
        jobDue: earlyJob,
      );
      expect(maintenanceNoWake.reason, NextUploadWaitReason.cooldown);
      expect(maintenanceNoWake.hasWake, isFalse);
      expect(maintenanceNoWake.due, isNull);

      // Manifest 60s cooldown never overwrites a 30m CloudAvailability cooldown, nor can jobDue pull ahead.
      final manifestVsCloud = decideNextUploadSchedule(
        now: base,
        outcome: 'cooldown',
        errorCode: 'manifest_unavailable',
        resultNextAttemptAt: base.add(const Duration(seconds: 60)).toIso8601String(),
        readinessDecision: SharingServerDecision.allowed,
        jobDue: earlyJob,
        cloudCooldownUntil: cloud30m,
      );
      expect(manifestVsCloud.reason, NextUploadWaitReason.cooldown);
      expect(manifestVsCloud.due, cloud30m);
      expect(manifestVsCloud.delay, const Duration(minutes: 30));

      // Blocking 10m cooldown is never pulled forward by a 5s jobDue.
      final cooldown10m = base.add(const Duration(minutes: 10));
      final blockingVsJob = decideNextUploadSchedule(
        now: base,
        outcome: 'cooldown',
        resultNextAttemptAt: cooldown10m.toIso8601String(),
        readinessDecision: SharingServerDecision.allowed,
        jobDue: earlyJob,
      );
      expect(blockingVsJob.reason, NextUploadWaitReason.cooldown);
      expect(blockingVsJob.due, cooldown10m);

      // Past cooldown timestamp enforces D4 minCooldownDelay (60s).
      final pastCooldown = decideNextUploadSchedule(
        now: base,
        outcome: 'cooldown',
        resultNextAttemptAt: overdue.toIso8601String(),
        readinessDecision: SharingServerDecision.allowed,
      );
      expect(pastCooldown.reason, NextUploadWaitReason.cooldown);
      expect(pastCooldown.due, base.add(const Duration(seconds: 60)));
    });

    test('ordinary cooldown without nextAttemptAt honors future ordinaryDue, merges cloudCooldownUntil, and falls back to minCooldownDelay for past/null', () {
      final persisted3m = base.add(const Duration(minutes: 3));
      final cloud30m = base.add(const Duration(minutes: 30));
      final earlyJob = base.add(const Duration(seconds: 5));
      final overdue = base.subtract(const Duration(minutes: 2));

      // General cooldown (errorCode == null, resultNextAttemptAt == null) uses future ordinaryDue
      // and never lets an earlier jobDue pull it forward.
      final futureOrdinary = decideNextUploadSchedule(
        now: base,
        outcome: 'cooldown',
        errorCode: null,
        resultNextAttemptAt: null,
        readinessDecision: SharingServerDecision.allowed,
        ordinaryDue: persisted3m,
        jobDue: earlyJob,
      );
      expect(futureOrdinary.reason, NextUploadWaitReason.cooldown);
      expect(futureOrdinary.due, persisted3m);
      expect(futureOrdinary.delay, const Duration(minutes: 3));

      // Local ordinaryDue aligns to UTC reference.
      final futureLocalOrdinary = decideNextUploadSchedule(
        now: base,
        outcome: 'cooldown',
        errorCode: null,
        resultNextAttemptAt: null,
        readinessDecision: SharingServerDecision.allowed,
        ordinaryDue: persisted3m.toLocal(),
      );
      expect(futureLocalOrdinary.due, persisted3m);

      // A later 30m cloudCooldownUntil overrides the 3m ordinaryDue.
      final clampedByCloud = decideNextUploadSchedule(
        now: base,
        outcome: 'cooldown',
        errorCode: null,
        resultNextAttemptAt: null,
        readinessDecision: SharingServerDecision.allowed,
        ordinaryDue: persisted3m,
        cloudCooldownUntil: cloud30m,
      );
      expect(clampedByCloud.reason, NextUploadWaitReason.cooldown);
      expect(clampedByCloud.due, cloud30m);
      expect(clampedByCloud.delay, const Duration(minutes: 30));

      // Past, equal, or null ordinaryDue falls back to D4 minCooldownDelay (60s).
      for (final fallbackDue in <DateTime?>[overdue, base, null]) {
        final schedule = decideNextUploadSchedule(
          now: base,
          outcome: 'cooldown',
          errorCode: null,
          resultNextAttemptAt: null,
          readinessDecision: SharingServerDecision.allowed,
          ordinaryDue: fallbackDue,
          jobDue: earlyJob,
        );
        expect(schedule.reason, NextUploadWaitReason.cooldown);
        expect(schedule.due, base.add(const Duration(seconds: 60)));
        expect(schedule.delay, const Duration(seconds: 60));
      }

      // fresh_status_required ignores even a future ordinaryDue and stays on 60s.
      final freshIgnoresOrdinary = decideNextUploadSchedule(
        now: base,
        outcome: 'cooldown',
        errorCode: 'fresh_status_required',
        resultNextAttemptAt: null,
        readinessDecision: SharingServerDecision.allowed,
        ordinaryDue: persisted3m,
      );
      expect(freshIgnoresOrdinary.reason, NextUploadWaitReason.cooldown);
      expect(freshIgnoresOrdinary.due, base.add(const Duration(seconds: 60)));
    });

    test('more_pending and V3-progress overdue work use minRequestInterval and respect cloudCooldownUntil', () {
      final more = decideNextUploadSchedule(
        now: base,
        outcome: 'more_pending',
        readinessDecision: SharingServerDecision.allowed,
        pastDueStreak: 4,
      );
      expect(more.reason, NextUploadWaitReason.morePending);
      expect(more.delay, minRequestInterval);
      expect(more.due, base.add(minRequestInterval));
      expect(more.trigger, 'realtime');
      expect(more.nextPastDueStreak, 0);

      final progressed = decideNextUploadSchedule(
        now: base,
        outcome: 'sent',
        madeV3Progress: true,
        readinessDecision: SharingServerDecision.allowed,
        ordinaryDue: base.subtract(const Duration(seconds: 10)),
        pastDueStreak: 3,
      );
      expect(progressed.reason, NextUploadWaitReason.morePending);
      expect(progressed.delay, minRequestInterval);
      expect(progressed.trigger, 'realtime');
      expect(progressed.nextPastDueStreak, 0);

      final cloud = base.add(const Duration(minutes: 15));
      final moreUnderCloud = decideNextUploadSchedule(
        now: base,
        outcome: 'more_pending',
        readinessDecision: SharingServerDecision.allowed,
        cloudCooldownUntil: cloud,
      );
      expect(moreUnderCloud.due, cloud);
      expect(moreUnderCloud.trigger, 'recovery');
    });

    test('D124 pastDueBackoff escalates 30s..900s and respects cloudCooldownUntil', () {
      final expectedSeconds = [30, 60, 120, 240, 480, 900, 900];
      var streak = 0;
      for (final seconds in expectedSeconds) {
        final schedule = decideNextUploadSchedule(
          now: base,
          outcome: 'partial',
          readinessDecision: SharingServerDecision.allowed,
          ordinaryDue: base.subtract(const Duration(seconds: 5)),
          pastDueStreak: streak,
        );
        expect(schedule.reason, NextUploadWaitReason.pastDueBackoff);
        expect(schedule.delay, Duration(seconds: seconds));
        expect(schedule.due, base.add(Duration(seconds: seconds)));
        streak = schedule.nextPastDueStreak;
      }
      expect(streak, 6);

      final cloud = base.add(const Duration(minutes: 30));
      final clamped = decideNextUploadSchedule(
        now: base,
        outcome: 'partial',
        readinessDecision: SharingServerDecision.allowed,
        ordinaryDue: base.subtract(const Duration(seconds: 5)),
        cloudCooldownUntil: cloud,
      );
      expect(clamped.reason, NextUploadWaitReason.pastDueBackoff);
      expect(clamped.due, cloud);
    });

    test('failed / null outcomes use 60s fallback and respect cloudCooldownUntil', () {
      for (final outcome in [null, 'failed']) {
        final schedule = decideNextUploadSchedule(
          now: base,
          outcome: outcome,
          readinessDecision: SharingServerDecision.allowed,
          ordinaryDue: base,
        );
        expect(schedule.reason, NextUploadWaitReason.failedFallback);
        expect(schedule.due, base.add(const Duration(seconds: 60)));
      }
      final cloud = base.add(const Duration(minutes: 20));
      final clamped = decideNextUploadSchedule(
        now: base,
        outcome: 'failed',
        readinessDecision: SharingServerDecision.allowed,
        cloudCooldownUntil: cloud,
      );
      expect(clamped.reason, NextUploadWaitReason.failedFallback);
      expect(clamped.due, cloud);
    });

    test('gateRetry merges progressive backoff with cloudCooldownUntil', () {
      final backoffOnly = decideNextUploadSchedule(
        now: base,
        outcome: 'blocked_gate',
        retrySharingGate: true,
        pastDueStreak: 0,
      );
      expect(backoffOnly.reason, NextUploadWaitReason.gateRetry);
      expect(backoffOnly.delay, const Duration(seconds: 30));
      expect(backoffOnly.nextPastDueStreak, 1);

      final cloud = base.add(const Duration(minutes: 30));
      final withCloud = decideNextUploadSchedule(
        now: base,
        readinessDecision: SharingServerDecision.unknown,
        cloudCooldownUntil: cloud,
        pastDueStreak: 1,
      );
      expect(withCloud.reason, NextUploadWaitReason.gateRetry);
      expect(withCloud.due, cloud);
      expect(withCloud.delay, const Duration(minutes: 30));
      expect(withCloud.nextPastDueStreak, 2);
      expect(
        withCloud.delay,
        computeCloudRetryDelay(now: base, nextCloudAttempt: cloud),
      );
    });

    test('definiteStop clears schedule, discards permit, and resets streak for all terminal rejections', () {
      final overdue = base.subtract(const Duration(minutes: 1));
      final cloud = base.add(const Duration(minutes: 30));
      final cases = <({
        String label,
        String? outcome,
        SharingServerDecision? writer,
        SharingServerDecision? readiness,
      })>[
        (label: 'needs_auth', outcome: 'needs_auth', writer: null, readiness: null),
        (label: 'needs_consent', outcome: 'needs_consent', writer: null, readiness: null),
        (label: 'blocked_gate', outcome: 'blocked_gate', writer: null, readiness: null),
        (label: 'writer_superseded', outcome: 'writer_superseded', writer: null, readiness: null),
        (label: 'ownership_blocked', outcome: 'ownership_blocked', writer: null, readiness: null),
        (label: 'writerDenied', outcome: 'sent', writer: SharingServerDecision.denied, readiness: null),
        (label: 'readinessDenied', outcome: 'sent', writer: null, readiness: SharingServerDecision.denied),
      ];
      for (final c in cases) {
        final schedule = decideNextUploadSchedule(
          now: base,
          outcome: c.outcome,
          writerDecision: c.writer,
          readinessDecision: c.readiness,
          ordinaryDue: overdue,
          jobDue: base.add(const Duration(seconds: 5)),
          cloudCooldownUntil: cloud,
          pastDueStreak: 5,
        );
        expect(schedule.reason, NextUploadWaitReason.definiteStop, reason: c.label);
        expect(schedule.hasWake, isFalse, reason: c.label);
        expect(schedule.due, isNull, reason: c.label);
        expect(schedule.discardPermit, isTrue, reason: c.label);
        expect(schedule.nextPastDueStreak, 0, reason: c.label);
      }
    });

    test('mergeEarlyWake pulls earlier with busyRetry:false, ignores later/equal, and respects cloudCooldownUntil', () {
      final current = base.add(const Duration(seconds: 5));
      final earlier = base.add(const Duration(seconds: 3));
      final moved = mergeEarlyWake(
        now: base,
        requestedDue: earlier,
        currentScheduledAt: current,
        pastDueStreak: 2,
      );
      expect(moved, isNotNull);
      expect(moved!.reason, NextUploadWaitReason.jobRecovery);
      expect(moved.due, earlier);
      expect(moved.delay, const Duration(seconds: 3));
      expect(moved.trigger, 'recovery');
      expect(moved.busyRetry, isFalse);
      expect(moved.nextPastDueStreak, 2);

      // Equal or later due produces no change.
      expect(
        mergeEarlyWake(
          now: base,
          requestedDue: current,
          currentScheduledAt: current,
        ),
        isNull,
      );
      expect(
        mergeEarlyWake(
          now: base,
          requestedDue: current.add(const Duration(seconds: 1)),
          currentScheduledAt: current,
        ),
        isNull,
      );
      expect(
        mergeEarlyWake(
          now: base,
          requestedDue: null,
          currentScheduledAt: current,
        ),
        isNull,
      );

      // Active cloudCooldownUntil blocks early wake from pulling ahead.
      final cloud30m = base.add(const Duration(minutes: 30));
      expect(
        mergeEarlyWake(
          now: base,
          requestedDue: earlier,
          currentScheduledAt: cloud30m,
          cloudCooldownUntil: cloud30m,
        ),
        isNull,
      );
      final freshUnderCloud = mergeEarlyWake(
        now: base,
        requestedDue: earlier,
        currentScheduledAt: null,
        cloudCooldownUntil: cloud30m,
      );
      expect(freshUnderCloud!.due, cloud30m);
      expect(freshUnderCloud.busyRetry, isFalse);
    });
  });

  group('CommunityUploadController integration', () {
    test('execution-result busy_other_run arms busyRetry:true so realtime wakes join the single 5s wait, and respects 30m cloudCooldownUntil', () async {
      var now = base;
      final timers = <_ManualTimer>[];
      DateTime? cloudCooldown;
      final controller = CommunityUploadController(
        now: () => now,
        makeTimer: (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        },
        cloudCooldownUntil: () => cloudCooldown,
      );
      addTearDown(controller.stop);

      var uploadCalls = 0;
      controller.start(
        () async => _StubUploader(
          onUpload: (_) async {
            uploadCalls++;
            return const UploadRunResult(runId: 'r1', result: 'busy_other_run');
          },
        ),
        sharing: AllowedSharing(),
      );
      await controller.idle();

      expect(uploadCalls, 1);
      expect(timers, hasLength(1));
      expect(controller.scheduledAt, base.add(const Duration(seconds: 5)));
      expect(controller.nextSchedule?.reason, NextUploadWaitReason.busyOtherRun);
      expect(controller.nextSchedule?.busyRetry, isTrue);

      // Realtime wake inside the 5s window must join the busy wait, not break it.
      now = now.add(const Duration(seconds: 1));
      controller.wake('realtime');
      await controller.idle();
      expect(
        uploadCalls,
        1,
        reason: 'realtime wake must not break an armed execution-result busy_other_run timer',
      );
      expect(timers, hasLength(1));
      expect(timers.single.isActive, isTrue);

      // When a 30m cloud cooldown is active, busy_other_run must wait until that cooldown.
      cloudCooldown = now.add(const Duration(minutes: 30));
      controller.wake('manual');
      await controller.idle();
      expect(uploadCalls, 2);
      expect(controller.scheduledAt, cloudCooldown);
      expect(controller.nextSchedule?.reason, NextUploadWaitReason.busyOtherRun);
      expect(controller.nextSchedule?.busyRetry, isFalse);
    });

    test('requestWakeAt clears busyRetry label so later realtime wakes are not misclassified as busy wait', () async {
      var now = base;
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

      var manifestCalls = 0;
      var busy = true;
      controller.start(
        () async => _StubUploader(
          onUpload: (_) async =>
              const UploadRunResult(runId: 'r1', result: 'no_pending'),
        ),
        sharing: AllowedSharing(),
        prepareSharing: () async {
          manifestCalls++;
          return busy
              ? const ManifestResult(ManifestStatus.busyUploadLease)
              : const ManifestResult(ManifestStatus.ok);
        },
      );
      await controller.idle();
      expect(manifestCalls, 1);
      expect(controller.scheduledAt, base.add(const Duration(seconds: 5)));
      expect(controller.nextSchedule?.busyRetry, isTrue);

      // Durable sharing job pulls wake 2s earlier.
      final earlier = base.add(const Duration(seconds: 3));
      controller.requestWakeAt(earlier);
      expect(controller.scheduledAt, earlier);
      expect(controller.nextSchedule?.reason, NextUploadWaitReason.jobRecovery);
      expect(
        controller.nextSchedule?.busyRetry,
        isFalse,
        reason: 'requestWakeAt must not inherit busyRetry from the replaced busy timer',
      );

      // Because busyRetry was cleared, a realtime wake now runs immediately instead of joining a stale busy wait.
      busy = false;
      now = now.add(const Duration(seconds: 1));
      controller.wake('realtime');
      await controller.idle();
      expect(manifestCalls, 2);
      expect(controller.scheduledAt, isNull);
      expect(controller.nextSchedule?.reason, NextUploadWaitReason.none);
    });

    test('cooldown with fresh_status_required and null nextAttemptAt does not fall through to nextDueAt and respects cloud cooldown', () async {
      final now = base;
      DateTime? cloudCooldown;
      final timers = <_ManualTimer>[];
      final controller = CommunityUploadController(
        now: () => now,
        makeTimer: (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        },
        cloudCooldownUntil: () => cloudCooldown,
      );
      addTearDown(controller.stop);

      var dueReads = 0;
      var jobDueReads = 0;
      controller.start(
        () async => _StubUploader(
          onUpload: (_) async => const UploadRunResult(
            runId: 'r1',
            result: 'cooldown',
            errorCode: 'fresh_status_required',
            nextAttemptAt: null,
          ),
          onNextDue: () async {
            dueReads++;
            return now.subtract(const Duration(minutes: 5));
          },
        ),
        sharing: AllowedSharing(),
        nextSharingJobDue: () async {
          jobDueReads++;
          return now.add(const Duration(seconds: 5));
        },
      );
      await controller.idle();

      expect(dueReads, 0, reason: 'cooldown must never fall through to nextDueAt');
      expect(jobDueReads, 0, reason: 'jobDue must not pull ahead of cooldown');
      expect(controller.scheduledAt, now.add(const Duration(seconds: 60)));
      expect(controller.nextSchedule?.reason, NextUploadWaitReason.cooldown);

      // With a 30m cloud cooldown active, cooldown schedules at 30m.
      cloudCooldown = now.add(const Duration(minutes: 30));
      controller.wake('manual');
      await controller.idle();
      expect(dueReads, 0);
      expect(controller.scheduledAt, cloudCooldown);
      expect(controller.nextSchedule?.reason, NextUploadWaitReason.cooldown);
    });

    test('ordinary cooldown without nextAttemptAt reads persisted nextDueAt, merges cloud cooldown, and falls back to 60s when past or null', () async {
      final now = base;
      DateTime? cloudCooldown;
      DateTime? persistedDue = now.add(const Duration(minutes: 3));
      final timers = <_ManualTimer>[];
      final controller = CommunityUploadController(
        now: () => now,
        makeTimer: (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        },
        cloudCooldownUntil: () => cloudCooldown,
      );
      addTearDown(controller.stop);

      var dueReads = 0;
      var jobDueReads = 0;
      controller.start(
        () async => _StubUploader(
          onUpload: (_) async => const UploadRunResult(
            runId: 'r1',
            result: 'cooldown',
          ),
          onNextDue: () async {
            dueReads++;
            return persistedDue;
          },
        ),
        sharing: AllowedSharing(),
        nextSharingJobDue: () async {
          jobDueReads++;
          return now.add(const Duration(seconds: 5));
        },
      );
      await controller.idle();

      expect(dueReads, 1);
      expect(jobDueReads, 0, reason: 'jobDue must not be read on cooldown');
      expect(controller.scheduledAt, now.add(const Duration(minutes: 3)));
      expect(controller.nextSchedule?.reason, NextUploadWaitReason.cooldown);

      // A 30m cloud cooldown overrides the 3m persisted cooldown.
      cloudCooldown = now.add(const Duration(minutes: 30));
      controller.wake('manual');
      await controller.idle();
      expect(dueReads, 2);
      expect(jobDueReads, 0);
      expect(controller.scheduledAt, cloudCooldown);

      // Past and null persisted nextDueAt fall back to 60s minCooldownDelay.
      cloudCooldown = null;
      for (final fallbackDue in <DateTime?>[
        now.subtract(const Duration(minutes: 2)),
        null,
      ]) {
        persistedDue = fallbackDue;
        controller.wake('manual');
        await controller.idle();
        expect(controller.scheduledAt, now.add(const Duration(seconds: 60)));
        expect(controller.nextSchedule?.reason, NextUploadWaitReason.cooldown);
      }
      expect(jobDueReads, 0);
    });

    test('manifest 60s cooldown respects a 30m CloudAvailability.shared cooldown', () async {
      sqfliteFfiInit();
      final dir = await Directory.systemTemp.createTemp('next-sched-cloud-');
      final path = '${dir.path}/community.db';
      final store = await CommunityStore.open(
        scopeRoot: '$path.scope',
        path: path,
        factory: databaseFactoryFfiNoIsolate,
      );
      addTearDown(() async {
        CloudAvailability.shared = null;
        await store.db.close();
        await CommunityStore.closeForTest(path);
        await dir.delete(recursive: true);
      });

      final cloud = CloudAvailability(
        store,
        'https://example.supabase.co',
        now: () => base,
      );
      final cloud30m = base.add(const Duration(minutes: 30));
      cloud.nextAttemptAt = cloud30m;
      CloudAvailability.shared = cloud;

      final timers = <_ManualTimer>[];
      final controller = CommunityUploadController(
        now: () => base,
        makeTimer: (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        },
      );
      addTearDown(controller.stop);

      controller.start(
        () async => _StubUploader(
          onUpload: (_) async =>
              const UploadRunResult(runId: 'r1', result: 'no_pending'),
        ),
        sharing: AllowedSharing(),
        prepareSharing: () async =>
            const ManifestResult(ManifestStatus.network),
        nextSharingJobDue: () async => base.add(const Duration(seconds: 10)),
      );
      await controller.idle();

      expect(controller.scheduledAt, cloud30m);
      expect(controller.nextSchedule?.reason, NextUploadWaitReason.cooldown);
      expect(timers.single.delay, const Duration(minutes: 30));
    });

    test('definiteStop outcomes clear timer, set reason=definiteStop, and discard live permit', () async {
      final f = NormalSourceFixture();
      await f.open();
      addTearDown(f.close);

      final lines = <String>[];
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.sink = lines.add;
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);

      final terminalOutcomes = [
        'needs_auth',
        'needs_consent',
        'blocked_gate',
        'writer_superseded',
        'ownership_blocked',
      ];
      for (final terminal in terminalOutcomes) {
        lines.clear();
        RuntimeDiagnostics.resetParticipationForTest();
        final timers = <_ManualTimer>[];
        final controller = CommunityUploadController(
          now: () => base,
          makeTimer: (delay, callback) {
            final timer = _ManualTimer(delay, callback);
            timers.add(timer);
            return timer;
          },
        );
        addTearDown(controller.stop);

        var runCount = 0;
        final builtPermits = <SyncSqlParticipation?>[];
        await SyncOperationAdmission.runPersonal(
          () async {
            controller.start(
              () async => _StubUploader(
                onUpload: (_) async =>
                    const UploadRunResult(runId: 'ok', result: 'no_pending'),
              ),
              sharing: AllowedSharing(),
              buildParticipating: (permit) async {
                builtPermits.add(permit);
                return _StubUploader(
                  onUpload: (_) async {
                    runCount++;
                    if (runCount == 1) {
                      return const UploadRunResult(
                        runId: 'ok',
                        result: 'no_pending',
                      );
                    }
                    // Arm a timer during the run to prove definiteStop cancels it.
                    controller.requestWakeAt(
                      base.add(const Duration(seconds: 2)),
                    );
                    return UploadRunResult(runId: 'stop', result: terminal);
                  },
                  onNextDue: () async =>
                      base.subtract(const Duration(minutes: 1)),
                );
              },
            );
            await controller.idle();

            final permit = SyncOperationAdmission.issueSqlParticipation()!;
            controller.wakeWithParticipation('manual', participation: permit);
            await controller.idle();

            expect(controller.scheduledAt, isNull, reason: terminal);
            expect(
              controller.nextSchedule?.reason,
              NextUploadWaitReason.definiteStop,
              reason: terminal,
            );
            expect(
              controller.nextSchedule?.discardPermit,
              isTrue,
              reason: terminal,
            );
            expect(timers.every((t) => !t.isActive), isTrue, reason: terminal);
            // Subsequent independent wake receives null permit (old permit never re-armed).
            expect(builtPermits.last?.diagnosticSequence, permit.diagnosticSequence);
          },
          null,
          openStore: () async => f.store,
        );
      }

      // Preflight writerDecision == denied discards queued live permit with gateDenied.
      lines.clear();
      RuntimeDiagnostics.resetParticipationForTest();
      final deniedController = CommunityUploadController(
        now: () => base,
        makeTimer: _ManualTimer.new,
      );
      addTearDown(deniedController.stop);
      await SyncOperationAdmission.runPersonal(
        () async {
          deniedController.start(
            () async => _StubUploader(
              onUpload: (_) async =>
                  const UploadRunResult(runId: 'never', result: 'no_pending'),
            ),
            sharing: AllowedSharing(),
            writerDecision: () => SharingServerDecision.denied,
          );
          await deniedController.idle();
          final permit = SyncOperationAdmission.issueSqlParticipation()!;
          deniedController.wakeWithParticipation(
            'manual',
            participation: permit,
          );
          await deniedController.idle();

          expect(deniedController.scheduledAt, isNull);
          expect(
            deniedController.nextSchedule?.reason,
            NextUploadWaitReason.definiteStop,
          );
          final discarded = lines
              .where((l) => l.startsWith('SR_U2 '))
              .map((l) => jsonDecode(l.substring('SR_U2 '.length)) as Map)
              .where(
                (m) =>
                    m['event'] == 'participation' &&
                    m['permit'] == permit.diagnosticSequence &&
                    m['stage'] == 'discarded' &&
                    m['reason'] == 'gateDenied',
              )
              .toList();
          expect(discarded, hasLength(1));
        },
        null,
        openStore: () async => f.store,
      );
    });

    test('gateRetry merges backoff with 30m cloudCooldownUntil in controller', () async {
      final cloud30m = base.add(const Duration(minutes: 30));
      final timers = <_ManualTimer>[];
      final controller = CommunityUploadController(
        now: () => base,
        makeTimer: (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        },
        cloudCooldownUntil: () => cloud30m,
      );
      addTearDown(controller.stop);

      controller.start(
        () async => _StubUploader(
          onUpload: (_) async => const UploadRunResult(
            runId: 'r1',
            result: 'blocked_gate',
            retrySharingGate: true,
          ),
        ),
        sharing: AllowedSharing(),
      );
      await controller.idle();

      expect(controller.scheduledAt, cloud30m);
      expect(controller.nextSchedule?.reason, NextUploadWaitReason.gateRetry);
      expect(
        timers.single.delay,
        computeCloudRetryDelay(now: base, nextCloudAttempt: cloud30m),
      );
    });

    test('UploadStatus.normalNextRetryAt reflects controller scheduledAt from next_upload_schedule and clears on definiteStop', () async {
      sqfliteFfiInit();
      final dir = await Directory.systemTemp.createTemp('next-sched-status-');
      final path = '${dir.path}/community.db';
      final store = await CommunityStore.open(
        scopeRoot: '$path.scope',
        path: path,
        factory: databaseFactoryFfiNoIsolate,
      );
      await store.setContext({
        'contributor_fingerprint': 'fp1',
        'connection_id': 'c1',
        'writer_epoch': 1,
        'dataset_key': 'd1',
        'consent_grant_id': 'g1',
        'policy_version': 'p1',
        'consent_text_sha256': 's1',
        'source_app': 'safetyreport-mobile',
        'source_mode': 'standalone',
      });
      await store.setMeta('local_dataset_id', 'local-1');
      CommunityUploader.stagingBranchForTest = true;

      final previousController = CommunityUploadController.instance;
      final timers = <_ManualTimer>[];
      final controller = CommunityUploadController(
        now: () => base,
        makeTimer: (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        },
      );
      CommunityUploadController.instance = controller;
      addTearDown(() async {
        controller.stop();
        CommunityUploadController.instance = previousController;
        CommunityUploader.stagingBranchForTest = null;
        await store.db.close();
        await CommunityStore.closeForTest(path);
        await dir.delete(recursive: true);
      });

      final statusReader = CommunityUploader(
        sharing: AllowedSharing(),
        gate: _AllowGate(),
        tokens: _OkTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'k',
        clientVersion: '2.7.24',
        openStore: () async => store,
        random: Random(1),
      );

      var nextOutcome = const UploadRunResult(
        runId: 'r1',
        result: 'cooldown',
        errorCode: 'fresh_status_required',
        nextAttemptAt: null,
      );
      controller.start(
        () async => _StubUploader(onUpload: (_) async => nextOutcome),
        sharing: AllowedSharing(),
      );
      await controller.idle();

      final expectedDue = base.add(const Duration(seconds: 60));
      expect(controller.scheduledAt, expectedDue);
      expect(controller.nextSchedule?.reason, NextUploadWaitReason.cooldown);

      final waitingStatus = await statusReader.uploadStatus();
      expect(waitingStatus.isV3, isTrue);
      expect(waitingStatus.normalNextRetryAt, isoUtc(expectedDue));

      // Definite stop clears normalNextRetryAt.
      nextOutcome = const UploadRunResult(
        runId: 'r2',
        result: 'writer_superseded',
      );
      controller.wake('manual');
      await controller.idle();

      expect(controller.scheduledAt, isNull);
      expect(controller.nextSchedule?.reason, NextUploadWaitReason.definiteStop);
      final stoppedStatus = await statusReader.uploadStatus();
      expect(stoppedStatus.normalNextRetryAt, isNull);
    });
  });

  group('Android vs iOS schedule comparison', () {
    test('NextUploadSchedule and CommunityUploadController are platform-neutral while NativeWorkScheduler registers only on Android', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final channelCalls = <MethodCall>[];
      messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (
        call,
      ) async {
        channelCalls.add(call);
        if (call.method == 'scheduleWork') {
          return {'registered': true, 'states': ['ENQUEUED']};
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          NativeWorkScheduler.channel,
          null,
        ),
      );

      Future<({NextUploadSchedule pure, NextUploadSchedule? live, DateTime? due})>
      runPlatform(TargetPlatform platform) async {
        debugDefaultTargetPlatformOverride = platform;
        final cloud = base.add(const Duration(minutes: 30));
        final pure = decideNextUploadSchedule(
          now: base,
          outcome: 'busy_other_run',
          cloudCooldownUntil: cloud,
        );
        final controller = CommunityUploadController(
          now: () => base,
          makeTimer: _ManualTimer.new,
          cloudCooldownUntil: () => cloud,
        );
        addTearDown(controller.stop);
        controller.start(
          () async => _StubUploader(
            onUpload: (_) async =>
                const UploadRunResult(runId: 'r1', result: 'busy_other_run'),
          ),
          sharing: AllowedSharing(),
        );
        await controller.idle();
        return (
          pure: pure,
          live: controller.nextSchedule,
          due: controller.scheduledAt,
        );
      }

      final android = await runPlatform(TargetPlatform.android);
      final ios = await runPlatform(TargetPlatform.iOS);

      // Foreground decision module and controller produce identical schedules on Android & iOS.
      expect(android.pure, ios.pure);
      expect(android.live, ios.live);
      expect(android.due, ios.due);
      expect(android.due, base.add(const Duration(minutes: 30)));

      // Android registers OS WorkManager task via MethodChannel.
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      channelCalls.clear();
      await const NativeWorkScheduler().registerOneOffTask(
        'community-cloud-recovery-v1',
        'community-cloud-recovery',
        initialDelay: const Duration(minutes: 30),
      );
      expect(
        channelCalls.where((c) => c.method == 'scheduleWork'),
        hasLength(1),
      );

      // iOS throws UnsupportedError with zero native scheduleWork calls;
      // foreground CommunityUploadController remains the active scheduler.
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      channelCalls.clear();
      await expectLater(
        const NativeWorkScheduler().registerOneOffTask(
          'community-cloud-recovery-v1',
          'community-cloud-recovery',
          initialDelay: const Duration(minutes: 30),
        ),
        throwsUnsupportedError,
      );
      expect(channelCalls, isEmpty);
    });
  });

  group('Phase 2 uploader & gate wiring', () {
    test('CommunityUploader.nextDueAt V3 path respects 30m CloudAvailability cooldown over earlier journalDue', () async {
      final fixture = NormalSourceFixture();
      await fixture.open();
      final previousAuth = CommunityAuthService.instance;
      CommunityAuthService.instance = _V3Auth();
      CommunityUploader.stagingBranchForTest = true;
      addTearDown(() async {
        CommunityUploader.stagingBranchForTest = null;
        CommunityAuthService.instance = previousAuth;
        CloudAvailability.shared = null;
        await fixture.close();
      });

      await fixture.seed(1);
      await fixture.observe(1, 'due immediately');

      final uploader = CommunityUploader(
        sharing: AllowedSharing(),
        gate: _AllowGate(),
        tokens: _OkTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'k',
        clientVersion: '2.7.24',
        openStore: () async => fixture.store,
        now: () => base,
        random: Random(1),
      );

      // Without cloud cooldown, pending V3 journal row is due immediately (<= base).
      final unclamped = await uploader.nextDueAt();
      expect(unclamped, isNotNull);
      expect(unclamped!.isAfter(base), isFalse);

      // With a 30m CloudAvailability cooldown, V3 nextDueAt must not return an earlier wake.
      final cloud = CloudAvailability(
        fixture.store,
        'https://example.supabase.co',
        now: () => base,
      );
      final cloud30m = base.add(const Duration(minutes: 30));
      cloud.nextAttemptAt = cloud30m;
      CloudAvailability.shared = cloud;

      final clamped = await uploader.nextDueAt();
      expect(
        clamped,
        cloud30m,
        reason: 'V3 nextDueAt must clamp earlier journalDue/requestDue to CloudAvailability.nextAttemptAt',
      );
    });

    test('CommunityUploader fresh_status_required returns explicit nextAttemptAt and CommunityUploadController schedules the same instant', () async {
      final fixture = NormalSourceFixture();
      await fixture.open();
      final previousAuth = CommunityAuthService.instance;
      CommunityAuthService.instance = _V3Auth();
      CommunityUploader.stagingBranchForTest = true;
      addTearDown(() async {
        CommunityUploader.stagingBranchForTest = null;
        CommunityAuthService.instance = previousAuth;
        CloudAvailability.shared = null;
        await fixture.close();
      });

      await fixture.store.releaseLease('upload', 'synthetic-lease');

      CommunityUploader buildUploader() => CommunityUploader(
        sharing: AllowedSharing(),
        gate: _FreshStatusRequiredBgGate(),
        tokens: _OkTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'k',
        clientVersion: '2.7.24',
        openStore: () async => fixture.store,
        now: () => base,
        random: Random(1),
      );

      final direct = await buildUploader().requestCommunityUpload('recovery');
      final expectedDue = base.add(defaultMinCooldownDelay);
      expect(direct.result, 'cooldown');
      expect(direct.errorCode, 'fresh_status_required');
      expect(
        direct.nextAttemptAt,
        isoUtc(expectedDue),
        reason: 'fresh_status_required must emit an explicit non-null nextAttemptAt',
      );

      // Controller schedules the exact same instant from the real uploader result.
      final timers = <_ManualTimer>[];
      final controller = CommunityUploadController(
        now: () => base,
        makeTimer: (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        },
      );
      addTearDown(controller.stop);

      controller.start(
        () async => buildUploader(),
        sharing: AllowedSharing(),
      );
      await controller.idle();

      expect(controller.scheduledAt, expectedDue);
      expect(controller.nextSchedule?.reason, NextUploadWaitReason.cooldown);
      expect(timers.single.delay, defaultMinCooldownDelay);
    });

    test('CommunityGate cloud unavailable retry timer matches computeCloudRetryDelay', () async {
      setUpSecureStorage();
      SharedPreferences.setMockInitialValues({});
      final dir = await Directory.systemTemp.createTemp('gate-cloud-retry-');
      final path = '${dir.path}/community.db';
      final store = await CommunityStore.open(
        scopeRoot: '$path.scope',
        path: path,
        factory: databaseFactoryFfiNoIsolate,
      );
      final cfg = testAuthConfig();
      final cloud = CloudAvailability(store, cfg.supabaseUrl);
      CloudAvailability.shared = cloud;

      final timerDelays = <Duration>[];
      final gate = CommunityGate(
        checkDataOwner: ownerOk,
        config: cfg,
        auth: StubAuthService()..setPhase(CommunityAccountPhase.connected),
        store: store,
        httpClient: MockClient(
          (_) async => http.Response(
            '{"error":{"code":"temporarily_unavailable","retryable":true}}',
            503,
            headers: {'retry-after': '1800'},
          ),
        ),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'official',
      );
      addTearDown(() async {
        gate.dispose();
        CloudAvailability.shared = null;
        await store.db.close();
        await CommunityStore.closeForTest(path);
        await dir.delete(recursive: true);
      });

      await runZoned(
        () => gate.refreshNow(),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            if (duration >= const Duration(seconds: 1)) {
              timerDelays.add(duration);
            }
            return parent.createTimer(zone, duration, callback);
          },
        ),
      );

      expect(gate.state.state, 'cloud_unavailable');
      final attempt = gate.nextCloudAttempt;
      expect(attempt, isNotNull);
      final expected = computeCloudRetryDelay(
        now: DateTime.now(),
        nextCloudAttempt: attempt,
      );
      expect(timerDelays, isNotEmpty);
      final actual = timerDelays.last;
      expect(
        (actual - expected).abs(),
        lessThanOrEqualTo(const Duration(seconds: 2)),
        reason: 'CommunityGate retry timer must match shared computeCloudRetryDelay',
      );
      expect(actual, greaterThanOrEqualTo(const Duration(minutes: 29)));
    });
  });
}
