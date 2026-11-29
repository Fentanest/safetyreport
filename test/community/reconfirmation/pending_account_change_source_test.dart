import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/pending_account_change.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';

const owner = '10000000-0000-4000-8000-000000000001';
const project = '6d83a2c3e556ccf1';
const member = '12345678';
const local = '10000000-0000-4000-8000-000000000006';
const change = '10000000-0000-4000-8000-000000000007';
const connection = '10000000-0000-4000-8000-000000000008';
const grant = '10000000-0000-4000-8000-000000000009';
const official = 'fixture';
final dataset = datasetKeyForOfficialId(official);
final target = officialChangeTargetDigest(official);
final fingerprint = normalContributor(owner);

Map<String, Object?> _context(int offset, {String? reason}) => {
  'id': 1,
  'contributor_fingerprint': fingerprint,
  'dataset_key': dataset,
  'connection_id': connection,
  'consent_grant_id': grant,
  'policy_version': 'p1',
  'consent_text_sha256': 'a' * 64,
  'source_app': 'safetyreport-mobile',
  'source_mode': 'standalone',
  'writer_epoch': 315,
  'verified_at': '2026-11-25T09:00:0$offset.000Z',
  'state': reason == null ? 'active' : 'inactive',
  'inactive_reason': reason,
};

Map<String, Object?> _fence(List<Map<String, Object?>> contexts) => {
  'v': 1,
  'change_id': change,
  'target_digest': target,
  'remote_disposition': 'pending',
  'remote_scopes': [
    for (final ctx in contexts)
      {
        'owner': owner,
        'namespace': project,
        'context': ctx,
        'history': [
          {
            'account': fingerprint,
            'member': member,
            'grant': grant,
            'dataset': dataset,
          },
        ],
      },
  ],
  'external_stamp': 'b' * 64,
  'fenced_sql_stamp': 'c' * 64,
};

Map<String, String> _receipts(List<Map<String, Object?>> contexts) => {
  for (final (index, ctx) in contexts.indexed)
    '${reconfirmationReceiptPrefix}10000000-0000-4000-8000-00000000000${index + 2}':
        jsonEncode({
          'v': 1,
          'operation_id': '10000000-0000-4000-8000-00000000000${index + 2}',
          'owner': '20000000-0000-4000-8000-000000000001',
          'generation': '0',
          'effects': [
            {
              'effect': 'deactivated',
              'before': ctx,
              'before_dataset': local,
              'after': {
                ...ctx,
                'state': 'inactive',
                'inactive_reason': 'official_account_change',
              },
              'after_dataset': local,
            },
          ],
        }),
};

PendingAccountChangeSource _parse(
  Map<String, Object?> fence,
  Map<String, String> receipts,
) => PendingAccountChangeSource.parse(
  fence: jsonEncode(fence),
  receipts: receipts,
  context: _context(1, reason: 'dataset_change'),
  owner: owner,
  project: project,
  member: member,
  target: target,
  localDataset: local,
  generation: '0',
);

void main() {
  test(
    'both K20 fence and receipt counts keep every original context in the digest',
    () {
      final old = [_context(1), _context(2)];
      final before = _parse(_fence(old), _receipts(old));
      final measured = [...old, _context(3, reason: 'gate:writer_superseded')];
      final after = _parse(_fence(measured), _receipts(measured));
      expect(before.digest, isNot(after.digest));
      expect(
        after.request(change, dataset).previous.single.connectionId,
        connection,
      );
      expect(after.request(change, dataset).allCurrent, isTrue);
    },
  );

  test(
    'missing receipts, changed owner and conflicting epoch do not silently narrow scopes',
    () {
      final contexts = [_context(1), _context(2)];
      final incomplete = _receipts(contexts);
      incomplete.remove(incomplete.keys.last);
      expect(() => _parse(_fence(contexts), incomplete), throwsFormatException);

      final fence = _fence(contexts);
      final scope = (fence['remote_scopes'] as List).last as Map;
      scope['owner'] = '20000000-0000-4000-8000-000000000001';
      expect(() => _parse(fence, _receipts(contexts)), throwsFormatException);

      final conflict = _fence(contexts);
      final stored =
          ((conflict['remote_scopes'] as List).last as Map)['context'] as Map;
      final receipts = _receipts(contexts);
      stored['writer_epoch'] = 316;
      expect(() => _parse(conflict, receipts), throwsFormatException);
    },
  );
}
