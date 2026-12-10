// 이슈 176 1단계: 공용 정의 추출이 동작을 바꾸지 않았음을 고정한다.
// 옛 SQL 문자열(2.7.24)을 이 시험에 그대로 적어 두고 추출한 조각과
// 바이트 단위로 같은지 단언한다(ad6a75dc1 검수 3절 방식).
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/upload/sendable_queue.dart';

void main() {
  test('legacy upload scope filter is byte-identical', () {
    const old =
        ' AND j.project_namespace IS ? AND j.contributor_fingerprint IS ? AND j.connection_id IS ?'
        " AND j.consent_grant_id IS ? AND (j.blocked_reason IS NULL OR j.blocked_reason='')";
    expect(legacyUploadScopeFilter, old);
    expect(
      legacyUploadScopeFilter,
      ' AND $legacyUploadScopePredicate$legacyUploadBlockedReasonClear',
    );
  });

  test('pick and live states are byte-identical', () {
    expect(
      legacyUploadStatesIn(legacyUploadPickStates),
      "('pending','retry_wait','auth_required')",
    );
    expect(
      legacyUploadStatesIn(legacyUploadLiveStates),
      "('pending','retry_wait','in_flight','auth_required')",
    );
    // Set literal iteration keeps insertion order in Dart, as in 2.7.24.
    expect(legacyUploadPickStates.toList(), [
      'pending',
      'retry_wait',
      'auth_required',
    ]);
    expect(legacyUploadLiveStates.toList(), [
      'pending',
      'retry_wait',
      'in_flight',
      'auth_required',
    ]);
  });

  test('reenqueue query is byte-identical with and without a seal', () {
    String old(String sealed) =>
        '''
SELECT j.event_id AS event_id FROM source_journal j
LEFT JOIN outbox o ON o.event_id = j.event_id
WHERE o.event_id IS NULL AND j.ack_status IS NULL AND j.blocked_reason IS NULL
AND j.project_namespace = ? AND j.contributor_fingerprint = ?
AND j.connection_id = ? AND j.consent_grant_id = ?$sealed
AND NOT EXISTS (
  SELECT 1 FROM source_journal replacement
  WHERE replacement.local_dataset_id=j.local_dataset_id
    AND replacement.source_report_id=j.source_report_id
    AND replacement.event_type='reshare' AND replacement.source_revision>j.source_revision
    AND replacement.project_namespace=j.project_namespace AND replacement.dataset_key IS j.dataset_key
    AND replacement.contributor_fingerprint IS j.contributor_fingerprint
    AND replacement.consent_grant_id IS j.consent_grant_id
)
''';
    expect(legacyReenqueueableQuery(''), old(''));
    expect(
      legacyReenqueueableQuery(" AND NOT (j.dataset_key IN ('d'))"),
      old(" AND NOT (j.dataset_key IN ('d'))"),
    );
  });

  test('receipt repair stays byte-identical to _enqueueUnacked', () {
    expect(
      receiptGlob,
      '[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]-'
      '[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-'
      '[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-'
      '[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-'
      '[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]'
      '[0-9a-f][0-9a-f][0-9a-f][0-9a-f]',
    );
    expect(
      legacyReceiptRepairAckStatesSql,
      "('accepted','duplicate','no_change','stale_ignored','quarantined')",
    );
    expect(legacyReenqueueableP1Query(''), contains('j.ack_status IS NULL OR'));
    expect(legacyReenqueueableP1Query(''), contains('j.receipt_id NOT GLOB ?'));
    expect(legacyReenqueueableP1Query(''), contains('j.blocked_reason IS ?'));
    expect(
      legacyReenqueueableQuery(''),
      isNot(contains('j.receipt_id NOT GLOB ?')),
    );
  });

  test('client upgrade constants keep the 2.7.24 literals', () {
    expect(
      clientUpgradeJournalBlockedReason,
      'blocked:client_upgrade_required',
    );
    expect(clientUpgradeOutboxErrorCode, 'client_upgrade_required');
    expect(clientUpgradeRevivableOutboxStatesIn, "('blocked','retry_wait')");
    // The old UPDATE selected exactly these two states and the error code.
    expect(clientUpgradeRevivableOutboxStates, {'blocked', 'retry_wait'});
  });

  test('sealed exclusion stays empty when nothing is sealed', () {
    final args = <Object?>[];
    expect(sealedJournalExclusion(const SealedScopes(), args, 'j'), '');
    expect(sealedOutboxExclusion(const SealedScopes(), args), '');
    expect(args, isEmpty);
  });

  test('sealed exclusion keeps the exact clause shape', () {
    final args = <Object?>[];
    final clause = sealedJournalExclusion(
      const SealedScopes(
        legacyDatasets: {'legacy'},
        fpDatasets: {
          'fp': {'d1', 'd2'},
        },
      ),
      args,
      'j',
    );
    expect(
      clause,
      " AND NOT ((j.dataset_key IS NOT NULL AND "
      "(j.dataset_key IN (?) OR "
      "(j.contributor_fingerprint IS ? AND j.dataset_key IN (?,?)))))",
    );
    expect(args, ['legacy', 'fp', 'd1', 'd2']);
    final outboxArgs = <Object?>[];
    expect(
      sealedOutboxExclusion(
        const SealedScopes(
          fpDatasets: {
            'fp': {'d1'},
          },
        ),
        outboxArgs,
      ),
      ' AND event_id NOT IN (SELECT event_id FROM source_journal'
      " WHERE (dataset_key IS NOT NULL AND "
      "((contributor_fingerprint IS ? AND dataset_key IN (?)))))",
    );
    expect(outboxArgs, ['fp', 'd1']);
  });
}
