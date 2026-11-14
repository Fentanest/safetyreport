// 복원·가져오기는 fresh 직접 확인 뒤에만 진입한다(저장 번호로 대신하지 않음).
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';

void main() {
  test('missing wiring blocks without skipping', () async {
    final notices = <String>[];
    expect(
      await confirmFreshOwnerForImport(
        identity: null,
        notify: notices.add,
      ),
      isFalse,
    );
    expect(notices.single, contains('준비하고 있어요'));
  });

  test('verified passes', () async {
    final notices = <String>[];
    expect(
      await confirmFreshOwnerForImport(
        identity: FakeLocalOwnerIdentity(memberId: '12345'),
        notify: notices.add,
      ),
      isTrue,
    );
    expect(notices, isEmpty);
  });

  test('cancelled and failure block with guidance', () async {
    final cancelled = FakeLocalOwnerIdentity()
      ..answer(const LocalOwnerCancelled());
    final notices = <String>[];
    expect(
      await confirmFreshOwnerForImport(
        identity: cancelled,
        notify: notices.add,
      ),
      isFalse,
    );
    expect(notices.single, contains('취소했어요'));

    final failed = FakeLocalOwnerIdentity()
      ..answer(const LocalOwnerFailure(LocalOwnerFailureKind.network));
    final notices2 = <String>[];
    expect(
      await confirmFreshOwnerForImport(
        identity: failed,
        notify: notices2.add,
      ),
      isFalse,
    );
    expect(notices2.single, contains('연결하지 못했어요'));
  });
}
