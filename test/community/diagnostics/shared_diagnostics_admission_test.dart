import 'package:flutter/services.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/diagnostics/shared_diagnostics_admission.dart';

const MethodChannel _channel = MethodChannel(
  SharedDiagnosticsAdmissionGate.channelName,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final calls = <MethodCall>[];

  Future<SharingStatus> active() async => const SharingStatus(
    mayQueryServer: true,
    server: SharingServerDecision.allowed,
  );
  Future<SharingStatus> inactive() async => const SharingStatus(
    mayQueryServer: false,
    server: SharingServerDecision.unknown,
  );

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    calls.clear();
  });

  void handle(Object? Function(MethodCall call) reply) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (MethodCall call) async {
          calls.add(call);
          return reply(call);
        });
  }

  void handleMap(Object? reply) => handle((_) => reply);

  group('SharedDiagnosticsAdmissionGate', () {
    test('inactive sharing: native call 0, inactive result', () async {
      handleMap(const <String, Object?>{'admitted': true});
      final gate = SharedDiagnosticsAdmissionGate(checkSharing: inactive);

      final result = await gate.admit();

      expect(result, isA<SharedDiagnosticsSharingInactive>());
      expect(calls, isEmpty);
    });

    test(
      'active sharing + admitted true: one call, null args, admitted',
      () async {
        handleMap(const <String, Object?>{'admitted': true});
        final gate = SharedDiagnosticsAdmissionGate(checkSharing: active);

        final result = await gate.admit();

        expect(result, isA<SharedDiagnosticsAdmitted>());
        expect(calls, hasLength(1));
        expect(calls.single.method, 'admitDiagnostics');
        expect(calls.single.arguments, isNull);
      },
    );

    test(
      'unknown sharing stays distinct from inactive, native call zero',
      () async {
        handleMap({'admitted': true});
        final result = await SharedDiagnosticsAdmissionGate(
          checkSharing: () async => const SharingStatus(
            mayQueryServer: true,
            server: SharingServerDecision.unknown,
          ),
        ).admit();
        expect(result, isA<SharedDiagnosticsSharingUnknown>());
        expect(result, isNot(isA<SharedDiagnosticsSharingInactive>()));
        expect(calls, isEmpty);
      },
    );
    test('known server denial is inactive, native call zero', () async {
      handleMap({'admitted': true});
      final result = await SharedDiagnosticsAdmissionGate(
        checkSharing: () async => const SharingStatus(
          mayQueryServer: true,
          server: SharingServerDecision.denied,
        ),
      ).admit();
      expect(result, isA<SharedDiagnosticsSharingInactive>());
      expect(calls, isEmpty);
    });
    test('active sharing + admitted false: budget denied, not error', () async {
      handleMap(const <String, Object?>{'admitted': false});
      final gate = SharedDiagnosticsAdmissionGate(checkSharing: active);

      final result = await gate.admit();

      expect(result, isA<SharedDiagnosticsBudgetDenied>());
      expect(calls, hasLength(1));
    });

    test('active sharing + null reply: format violation', () async {
      handleMap(null);
      final gate = SharedDiagnosticsAdmissionGate(checkSharing: active);

      final result = await gate.admit();

      expect(result, isA<SharedDiagnosticsFormatViolation>());
      expect(calls, hasLength(1));
    });

    test('active sharing + non-map reply: format violation', () async {
      handleMap('ok');
      final gate = SharedDiagnosticsAdmissionGate(checkSharing: active);

      final result = await gate.admit();

      expect(result, isA<SharedDiagnosticsFormatViolation>());
      expect(calls, hasLength(1));
    });

    test('active sharing + missing key: format violation', () async {
      handleMap(const <String, Object?>{});
      final gate = SharedDiagnosticsAdmissionGate(checkSharing: active);

      final result = await gate.admit();

      expect(result, isA<SharedDiagnosticsFormatViolation>());
      expect(calls, hasLength(1));
    });

    test(
      'active sharing + admitted 1: format violation, not admitted',
      () async {
        handleMap(const <String, Object?>{'admitted': 1});
        final gate = SharedDiagnosticsAdmissionGate(checkSharing: active);

        final result = await gate.admit();

        expect(result, isA<SharedDiagnosticsFormatViolation>());
        expect(calls, hasLength(1));
      },
    );

    test(
      'active sharing + admitted "true": format violation, not admitted',
      () async {
        handleMap(const <String, Object?>{'admitted': 'true'});
        final gate = SharedDiagnosticsAdmissionGate(checkSharing: active);

        final result = await gate.admit();

        expect(result, isA<SharedDiagnosticsFormatViolation>());
        expect(calls, hasLength(1));
      },
    );

    test('channel PlatformException: failure keeps the error', () async {
      final failure = PlatformException(code: 'unavailable');
      handle((_) => throw failure);
      final gate = SharedDiagnosticsAdmissionGate(checkSharing: active);

      final result = await gate.admit();

      expect(result, isA<SharedDiagnosticsChannelFailure>());
      final Object kept = (result as SharedDiagnosticsChannelFailure).error;
      expect(kept, isA<PlatformException>());
      expect((kept as PlatformException).code, 'unavailable');
      expect(calls, hasLength(1));
    });

    test('channel MissingPluginException: failure keeps the error', () async {
      handle((_) => throw MissingPluginException());
      final gate = SharedDiagnosticsAdmissionGate(checkSharing: active);

      final result = await gate.admit();

      expect(result, isA<SharedDiagnosticsChannelFailure>());
      expect(
        (result as SharedDiagnosticsChannelFailure).error,
        isA<MissingPluginException>(),
      );
      expect(calls, hasLength(1));
    });

    test(
      'sharing check throws: native call 0, failure keeps the error',
      () async {
        final boom = StateError('sharing check failed');
        handleMap(const <String, Object?>{'admitted': true});
        final gate = SharedDiagnosticsAdmissionGate(
          checkSharing: () => throw boom,
        );

        final result = await gate.admit();

        expect(result, isA<SharedDiagnosticsSharingCheckFailure>());
        expect(
          (result as SharedDiagnosticsSharingCheckFailure).error,
          same(boom),
        );
        expect(calls, isEmpty);
      },
    );

    test('no sharing/purpose/now args are ever sent', () async {
      handleMap(const <String, Object?>{'admitted': true});
      final gate = SharedDiagnosticsAdmissionGate(checkSharing: active);

      await gate.admit();

      expect(calls, hasLength(1));
      final Object? args = calls.single.arguments;
      expect(args, isNull);
      if (args is Map) {
        expect(args.keys, isNot(contains('sharing')));
        expect(args.keys, isNot(contains('purpose')));
        expect(args.keys, isNot(contains('now')));
      }
    });
  });
}
