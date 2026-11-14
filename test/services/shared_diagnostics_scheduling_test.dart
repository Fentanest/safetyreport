import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/work_log.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <MethodCall>[];
  var decision = SharingServerDecision.allowed;
  var server = 0;
  Object? failure;
  Completer<void>? periodicRelease;
  Completer<void>? periodicEntered;
  late SharingStatusService sharing;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    WorkLog.resetDiagnosticsForTest();
    SharingScope.resetForTest();
    WorkLog.enabledForTest = true;
    calls.clear();
    decision = SharingServerDecision.allowed;
    server = 0;
    failure = null;
    periodicEntered = periodicRelease = null;
    sharing = SharingStatusService(
      serverCheck: () async {
        server++;
        return decision;
      },
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, (call) async {
          calls.add(call);
          if (failure != null) throw failure!;
          if (call.method == 'scheduleWork') {
            if ((call.arguments as Map)['frequency_ms'] != null &&
                periodicRelease != null) {
              periodicEntered!.complete();
              await periodicRelease!.future;
            }
            return {'registered': true};
          }
          if (call.method == 'cancelWork') return null;
          if (call.method == 'cancelDiagnostics') {
            return {'cancelRequested': true};
          }
          throw StateError('unexpected_diagnostics_call');
        });
  });
  tearDown(() {
    WorkLog.resetDiagnosticsForTest();
    WorkLog.enabledForTest = null;
    SharingScope.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, null);
  });
  Future<void> bind() {
    SharingScope.install(sharing);
    return WorkLog.bindSharingDiagnostics(sharing);
  }

  List<Map> registrations() => calls
      .where((c) => c.method == 'scheduleWork')
      .map((c) => c.arguments as Map)
      .toList();

  test('main initialize and pre-bind wake register observers only', () async {
    await WorkLog.initialize();
    await WorkLog.wake();
    expect(calls, isEmpty);
    expect(
      WorkLog.diagnosticsScheduling.value.state,
      DiagnosticsSchedulingState.unbound,
    );
    expect(server, 0);
  });
  test(
    'bound unselected phone has no server, native work or reservation',
    () async {
      await bind();
      await WorkLog.wake();
      expect(calls, isEmpty);
      expect(server, 0);
      expect(
        WorkLog.diagnosticsScheduling.value.state,
        DiagnosticsSchedulingState.inactive,
      );
    },
  );
  test(
    'active binding keeps one existing periodic and original wake cadence',
    () async {
      await sharing.markSharingSelected();
      await bind();
      await WorkLog.wake();
      final all = registrations();
      final periodic = all.where((m) => m['frequency_ms'] != null).single;
      expect(periodic['unique'], 'community-diagnostics-periodic-v1');
      expect(periodic['frequency_ms'], diagnosticsInterval.inMilliseconds);
      final wakes = all.where((m) => m['frequency_ms'] == null);
      expect(wakes, hasLength(2));
      expect(
        wakes.every(
          (m) =>
              m['delay_ms'] == diagnosticsInterval.inMilliseconds &&
              m['policy'] == 'keep',
        ),
        isTrue,
      );
      expect(
        WorkLog.diagnosticsScheduling.value.state,
        DiagnosticsSchedulingState.active,
      );
    },
  );
  test(
    'auth notification produced by the sharing check cannot enqueue its own decision',
    () async {
      await sharing.markSharingSelected();
      sharing = SharingStatusService(
        serverCheck: () async {
          server++;
          await WorkLog.wake();
          return SharingServerDecision.allowed;
        },
      );
      await bind().timeout(const Duration(seconds: 5));
      expect(server, 1);
      expect(registrations(), hasLength(2));
      await WorkLog.wake();
      expect(
        server,
        2,
        reason: 'independent subsequent wake is still processed',
      );
      expect(registrations(), hasLength(3));
    },
  );
  test(
    'known withdrawal cancels exact fixed diagnostic jobs and adds none',
    () async {
      await sharing.markSharingSelected();
      await bind();
      calls.clear();
      decision = SharingServerDecision.denied;
      await WorkLog.wake();
      expect(registrations(), isEmpty);
      expect(
        calls
            .where((c) => c.method == 'cancelWork')
            .map((c) => (c.arguments as Map)['unique']),
        {
          'community-diagnostics-periodic-v1',
          diagnosticsTaskName,
          'community-diagnostics-retry-v2',
          'community-diagnostics-retry-v1',
        },
      );
      expect(
        WorkLog.diagnosticsScheduling.value.state,
        DiagnosticsSchedulingState.inactive,
      );
    },
  );
  test(
    'withdrawal tag cancellation must be confirmed, malformed reply is failure',
    () async {
      await sharing.markSharingSelected();
      decision = SharingServerDecision.denied;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(WorkLog.channel, (call) async {
            calls.add(call);
            if (call.method == 'cancelDiagnostics') {
              return {'cancelRequested': 1};
            }
            return null;
          });
      await bind();
      expect(registrations(), isEmpty);
      expect(
        calls.where((c) => c.method == 'cancelDiagnostics').single.arguments,
        isNull,
      );
      expect(
        WorkLog.diagnosticsScheduling.value.state,
        DiagnosticsSchedulingState.failed,
      );
      expect(WorkLog.diagnosticsScheduling.value.cause, isA<FormatException>());
    },
  );
  test(
    'unknown server decision is unavailable, never inactive or a new wake',
    () async {
      await sharing.markSharingSelected();
      decision = SharingServerDecision.unknown;
      await bind();
      expect(calls, isEmpty);
      expect(
        WorkLog.diagnosticsScheduling.value.state,
        DiagnosticsSchedulingState.unavailable,
      );
    },
  );
  test('actual selection read error is preserved as failure', () async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.sharingSelected: 'invalid',
    });
    await expectLater(bind(), throwsA(isA<TypeError>()));
    expect(calls, isEmpty);
    expect(
      WorkLog.diagnosticsScheduling.value.state,
      DiagnosticsSchedulingState.failed,
    );
    expect(WorkLog.diagnosticsScheduling.value.cause, isA<TypeError>());
  });
  test(
    'native schedule failure has an observable cause and no wake fallback',
    () async {
      await sharing.markSharingSelected();
      failure = PlatformException(code: 'Fault');
      await bind();
      expect(calls, hasLength(1));
      expect(
        WorkLog.diagnosticsScheduling.value.state,
        DiagnosticsSchedulingState.failed,
      );
      expect(
        WorkLog.diagnosticsScheduling.value.cause,
        isA<PlatformException>(),
      );
    },
  );
  test(
    'replacement during native periodic acknowledgement cannot issue old one-off',
    () async {
      await sharing.markSharingSelected();
      periodicEntered = Completer<void>();
      periodicRelease = Completer<void>();
      final first = bind();
      await periodicEntered!.future;
      SharingScope.install(SharingStatusService());
      periodicRelease!.complete();
      await first;
      expect(registrations(), hasLength(1));
      expect(
        WorkLog.diagnosticsScheduling.value.reason,
        'sharing_scope_changed',
      );
    },
  );
  test('diagnostic delivery instrumentation cannot schedule itself', () async {
    await sharing.markSharingSelected();
    await bind();
    calls.clear();
    await WorkLog.duringDelivery(WorkLog.wake);
    expect(calls, isEmpty);
  });
}
