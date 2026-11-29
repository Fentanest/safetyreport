import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/reconfirmation/post_bind_reapproval.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';

void main() {
  const previous = '2026-11-29T02:00:00.000Z';
  const activated = '2026-11-29T02:01:00.000Z';
  const id = '4fbe1e31-4043-4efd-ae9a-01ae6cbfca11';
  final row = {
    'v': 1,
    'purpose': reapprovalProgressKey,
    'approval_digest': 'a' * 64,
    'confirmation_id': id,
    'attempt_id': id,
    'db_incarnation': id,
    'login_instance': id,
    'connection_id': id,
    'writer_epoch': 5,
    'denial_revision': '11',
    'access_revision': '11',
    'previous_denial_revision': '10',
    'previous_verified_at': previous,
    'activated_verified_at': activated,
  };
  final interrupted = PostBindReapprovalProgress.parse(jsonEncode(row))!;

  test(
    'interrupted publication keeps the same attempt across either prefs boundary',
    () {
      expect(
        interrupted.permits(
          active: true,
          revision: 11,
          verifiedAt: activated,
          proofDenial: 10,
          proofRevision: '0',
          proofVerifiedAt: previous,
        ),
        isTrue,
      );
      expect(
        interrupted.permits(
          active: true,
          revision: 11,
          verifiedAt: activated,
          proofDenial: 11,
          proofRevision: '11',
          proofVerifiedAt: activated,
        ),
        isTrue,
      );
      expect(
        interrupted.permits(
          active: true,
          revision: 11,
          verifiedAt: activated,
          proofDenial: 11,
          proofRevision: '10',
          proofVerifiedAt: activated,
        ),
        isFalse,
      );
    },
  );

  test('new denial wins and progress must match both saved timestamps', () {
    bool permits({
      required bool active,
      required int revision,
      String context = activated,
      String proof = previous,
    }) => interrupted.permits(
      active: active,
      revision: revision,
      verifiedAt: context,
      proofDenial: 10,
      proofRevision: '0',
      proofVerifiedAt: proof,
    );
    expect(permits(active: true, revision: 12), isFalse);
    expect(permits(active: false, revision: 11), isFalse);
    expect(permits(active: false, revision: 12), isTrue);
    expect(permits(active: false, revision: 12, context: previous), isFalse);
    expect(permits(active: false, revision: 12, proof: activated), isFalse);
  });

  test('progress parser rejects damaged fields and unequal revisions', () {
    for (final change in [
      {'extra': false},
      {'v': 1.0},
      {'approval_digest': 'invalid'},
      {'attempt_id': 'invalid'},
      {'writer_epoch': 0},
      {'access_revision': '12'},
      {'previous_denial_revision': '12'},
      {'activated_verified_at': '2026-11-31T02:01:00.000Z'},
    ]) {
      expect(
        PostBindReapprovalProgress.parse(jsonEncode({...row, ...change})),
        isNull,
        reason: change.keys.single,
      );
    }
  });
}
