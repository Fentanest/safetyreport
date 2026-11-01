// M1b item5: challenge 진입 fence (account/grant/epoch).
import 'package:flutter_test/flutter_test.dart';

import 'package:safetyreport/community/challenge/challenge_entry_fence.dart';
import 'package:safetyreport/community/challenge/challenge_models.dart';

IssuedChallenge testChallenge({
  String account = '22222222-2222-4222-8222-222222222222',
  String dataset = 'a',
  String connection = '33333333-3333-4333-8333-333333333333',
}) =>
    IssuedChallenge(
      id: '11111111-1111-4111-8111-111111111111',
      accountId: account,
      datasetKey: dataset * 64,
      connectionId: connection,
      keyId: '44444444-4444-4444-8444-444444444444',
      targets: [ChallengeTarget('b' * 64, 2)],
      comparatorVersion: 'community-v3-comparator-1',
      issuedAt: DateTime.utc(2026, 11, 1, 3),
      expiresAt: DateTime.utc(2026, 11, 1, 4),
      nonce: 'n1',
      policyEpoch: 1,
      mode: 'observe',
      scoreGeneration: 1,
    );

Map<String, Object?> liveCtx() => {
      'contributor_fingerprint': 'fp1',
      'connection_id': '33333333-3333-4333-8333-333333333333',
      'writer_epoch': 7,
      'dataset_key': 'a' * 64,
      'consent_grant_id': 'g1',
    };

void main() {
  group('challengeEnqueueAllowed', () {
    test('live 일치 시 허용', () {
      expect(
        challengeEnqueueAllowed(
          challenge: testChallenge(),
          liveContext: liveCtx(),
          liveOwner: '22222222-2222-4222-8222-222222222222',
        ),
        isTrue,
      );
    });
    test('live 없음·owner 불일치 시 거부', () {
      expect(
        challengeEnqueueAllowed(
          challenge: testChallenge(),
          liveContext: null,
          liveOwner: '22222222-2222-4222-8222-222222222222',
        ),
        isFalse,
      );
      expect(
        challengeEnqueueAllowed(
          challenge: testChallenge(),
          liveContext: liveCtx(),
          liveOwner: null,
        ),
        isFalse,
      );
      expect(
        challengeEnqueueAllowed(
          challenge: testChallenge(),
          liveContext: liveCtx(),
          liveOwner: 'other',
        ),
        isFalse,
      );
    });
    test('dataset/connection 불일치 시 거부', () {
      expect(
        challengeEnqueueAllowed(
          challenge: testChallenge(dataset: 'b'),
          liveContext: liveCtx(),
          liveOwner: '22222222-2222-4222-8222-222222222222',
        ),
        isFalse,
      );
      expect(
        challengeEnqueueAllowed(
          challenge: testChallenge(
              connection: '44444444-4444-4444-8444-444444444444'),
          liveContext: liveCtx(),
          liveOwner: '22222222-2222-4222-8222-222222222222',
        ),
        isFalse,
      );
    });
    test('grant/epoch 없으면 거부', () {
      final noGrant = liveCtx()..remove('consent_grant_id');
      expect(
        challengeEnqueueAllowed(
          challenge: testChallenge(),
          liveContext: noGrant,
          liveOwner: '22222222-2222-4222-8222-222222222222',
        ),
        isFalse,
      );
      final noEpoch = liveCtx()..remove('writer_epoch');
      expect(
        challengeEnqueueAllowed(
          challenge: testChallenge(),
          liveContext: noEpoch,
          liveOwner: '22222222-2222-4222-8222-222222222222',
        ),
        isFalse,
      );
    });

    test('expected grant/epoch와 live가 다르면 거부 (교체 검출, P2-A)', () {
      // ACK 수신 시 g1/7이었는데 live가 g2/8이면 거부.
      expect(
        challengeEnqueueAllowed(
          challenge: testChallenge(),
          liveContext: {
            ...liveCtx(),
            'consent_grant_id': 'g2',
            'writer_epoch': 8,
          },
          liveOwner: '22222222-2222-4222-8222-222222222222',
          expectedGrantId: 'g1',
          expectedEpoch: 7,
        ),
        isFalse,
      );
      expect(
        challengeEnqueueAllowed(
          challenge: testChallenge(),
          liveContext: {
            ...liveCtx(),
            'consent_grant_id': 'g2',
            'writer_epoch': 8,
          },
          liveOwner: '22222222-2222-4222-8222-222222222222',
          expectedGrantId: 'g2',
          expectedEpoch: 8,
        ),
        isTrue,
      );
    });
  });
}
