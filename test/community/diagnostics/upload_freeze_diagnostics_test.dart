import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/lease_liveness.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';

class _DueUploader implements CommunityUploader {
  _DueUploader(this.due);
  final DateTime? Function() due;
  int runs = 0;

  @override
  Future<UploadRunResult> requestCommunityUpload(String trigger) async {
    runs++;
    return const UploadRunResult(runId: 'synthetic', result: 'no_pending');
  }

  @override
  Future<DateTime?> nextDueAt() async => due();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A timer that only fires when the test says so, so the test can advance its
/// own clock past the due time before the wake runs.
class _ManualTimer implements Timer {
  _ManualTimer(this.callback);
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    RuntimeDiagnostics.sink = null;
    RuntimeDiagnostics.enabled = true;
  });

  final liveness = LeaseLiveness(
    ownPid: 100,
    ownStart: '45678',
    platform: LeasePlatform.proc,
    readProcStat: (_) => null,
    procDirExists: (_) => true,
  );

  test('a lease owned by this pid and start marker is same_process', () {
    expect(
      classifyUploadLeaseScope('p1:100:45678:some-uuid', liveness: liveness),
      UploadLeaseScope.sameProcess,
    );
  });

  test('a lease with another pid or another start marker is other_process', () {
    expect(
      classifyUploadLeaseScope('p1:200:45678:some-uuid', liveness: liveness),
      UploadLeaseScope.otherProcess,
    );
    expect(
      classifyUploadLeaseScope('p1:100:99999:some-uuid', liveness: liveness),
      UploadLeaseScope.otherProcess,
    );
  });

  test('legacy, malformed and unreadable owners stay unknown', () {
    expect(
      classifyUploadLeaseScope(
        '11111111-1111-4111-8111-111111111111',
        liveness: liveness,
      ),
      UploadLeaseScope.unknown,
    );
    expect(
      classifyUploadLeaseScope('p1:100:x:some-uuid', liveness: liveness),
      UploadLeaseScope.unknown,
    );
    expect(
      classifyUploadLeaseScope('p1:x:45678:some-uuid', liveness: liveness),
      UploadLeaseScope.unknown,
    );
    expect(
      classifyUploadLeaseScope('p1:100:45678', liveness: liveness),
      UploadLeaseScope.unknown,
    );
    final unreadable = LeaseLiveness(
      ownPid: 100,
      ownStart: 'x',
      platform: LeasePlatform.other,
      readProcStat: (_) => null,
      procDirExists: (_) => true,
    );
    expect(
      classifyUploadLeaseScope('p1:100:x:some-uuid', liveness: unreadable),
      UploadLeaseScope.unknown,
    );
    expect(
      classifyUploadLeaseScope('p1:100:45678:some-uuid', liveness: unreadable),
      UploadLeaseScope.unknown,
    );
  });

  test(
    'a late timer wake records its freeze gap and live lease facts without identifiers',
    () async {
      SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
      final lines = <String>[];
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.resetUploadStallsForTest();
      RuntimeDiagnostics.sink = (line) {
        previousSink?.call(line);
        lines.add(line);
      };
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);

      final timers = <_ManualTimer>[];
      var now = DateTime.utc(2026, 12, 5, 12);
      final controller = CommunityUploadController(
        now: () => now,
        makeTimer: (delay, callback) {
          final timer = _ManualTimer(callback);
          timers.add(timer);
          return timer;
        },
      );
      addTearDown(controller.stop);
      final uploader = _DueUploader(
        () => now.add(const Duration(minutes: 1)),
      );
      ActiveUploadLease? lease;
      controller.start(
        () async => uploader,
        sharing: SharingStatusService(
          serverCheck: () async => SharingServerDecision.allowed,
        ),
        activeLease: () async => lease,
      );
      await controller.idle();
      expect(uploader.runs, 1);
      expect(timers, hasLength(1));
      final due = controller.scheduledAt;
      expect(due, isNotNull);

      // The phone froze for 14 minutes: the wake runs long after its due time
      // and finds the sender still holding a live lease.
      now = due!.add(const Duration(seconds: 840));
      lease = ActiveUploadLease(
        until: now.add(const Duration(seconds: 45)),
        scope: UploadLeaseScope.sameProcess,
      );
      timers.removeAt(0).fire();
      await controller.idle();

      expect(uploader.runs, 1, reason: 'a live lease defers before the upload');
      final stalls = lines
          .map((line) => jsonDecode(line.substring('SR_U2 '.length)) as Map)
          .where(
            (row) =>
                row['event'] == 'uploadStall' &&
                row['phase'] == 'preflight' &&
                row['code'] == 'busy_other_run',
          )
          .toList();
      expect(stalls, hasLength(1));
      final stall = stalls.single;
      expect(stall['lease_remaining_ms'], 45000);
      expect(stall['lease_scope'], 'same_process');
      expect(stall['wake_source'], 'timer');
      expect(stall['freeze_gap_ms'], 840000);

      final encoded = lines.join('\n');
      expect(encoded, isNot(contains('p1:')));
      expect(
        RegExp(
          r'\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b',
        ).hasMatch(encoded),
        isFalse,
      );
    },
  );
}
