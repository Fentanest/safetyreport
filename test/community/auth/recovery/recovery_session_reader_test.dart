// D221 Sol §5.1 (D1, case 49): the control-only continuation finishes the ORIGINAL auth pending with the session
// reader of the AuthProductLifecycle.start that is installing — the same reader recoverAtStartup gets after
// installation. It exists only during that start; a direct ensureInstalled has none (nothing is invented).
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';

void main() {
  late List<Object?> seen;

  setUp(() {
    seen = [];
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.productBootstrap = () async {
      seen.add(AuthProductLifecycle.recoverySessionReader);
      throw const AuthFenceWait('stop_here');
    };
  });

  tearDown(() => AuthCommitFenceBindings.productBootstrap = null);

  Future<ExternalAuthSession?> reader() async => null;

  test('start exposes its own reader during installation and clears it after', () async {
    await expectLater(
      AuthProductLifecycle.start(readSession: reader),
      throwsA(isA<AuthFenceWait>()),
    );
    expect(seen, hasLength(1));
    expect(identical(seen.single, reader), isTrue);
    expect(AuthProductLifecycle.recoverySessionReader, isNull);
  });

  test('a direct ensureInstalled has no reader', () async {
    await expectLater(
      AuthProductLifecycle.ensureInstalled(),
      throwsA(isA<AuthFenceWait>()),
    );
    expect(seen, [null]);
  });
}
