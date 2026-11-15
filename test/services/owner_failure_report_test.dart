// A missing Kakao native app key is a build/app setting error, not something a
// retry fixes: the setup screen must say so plainly and record an app-setting
// diagnostic. Other owner failures keep their retry wording and no diagnostic.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/local_owner/owner_failure_report.dart';

void main() {
  final diags = <Map>[];
  setUp(() {
    diags.clear();
    RuntimeDiagnostics.sink = (line) =>
        diags.add(jsonDecode(line.substring('SR_U2 '.length)) as Map);
  });
  tearDown(() => RuntimeDiagnostics.sink = null);

  test('missing key: app setting error, no retry promise, diagnosed', () {
    final message = reportOwnerFailure(LocalOwnerFailureKind.notConfigured);
    expect(message, contains('앱 설정 오류'));
    expect(message, isNot(contains('다시 눌러 주세요')));
    expect(message, isNot(contains('잠시 뒤')));
    expect(
      diags.where((d) => d['code'] == 'local_owner_not_configured'),
      hasLength(1),
    );
  });

  test('retryable failures keep their wording and are not app-setting errors', () {
    for (final kind in [
      LocalOwnerFailureKind.network,
      LocalOwnerFailureKind.unavailable,
      LocalOwnerFailureKind.unknown,
    ]) {
      expect(reportOwnerFailure(kind), contains('다시 눌러 주세요'), reason: '$kind');
    }
    expect(diags, isEmpty);
  });
}
