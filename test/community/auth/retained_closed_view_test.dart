// Closed-view requirement ported onto the retained contract: a write view
// retained past writer termination must refuse before running any action.
// Unit-SQL requirement on real SQLite (FenceFixture); not a native
// integration. Product files untouched.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';

import 'auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  setUp(() async {
    f = FenceFixture();
    await f.open();
  });
  tearDown(() async {
    // 닫기가 실패해도 폴더 삭제까지 닿게 하고 원래 오류를 다시 던진다.
    Object? firstError;
    StackTrace? firstStack;
    try {
      await CommunityStore.closeForTest(f.store.path);
    } catch (e, s) {
      firstError = e;
      firstStack = s;
    }
    try {
      if (await f.dir.exists()) await f.dir.delete(recursive: true);
    } catch (e, s) {
      firstError ??= e;
      firstStack ??= s;
    }
    if (firstError != null) Error.throwWithStackTrace(firstError, firstStack!);
  });

  test(
    'retained in-write view refuses after the writer terminated; action 0',
    () async {
      late SqlV3State retained;
      await AuthExecutionContext.run(f.native, (execution) async {
        final ticket = await f.fence.captureTicket(
          readSession: () async => f.session,
          execution: execution,
        );
        await f.fence.withAuthWrite(
          ticket: ticket,
          action: (tx, wc) async {
            retained = SqlV3State.inWrite(
              tx,
              'probe',
              ticket: ticket,
              writeContext: wc,
            );
            await tx.insert('probe', {'k': 'a', 'v': '1'});
          },
        );
      });
      var actions = 0;
      await expectLater(
        retained.atomic((_) async {
          actions++;
        }),
        throwsA(
          isA<AuthFenceWait>().having(
            (e) => e.code,
            'code',
            'write_context_required',
          ),
        ),
      );
      expect(actions, 0);
    },
  );
}
