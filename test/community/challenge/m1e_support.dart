// Shared fixtures for the M1e challenge tests (real SQLite, real V3Upload).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/challenge/challenge_join.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const account = '33333333-3333-4333-8333-333333333333';
const dataset = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const connection = '55555555-5555-4555-8555-555555555555';
const grant = '66666666-6666-4666-8666-666666666666';
const challengeId = '77777777-7777-4777-8777-777777777777';
final t0 = DateTime.utc(2026, 10, 28, 0, 0, 0);

Map<String, Object?> challengeJson({
  String id = challengeId,
  String acct = account,
  String data = dataset,
  String conn = connection,
  DateTime? issued,
  DateTime? expires,
}) => {
  'id': id,
  'account_id': acct,
  'dataset_key': data,
  'connection_id': conn,
  'key_id': '22222222-2222-4222-8222-222222222222',
  'targets': [
    {'source_report_key': 'b' * 64, 'baseline_revision': 1},
  ],
  'comparator_version': 'c1',
  'issued_at': (issued ?? t0).toIso8601String(),
  'expires_at': (expires ?? t0.add(const Duration(minutes: 60)))
      .toIso8601String(),
  'nonce': 'n1',
  'policy_epoch': 1,
  'mode': 'observe',
  'score_generation': 1,
};

Map<String, Object?> liveContext({int epoch = 7, String grantId = grant}) => {
  'dataset_key': dataset,
  'connection_id': connection,
  'consent_grant_id': grantId,
  'writer_epoch': epoch,
};

Map<String, Object?> input([String id = 'synthetic', int length = 20]) {
  final body = jsonEncode({
    'result': {'C_NO': id, 'text': 'x' * length},
  });
  final vector =
      (jsonDecode(
                File(
                  'contracts/community-ingest-v3/vectors/composed.json',
                ).readAsStringSync(),
              )
              as List)
          .firstWhere((v) => v['name'] == 'envelope');
  final supplement = vector['envelope']['events'][0]['supplement'];
  return {
    'event_type': 'completed_observation',
    'source_system': 'safetyreport',
    'source_report_id': id,
    'captured_at': '2026-10-28T00:00:00Z',
    'raw': {
      'body': body,
      'sha256': sha256.convert(utf8.encode(body)).toString(),
      'size': utf8.encode(body).length,
      'fetched_at': '2026-10-28T00:00:00Z',
      'source': 'crawl',
    },
    'supplement': supplement,
    'supplement_sha256': v3Hash(supplement),
    'metadata': {
      'collection_purpose': 'stored_backfill',
      'freshly_fetched': false,
      'collected_at': null,
      'original_client_version': null,
    },
  };
}

IssuedUploadSession issued() => IssuedUploadSession.fromJson({
  'protocol': 3,
  'purpose': 'upload',
  'session_id': '11111111-1111-4111-8111-111111111111',
  'key_id': '22222222-2222-4222-8222-222222222222',
  'account_id': account,
  'policy_version': 'test',
  'issued_at': '2026-10-28T00:00:00Z',
  'renew_after': '2026-10-28T00:50:00Z',
  'expires_at': '2026-10-28T01:00:00Z',
  'upload_scope': {
    'account_id': account,
    'dataset_key': dataset,
    'connection_id': connection,
    'consent_grant_id': grant,
    'consent_epoch': 3,
    'writer_epoch': 7,
    'policy_version': 'test',
  },
});

/// Server stub whose ACK carries [challenge].
class ChallengeApi implements V3Api {
  ChallengeApi({this.challenge, this.unknownStatus = false});
  Object? challenge;
  bool unknownStatus;
  final sent = <Map<String, Object?>>[];
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (route.endsWith('/receipts')) {
      final ids = (body['event_ids'] as List).cast<String>();
      return {
        'protocol': 3,
        'results': [
          for (final id in ids)
            {
              'event_id': id,
              'state': 'parse_pending',
              'attested': true,
              'receipt_id': '44444444-4444-4444-8444-444444444444',
              'content': _content(sent
                  .expand((b) => (b['events'] as List).cast<Map>())
                  .firstWhere((e) => e['event_id'] == id)),
              'not_public_reason': null,
            },
        ],
      };
    }
    sent.add(body);
    final e = (body['events'] as List).single as Map;
    return {
      'protocol': 3,
      'request_id': body['request_id'],
      'request_digest': v3HashForRequest(body),
      'results': [
        {
          'event_id': e['event_id'],
          'status': unknownStatus ? 'future_status' : 'stored',
          'durable': true,
          'attested': true,
          'receipt_id': '44444444-4444-4444-8444-444444444444',
          'content': _content(e),
          'parse_status': 'pending',
          'publication_status': 'pending',
          'not_public_reason': null,
        },
      ],
      'challenge': challenge,
      'dataset_revision': '1',
      'eligibility_revision': '1',
    };
  }

  Map<String, Object?> _content(Map e) => {
    'source_report_key': v3SourceKey(e['source_report_id'] as String),
    'raw_sha256': (e['raw'] as Map)['sha256'],
    'supplement_sha256': e['supplement_sha256'],
    'content_revision': e['source_revision'],
  };
}

class Harness {
  Harness._(this.db, this.state, this.join);
  final Database db;
  final SqlV3State state;
  final V3ChallengeJoin join;
  DateTime now = t0;
  Map<String, Object?>? ctx = liveContext();

  static Future<Harness> open({
    String? owner = account,
    DateTime Function()? clock,
  }) async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    final state = SqlV3State(db, 'scope-1');
    await state.initialize();
    await ChallengeStore.initialize(db);
    late Harness h;
    final join = V3ChallengeJoin(
      owner: owner,
      liveContext: (ex) async => h.ctx,
      now: clock ?? () => h.now,
    );
    h = Harness._(db, state, join);
    return h;
  }

  ChallengeStore get store => ChallengeStore(db, 'scope-1');

  V3Upload uploader(ChallengeApi api, {bool withJoin = true}) => V3Upload(
    runId: () async => '11111111-1111-4111-8111-111111111111',
    api: api,
    state: state,
    session: () async => issued(),
    sequence: (_) async => 1,
    sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
    current: () async => true,
    challenge: withJoin ? join : null,
    now: () => now,
  );

  Future<V3UploadResult> send(ChallengeApi api, {bool withJoin = true}) =>
      uploader(api, withJoin: withJoin).run(
        inputs: [input()],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: dataset,
        accountId: account,
        binding: {
          'connection_id': connection,
          'consent_grant_id': grant,
          'writer_epoch': 7,
        },
      );

  Future<void> close() => db.close();
}
