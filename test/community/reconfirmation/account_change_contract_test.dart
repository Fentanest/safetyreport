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
  test(
    'a pending change without its original source releases foreground lookup',
    () async {
      final provider = ReportProvider();
      addTearDown(provider.dispose);
      final flow = OfficialAccountReconfirmation.forAndroidHost(
        provider: provider,
        reader: const OwnerLegacyIntakeReader(),
        directOwner: DirectKakaoOwner.instance,
        scopeRoot: '.',
      );
      await expectLater(
        flow.checkPendingOfficialChange(
          viewCurrent: () => true,
          chooseMethod: (_) async =>
              fail('cannot authenticate an absent source'),
        ),
        throwsA(isA<PendingAccountChangeRejected>()),
      );
      expect(
        await flow.candidate().timeout(const Duration(seconds: 2)),
        isNull,
      );
    },
  );
  final same = _fixture('account-change-same-account-v1');
  final actual = _fixture('account-change-v1');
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
      var age = Duration.zero;
      final verdict =
          AccountChangeCheck.parse(
                sameResponse(),
                request: sameRequest,
                protocol: 2,
                responseAge: () => age,
                session: session,
                observations: observations,
              )
              as SameAccountReady;
      expect(verdict.isFresh, isTrue);
      age = const Duration(minutes: 5);
      expect(verdict.isFresh, isFalse);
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
          responseAge: () => mutation['evaluate_at'] == null
              ? Duration.zero
              : DateTime.parse(
                  mutation['evaluate_at'] as String,
                ).difference(DateTime.parse(body['checked_at'] as String)),
          session: session,
          observations: originalRows,
        ),
        throwsFormatException,
        reason: entry.key,
      );
    }
  });

  test('different account lookup v2 executes with the fixed v1 body', () {
    var age = Duration.zero;
    final caseData = _map(same['different_account_v2_ready']);
    final request = _request(caseData['request']);
    final verdict =
        AccountChangeCheck.parse(
              _map(_map(caseData['response'])['body']),
              request: request,
              protocol: 2,
              responseAge: () => age,
            )
            as AccountChangeReady;
    expect(verdict.confirmedBody(), actual['finish_request']);
    expect(verdict.activeWriters.single.deviceLabel, '시험 폰');
    expect(
      verdict.parseCompletion(_map(actual['completed'])).kind,
      'operation',
    );
    expect(
      () => verdict.parseCompletion(sameResponse()),
      throwsFormatException,
    );
    age = const Duration(minutes: 5);
    expect(verdict.confirmedBody, throwsFormatException);
    final receipt =
        AccountChangeCheck.parse(
              _map(actual['already_completed']),
              request: request,
              protocol: 1,
            )
            as AccountChangeAlreadyCompleted;
    expect(receipt.receipt.deletions.single.dataset, verdict.dataset);
    expect(
      parseAccountChangeInquiry(_map(actual['inquiry'])),
      startsWith('SR-'),
    );
  });

  for (final (label, wall, monotonic, accepted) in [
    ('suspension exceeds the window', 301, 1, false),
    ('clock moves back', -1, 2, false),
    ('both clocks stay within the window', 299, 2, true),
    ('monotonic clock reaches the deadline first', 299, 300, false),
  ]) {
    test('same-account confirmation when $label', () async {
      final receivedAt = DateTime.utc(2026, 11, 29);
      var phoneClock = receivedAt;
      var elapsed = Duration.zero;
      final client = CommunityAccountClient(
        supabaseUrl: 'https://example.invalid',
        publishableKey: 'test-key',
        client: MockClient(
          (_) async =>
              http.Response.bytes(utf8.encode(jsonEncode(sameResponse())), 200),
        ),
      );
      final verdict =
          (await client.checkAccountChange(
                accessToken: 'fixture',
                request: sameRequest,
                current: () async => true,
                session: session,
                observations: observations,
                startResponseAge: () => accountChangeResponseAge(
                  wallClock: () => phoneClock,
                  monotonicElapsed: () => elapsed,
                ),
              ))
              as SameAccountReady;
      expect(verdict.isFresh, isTrue);
      phoneClock = receivedAt.add(Duration(seconds: wall));
      elapsed = Duration(seconds: monotonic);
      expect(verdict.isFresh, accepted);
      if (accepted) {
        expect(
          verdict.confirmationTime(),
          verdict.checkedAt.add(const Duration(seconds: 299)),
        );
      } else {
        expect(verdict.confirmationTime, throwsFormatException);
      }
    });
  }

  for (final skew in [-10, 10]) {
    test(
      'lookup, confirmation and receipts tolerate a $skew minute server clock offset',
      () async {
        // DateTime is used only to build the server fixture. The client uses an
        // injected monotone age and never compares these stamps to the phone.
        final phone = DateTime.now().toUtc();
        final server = DateTime.fromMillisecondsSinceEpoch(
          (phone.millisecondsSinceEpoch ~/ 1000) * 1000,
          isUtc: true,
        ).add(Duration(minutes: skew));
        final expiry = server.add(const Duration(seconds: 300));
        final stamp = server.toIso8601String();
        final ready = {
          ..._map(actual['ready']),
          'checked_at': stamp,
          'expires_at': expiry.toIso8601String(),
          'confirmation_token':
              '${expiry.millisecondsSinceEpoch ~/ 1000}.${'d' * 64}',
        };
        final completed = _map(actual['completed']);
        final receipt = _map(completed['receipt']);
        final deletion = _map(
          (_map(receipt['evidence'])['deletions'] as List).single,
        );
        final serverReceipt = {
          ...receipt,
          'completed_at': stamp,
          'evidence': {
            ..._map(receipt['evidence']),
            'deletions': [
              {...deletion, 'deleted_at': stamp},
            ],
          },
        };
        final request = _request(actual['check_request']);
        var ticks = Duration.zero;
        const responseTick = Duration(minutes: 20);
        var counts = 0;
        final api = CommunityAccountClient(
          supabaseUrl: 'https://example.invalid',
          publishableKey: 'test-key',
          client: MockClient((packet) async {
            counts++;
            final body = switch (packet.url.pathSegments.last) {
              'account-change-finish' => () {
                // A server receipt can arrive after the local send window.
                ticks += const Duration(minutes: 7);
                return {...completed, 'receipt': serverReceipt};
              }(),
              _ => () {
                if (ticks < responseTick) ticks = responseTick;
                return ready;
              }(),
            };
            return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
          }),
        );
        const bearer = 'fixture';
        Future<AccountChangeReady> readReady() async =>
            (await api.checkAccountChange(
                  accessToken: bearer,
                  request: request,
                  protocol: 1,
                  current: () async => true,
                  startResponseAge: () {
                    final received = ticks;
                    return () => ticks - received;
                  },
                ))
                as AccountChangeReady;
        final decision = await readReady();
        ticks += const Duration(seconds: 299);
        expect(decision.isFresh, isTrue);
        expect(
          (await api.finishAccountChange(
            accessToken: bearer,
            confirmation: decision,
            current: () async => true,
          )).completedAt,
          server,
        );
        expect(decision.isFresh, isFalse);
        expect(counts, 2);

        final beforeSend = await readReady();
        ticks += const Duration(seconds: 299);
        await expectLater(
          api.finishAccountChange(
            accessToken: bearer,
            confirmation: beforeSend,
            current: () async {
              ticks += const Duration(seconds: 1);
              return true;
            },
          ),
          throwsA(isA<CommunityAccountError>()),
        );
        expect(counts, 3);
        for (final invalidExpiry in [
          server,
          expiry.add(const Duration(seconds: 1)),
        ]) {
          expect(
            () => AccountChangeCheck.parse(
              {
                ...ready,
                'expires_at': invalidExpiry.toIso8601String(),
                'confirmation_token':
                    '${invalidExpiry.millisecondsSinceEpoch ~/ 1000}.${'d' * 64}',
              },
              request: request,
              protocol: 1,
            ),
            throwsFormatException,
          );
        }
        final prior =
            AccountChangeCheck.parse(
                  {
                    ..._map(actual['already_completed']),
                    'checked_at': stamp,
                    'receipt': serverReceipt,
                  },
                  request: request,
                  protocol: 1,
                )
                as AccountChangeAlreadyCompleted;
        expect(prior.receipt.completedAt, server);
        expect(
          () => AccountChangeCheck.parse(
            {
              ..._map(actual['already_completed']),
              'checked_at': server
                  .subtract(const Duration(seconds: 1))
                  .toIso8601String(),
              'receipt': serverReceipt,
            },
            request: request,
            protocol: 1,
          ),
          throwsFormatException,
        );

        var age = Duration.zero;
        final sameBody = {
          ...sameResponse(),
          'checked_at': stamp,
          'expires_at': expiry.toIso8601String(),
        };
        final keep =
            AccountChangeCheck.parse(
                  sameBody,
                  request: sameRequest,
                  protocol: 2,
                  session: session,
                  observations: observations,
                  responseAge: () => age,
                )
                as SameAccountReady;
        age = const Duration(seconds: 299);
        expect(keep.confirmationTime(), server.add(age));
        age = const Duration(seconds: 300);
        expect(keep.isFresh, isFalse);
        expect(keep.confirmationTime, throwsFormatException);
        for (final invalidExpiry in [
          server,
          expiry.subtract(const Duration(seconds: 1)),
          expiry.add(const Duration(seconds: 1)),
        ]) {
          expect(
            () => AccountChangeCheck.parse(
              {...sameBody, 'expires_at': invalidExpiry.toIso8601String()},
              request: sameRequest,
              protocol: 2,
              session: session,
              observations: observations,
            ),
            throwsFormatException,
          );
        }
      },
    );
  }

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
              )
              as AccountChangeReady;
      await client.finishAccountChange(
        accessToken: 'test-bearer',
        confirmation: ready,
        current: () async => true,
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
          ),
          throwsA(isA<CommunityAccountError>()),
          reason: 'HTTP $status with ${headers.keys.join()}',
        );
      }
    },
  );
}
