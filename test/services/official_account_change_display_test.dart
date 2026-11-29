import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/official_account_change_display.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const first = '20000000-1111-4111-8111-111111111111';
  const second = '20000000-1111-4111-8111-111111111112';

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('previous ID is display-only for the exact real change', () async {
    const old = '시험.old+계정';
    await OfficialAccountChangeDisplay.remember(
      changeId: first,
      previousUsername: old,
      targetUsername: 'new-fixture',
    );
    expect(await OfficialAccountChangeDisplay.readPrevious(first), old);
    expect(await OfficialAccountChangeDisplay.readPrevious(second), isNull);
    await OfficialAccountChangeDisplay.remember(
      changeId: second,
      previousUsername: 'New-Fixture',
      targetUsername: 'new-fixture',
    );
    expect(await OfficialAccountChangeDisplay.readPrevious(first), old);
    expect(await OfficialAccountChangeDisplay.readPrevious(second), isNull);
  });

  test('damaged display storage cannot produce an ID', () async {
    await const FlutterSecureStorage().write(
      key: 'official_account_change_display_v1',
      value: '{"v":1,"previous_username":"unbound-fixture"}',
    );
    expect(await OfficialAccountChangeDisplay.readPrevious(first), isNull);
  });
}
