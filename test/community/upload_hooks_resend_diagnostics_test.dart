import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/upload_hooks.dart';

class _UnknownOriginFailure implements Exception {
  @override
  String toString() => 'SECRET owner/path/SQL';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final lines = <String>[];
  late bool enabled;
  late void Function(String)? sink;
  late Future<void> Function()? hook;
  setUp(() {
    enabled = RuntimeDiagnostics.enabled;
    sink = RuntimeDiagnostics.sink;
    hook = CommunityUploadHooks.resendFineEstimate;
    lines.clear();
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = lines.add;
  });
  tearDown(() {
    RuntimeDiagnostics.enabled = enabled;
    RuntimeDiagnostics.sink = sink;
    CommunityUploadHooks.resendFineEstimate = hook;
  });
  List<Map> errors() => lines
      .map(
        (line) =>
            jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1))
                as Map,
      )
      .where(
        (row) => row['event'] == 'backgroundCheck' && row['stage'] == 'error',
      )
      .toList();
  test(
    'missing resend wiring throws instead of silently succeeding',
    () async {
      // Production wiring assigns a real callback at community_wiring.dart
      // (CONTROL-owned, read-only here). Null means that wiring did not run:
      // it must surface as a visible error, never a quiet success.
      CommunityUploadHooks.resendFineEstimate = null;
      await expectLater(
        CommunityUploadHooks.resendFineEstimateNow(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'resend_fine_estimate_unwired',
          ),
        ),
      );
      expect(errors(), hasLength(1));
      expect(errors().single['code'], 'bootstrap_unavailable');
      expect(errors().single['method_ref'], isA<String>());
    },
  );
  test(
    'explicit none marker succeeds without diagnostics',
    () async {
      // Intentional "no resend" is a typed value, never null.
      CommunityUploadHooks.resendFineEstimate =
          CommunityUploadHooks.resendFineEstimateNone;
      await CommunityUploadHooks.resendFineEstimateNow();
      expect(errors(), isEmpty);
    },
  );
  test(
    'normal inactive or completed callback does not fabricate a failure',
    () async {
      var calls = 0;
      CommunityUploadHooks.resendFineEstimate = () async {
        calls++;
      };
      await CommunityUploadHooks.resendFineEstimateNow();
      expect(calls, 1);
      expect(errors(), isEmpty);
    },
  );
  for (final entry in [
    (
      const AuthFenceWait('sharing_status_unavailable'),
      'preparation_unverified',
      'other',
    ),
    (
      StateError('sharing_status_unavailable'),
      'preparation_unverified',
      'state',
    ),
    (StateError('SECRET owner/path/SQL'), 'unavailable', 'state'),
    (const FormatException('SECRET owner/path/SQL'), 'unavailable', 'format'),
    (_UnknownOriginFailure(), 'unavailable', 'other'),
  ]) {
    test(
      'resend error ${entry.$2}/${entry.$3} completes caller and records only safe labels',
      () async {
        var calls = 0;
        CommunityUploadHooks.resendFineEstimate = () async {
          calls++;
          throw entry.$1;
        };
        await CommunityUploadHooks.resendFineEstimateNow();
        expect(calls, 1);
        expect(errors(), hasLength(1));
        expect(errors().single['code'], entry.$2);
        expect(errors().single['error'], entry.$3);
        expect(errors().single['method_ref'], isA<String>());
        expect(lines.join(), isNot(contains('SECRET')));
        expect(lines.join(), isNot(contains('owner/path/SQL')));
      },
    );
  }
}
