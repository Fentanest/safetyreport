import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/gate/account_change_contract.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/reconfirmation/official_account_reconfirmation.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/ownership/send_coordinator.dart';

Map<String, Object?> _map(Object? value) =>
    (value as Map).cast<String, Object?>();

Map<String, Object?> _fixture(String name) => _map(
  jsonDecode(File('contracts/community-account/$name.json').readAsStringSync()),
);

AccountChangePair _pair(Object? value) {
  final row = _map(value);
  return (
    connectionId: row['connection_id'] as String,
    datasetKey: row['dataset_key'] as String,
  );
}

AccountChangeObservation _observation(Object? value) {
  final row = _map(value);
  return (
    pair: _pair(row),
    grantId: row['consent_grant_id'] as String,
    epoch: int.parse(row['writer_epoch'] as String),
  );
}

AccountChangeRequest _request(Object? value) {
  final row = _map(value);
  return AccountChangeRequest(
    operationId: row['operation_id'] as String,
    pendingDigest: row['pending_digest'] as String,
    currentDataset: row['current_dataset_key'] as String,
    previous: (row['previous'] as List).map(_pair),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('a pending change without its original source releases foreground lookup', () async {
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    final flow = OfficialAccountReconfirmation.forAndroidHost(
      provider: provider, reader: const OwnerLegacyIntakeReader(),
      directOwner: DirectKakaoOwner.instance, scopeRoot: '.',
    );
    await expectLater(
      flow.checkPendingOfficialChange(
        viewCurrent: () => true,
        chooseMethod: (_) async => fail('cannot authenticate an absent source'),
      ),
      throwsA(isA<PendingAccountChangeRejected>()),
    );
    expect(await flow.candidate().timeout(const Duration(seconds: 2)), isNull);
  });
  final same = _fixture('account-change-same-account-v1');
  final actual = _fixture('account-change-v1');
  final now = DateTime.utc(2026, 11, 29, 0, 2);
  final claims = _map(same['synthetic_bearer_claims']);
  final session = AccountChangeSessionProof(
    ownerId: claims['sub'] as String,
    sessionId: claims['session_id'] as String,
  );
  final observations = (same['same_account_local_observations'] as List)
      .map(_observation)
      .toList();
  final happy = _map(same['same_account_ready']);
  final sameRequest = _request(happy['request']);
  Map<String, Object?> sameResponse() =>
      _map(jsonDecode(jsonEncode(_map(happy['response'])['body'])));

  test(
    'protocol 2 binds all original same-account observations without cleanup',
    () {
      final unique = sameRequest.checkBody();
      expect(unique, happy['request']);
      expect(observations, hasLength(3));
      expect(sameRequest.previous, hasLength(1));
      final verdict =
          AccountChangeCheck.parse(
                sameResponse(),
                request: sameRequest,
                protocol: 2,
                now: now,
                session: session,
                observations: observations,
              )
              as SameAccountReady;
      expect(verdict.isFresh(now), isTrue);
      expect(verdict.isFresh(verdict.expiresAt), isFalse);
      expect(
        verdict.activeWriter.connectionId,
        isNot(sameRequest.previous.single.connectionId),
      );
    },
  );

  test('fixed server mutations reject missing same-account bindings', () {
    final cases = _map(same['mobile_rejects_ready_mutations']);
    for (final entry in cases.entries.where((e) => e.key != 'source')) {
      final mutation = _map(entry.value);
      final body = sameResponse();
      final originalRows = [...observations];
      if (mutation['path'] case final String path) {
        final segments = path.split('/').skip(1).toList();
        Object? parent = body;
        for (final field in segments.take(segments.length - 1)) {
          final node = parent;
          parent = node is List ? node[int.parse(field)] : (node as Map)[field];
        }
        if (parent is List) {
          parent[int.parse(segments.last)] = mutation['value'];
        } else {
          (parent as Map)[segments.last] = mutation['value'];
        }
      }
      if (mutation['extra_original_observation'] case final Map observation) {
        originalRows.add(_observation(observation));
      }
      expect(
        () => AccountChangeCheck.parse(
          body,
          request: sameRequest,
          protocol: 2,
          now: mutation['evaluate_at'] == null
              ? now
              : DateTime.parse(mutation['evaluate_at'] as String),
          session: session,
          observations: originalRows,
        ),
        throwsFormatException,
        reason: entry.key,
      );
    }
  });

  test('different account lookup v2 executes with the fixed v1 body', () {
    final caseData = _map(same['different_account_v2_ready']);
    final request = _request(caseData['request']);
    final verdict =
        AccountChangeCheck.parse(
              _map(_map(caseData['response'])['body']),
              request: request,
              protocol: 2,
              now: now,
            )
            as AccountChangeReady;
    expect(verdict.confirmedBody(now), actual['finish_request']);
    expect(verdict.activeWriters.single.deviceLabel, '시험 폰');
    expect(
      verdict.parseCompletion(_map(actual['completed']), now).kind,
      'operation',
    );
    expect(
      () => verdict.parseCompletion(sameResponse(), now),
      throwsFormatException,
    );
    expect(
      () => verdict.confirmedBody(verdict.expiresAt),
      throwsFormatException,
    );
    final receipt =
        AccountChangeCheck.parse(
              _map(actual['already_completed']),
              request: request,
              protocol: 1,
              now: now,
            )
            as AccountChangeAlreadyCompleted;
    expect(receipt.receipt.deletions.single.dataset, verdict.dataset);
    expect(
      parseAccountChangeInquiry(_map(actual['inquiry'])),
      startsWith('SR-'),
    );
  });

  test('legacy and unknown results hold the original operation', () {
    for (final name in [
      'legacy_same_account',
      'unidentified_foreign',
      'unidentified_missing',
      'unidentified_mixed',
    ]) {
      final vector = _map(same[name]);
      final request = _map(vector['request']);
      expect(
        AccountChangeCheck.parse(
          _map(_map(vector['response'])['body']),
          request: _request(request),
          protocol: request['protocol'] as int,
          now: now,
        ),
        isA<AccountChangeUnidentified>(),
        reason: name,
      );
    }
  });

  test(
    'change calls use exact egress roles, uncacheable JSON and protocol separation',
    () async {
      final request = _request(actual['check_request']);
      final responses = [
        _map(actual['ready']),
        _map(actual['completed']),
        _map(actual['inquiry']),
      ];
      final submitted = <http.Request>[];
      final client = CommunityAccountClient(
        supabaseUrl: 'https://example.invalid',
        publishableKey: 'test-key',
        client: MockClient((request) async {
          submitted.add(request);
          return http.Response(
            jsonEncode(responses[submitted.length - 1]),
            200,
            headers: const {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      final ready =
          await client.checkAccountChange(
                accessToken: 'test-bearer',
                request: request,
                protocol: 1,
                current: () async => true,
                clock: () => now,
              )
              as AccountChangeReady;
      await client.finishAccountChange(
        accessToken: 'test-bearer',
        confirmation: ready,
        current: () async => true,
        clock: () => now,
      );
      await client.inquireAccountChange(
        accessToken: 'test-bearer',
        request: request,
        reason: AccountChangeInquiryReason.unidentified,
        current: () async => true,
      );
      expect(submitted.map((r) => jsonDecode(r.body)), [
        actual['check_request'],
        actual['finish_request'],
        actual['inquiry_request'],
      ]);
      expect(
        submitted.map(
          (r) => RoutePolicy.classify(
            r.url.path.substring('/functions/v1/'.length),
          ),
        ),
        [
          EgressKind.readControl,
          EgressKind.accountControl,
          EgressKind.accountControl,
        ],
      );
      for (final packet in submitted) {
        final headers = packet.headers.map(
          (key, value) => MapEntry(key.toLowerCase(), value),
        );
        expect(packet.method, 'POST');
        expect(packet.followRedirects, isFalse);
        expect(headers['authorization'], 'Bearer test-bearer');
        expect(headers['apikey'], 'test-key');
        expect(headers['cache-control'], 'no-cache, no-store');
      }
    },
  );

  test(
    'a cached, unsupported or unavailable response never closes pending',
    () async {
      for (final (status, headers, body) in [
        (200, {'age': '1'}, sameResponse()),
        (201, <String, String>{}, sameResponse()),
        (
          404,
          <String, String>{},
          _map(_map(_map(same['old_server'])['response'])['body']),
        ),
        (
          503,
          <String, String>{},
          _map(_map(_map(same['temporary_failure'])['response'])['body']),
        ),
      ]) {
        final client = CommunityAccountClient(
          supabaseUrl: 'https://example.invalid',
          publishableKey: 'test-key',
          client: MockClient(
            (_) async => http.Response(
              jsonEncode(body),
              status,
              headers: {
                'content-type': 'application/json; charset=utf-8',
                ...headers,
              },
            ),
          ),
        );
        await expectLater(
          client.checkAccountChange(
            accessToken: 'test-bearer',
            request: sameRequest,
            current: () async => true,
            session: session,
            observations: observations,
            clock: () => now,
          ),
          throwsA(isA<CommunityAccountError>()),
          reason: 'HTTP $status with ${headers.keys.join()}',
        );
      }
    },
  );
}
