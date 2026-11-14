import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/diagnostics/shared_diagnostics_admission.dart';
import 'package:safetyreport/community/diagnostics/shared_diagnostics_dispatch.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  var calls = 0, deliveries = 0, server = 0;
  Object? reply;
  Object? failure;
  late SharingStatusService sharing;
  Future<String> dispatch() => dispatchSharedDiagnostics(
    sharing: sharing,
    deliver: () async {
      deliveries++;
      return 'executed';
    },
  );
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls = deliveries = server = 0;
    reply = {'admitted': true};
    failure = null;
    sharing = SharingStatusService(
      serverCheck: () async {
        server++;
        return SharingServerDecision.allowed;
      },
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SharedDiagnosticsAdmissionGate.channel, (
          call,
        ) async {
          calls++;
          expect(call.method, 'admitDiagnostics');
          expect(call.arguments, isNull);
          if (failure != null) throw failure!;
          return reply;
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SharedDiagnosticsAdmissionGate.channel, null);
  });
  test(
    'unselected wake has no budget, reservation, HTTP or control call',
    () async {
      expect(await dispatch(), 'not_eligible');
      expect((calls, deliveries, server), (0, 0, 0));
    },
  );
  test('active admitted wake delivers after exactly one budget call', () async {
    await sharing.markSharingSelected();
    expect(await dispatch(), 'executed');
    expect((calls, deliveries, server), (1, 1, 1));
  });
  test(
    'actual unknown server result skips only this wake and remains distinct',
    () async {
      await sharing.markSharingSelected();
      sharing = SharingStatusService(
        serverCheck: () async => SharingServerDecision.unknown,
      );
      expect(await dispatch(), 'sharing_unknown');
      expect((calls, deliveries), (0, 0));
    },
  );
  test(
    'budget denial returns normal deferred without new delivery or reservation',
    () async {
      await sharing.markSharingSelected();
      reply = {'admitted': false};
      expect(await dispatch(), 'deferred');
      expect((calls, deliveries), (1, 0));
    },
  );
  test(
    'bad native format is a visible failure, never inactive or admitted',
    () async {
      await sharing.markSharingSelected();
      reply = {'admitted': 1};
      await expectLater(dispatch(), throwsFormatException);
      expect(deliveries, 0);
    },
  );
  test('closing channel error and missing plugin remain errors', () async {
    await sharing.markSharingSelected();
    failure = PlatformException(code: 'CompletionPending');
    await expectLater(
      dispatch(),
      throwsA(
        isA<PlatformException>().having(
          (e) => e.code,
          'code',
          'CompletionPending',
        ),
      ),
    );
    failure = MissingPluginException('fixture');
    await expectLater(dispatch(), throwsA(isA<MissingPluginException>()));
    expect(deliveries, 0);
  });
  test(
    'actual local selection read error is not inactive and makes no native call',
    () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.sharingSelected: 'invalid',
      });
      await expectLater(dispatch(), throwsA(isA<TypeError>()));
      expect((calls, deliveries), (0, 0));
    },
  );
  test('actual delivery failure is preserved after admission', () async {
    await sharing.markSharingSelected();
    final error = StateError('fixture-delivery');
    await expectLater(
      dispatchSharedDiagnostics(
        sharing: sharing,
        deliver: () async => throw error,
      ),
      throwsA(same(error)),
    );
    expect(calls, 1);
  });
}
