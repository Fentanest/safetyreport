import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/rebuild/rebuild_contract.dart';

void main() {
  test('private completion does not fabricate shared completion', () {
    const result = RebuildResult(
      personal: RebuildPersonalOutcome.completed,
      sharing: RebuildSharingProgress(
        RebuildSharingPhase.pending,
        reasonCode: 'authenticationRequired',
      ),
    );
    expect(result.personalComplete, isTrue);
    expect(result.sharing.confirmed, isFalse);
  });
  test('shared completion cannot stand in for private incomplete work', () {
    const result = RebuildResult(
      personal: RebuildPersonalOutcome.incomplete,
      sharing: RebuildSharingProgress(RebuildSharingPhase.confirmed),
    );
    expect(result.personalComplete, isFalse);
    expect(result.sharing.confirmed, isTrue);
  });
}
