import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_schema.g.dart';

import '../../../support/control_v2_golden_driver.dart';

void main() {
  final contract = ControlV2Contract.instance;
  final vectors = loadControlV2Asset('golden-transitions.json');
  final bad = throwsA(isA<ControlV2ProtocolError>());
  final stage =
      ((vectors['scenarios'] as List).first['steps'] as List)
              .first['args']['rpc']['args']
          as Map;
  final ticket = Map<String, Object?>.from(stage['ticket'] as Map);
  final command = Map<String, Object?>.from(stage['command'] as Map);
  final handle = {
    ...ticket,
    'seq': 1,
    'requestId': 'r2:${ticket['rootId']}:w:1',
    'digest': contract.digest(ticket, 1, command),
  };

  test('runtime definition exactly matches single-owner shared schema', () {
    final bytes = File(
      'contracts/campaign-control-v2/schema.json',
    ).readAsBytesSync();
    expect(sha256.convert(bytes).toString(), controlV2SchemaSha256);
    expect(jsonDecode(controlV2SchemaJson), jsonDecode(utf8.decode(bytes)));
  });

  for (final raw in vectors['codec'] as List) {
    final c = raw as Map;
    test('production canonical codec consumes ${c['name']}', () {
      final value = c['core'] ?? c['value'];
      final canonical = controlV2Canonical(value);
      expect(canonical, c['canonical']);
      final bytes = utf8.encode(canonical);
      if (c.containsKey('sha256')) {
        expect(sha256.convert(bytes).toString(), c['sha256']);
      }
      if (c.containsKey('ticket')) {
        final key = vectors['syntheticHmacKeyHex'] as String;
        final mac = Hmac(sha256, [
          for (var i = 0; i < key.length; i += 2)
            int.parse(key.substring(i, i + 2), radix: 16),
        ]).convert(bytes).toString();
        expect(mac, c['hmacSha256']);
        final token = 'ct2.${base64Url.encode(bytes).replaceAll('=', '')}.$mac';
        expect(token, c['ticket']);
        contract.validateTicket({...value as Map, 'intentTicket': token});
      }
    });
  }

  test('scalar field ordering and exact integer/control encoding', () {
    expect(controlV2Canonical({'😀': 2, '\ue000': 1}), '{"":1,"😀":2}');
    expect(
      controlV2Canonical([9223372036854775807, '\u0000\b\t\n\f\r/']),
      '[9223372036854775807,"\\u0000\\b\\t\\n\\f\\r/"]',
    );
    expect(() => controlV2Canonical(1.0), bad);
    expect(() => controlV2Canonical(String.fromCharCode(0xd800)), bad);
    expect(() => controlV2Canonical({1: 'value'}), bad);
  });

  test('issued ticket, stage and exact handle validate in production', () {
    contract.validate('args_stageRequest', stage);
    contract.validate('requestHandle', handle);
    expect(contract.digest(ticket, 1, command), handle['digest']);
  });

  test(
    'unknown fields, missing fields, floating seq, wrong identity rejected',
    () {
      expect(
        () => contract.validate('args_stageRequest', {...stage, 'extra': true}),
        bad,
      );
      expect(
        () => contract.validate('requestHandle', {...handle}..remove('digest')),
        bad,
      );
      expect(
        () => contract.validate('requestHandle', {...handle, 'seq': 1.0}),
        bad,
      );
      expect(
        () => contract.validate('requestHandle', {...handle, 'seq': 2}),
        bad,
      );
      expect(
        () => contract.validate('requestHandle', {...handle, 'seq': 0}),
        bad,
      );
    },
  );

  test('ticket cannot cross lane, nonce, ordinal or original consumer', () {
    for (final change in [
      {'lane': 'settle'},
      {'intentNonce': '00000000-0000-4000-8000-000000000099'},
      {'consumerOwner': '00000000-0000-4000-8000-000000000099'},
      {'intentOrdinal': 2},
    ]) {
      expect(() => contract.validateTicket({...ticket, ...change}), bad);
    }
  });

  test('result grant only for first declared execution code', () {
    contract.validate('businessReply', {
      'businessMethod': 'enterUnit',
      'result': {'code': 'Running', 'grant': true, 'replayed': false},
    });
    for (final result in [
      {'code': 'Running', 'grant': true, 'replayed': true},
      {'code': 'AlreadyEntered', 'grant': true, 'replayed': false},
      {'code': 'Running', 'grant': true},
    ]) {
      expect(
        () => contract.validate('businessReply', {
          'businessMethod': 'enterUnit',
          'result': result,
        }),
        bad,
      );
    }
    expect(
      () => contract.validate('businessReply', {
        'businessMethod': 'requestEvaluation',
        'result': {'code': 'Ready', 'grant': true, 'replayed': false},
      }),
      bad,
    );
  });

  test(
    'lane observation verifies authoritative cursor and Int64 exhaustion',
    () {
      contract.validate('laneState', {
        'acceptedThrough': 1,
        'nextSeq': 2,
        'headState': 'empty',
        'sequenceExhausted': false,
      });
      contract.validate('laneState', {
        'acceptedThrough': 9223372036854775807,
        'nextSeq': null,
        'headState': 'empty',
        'sequenceExhausted': true,
      });
      expect(
        () => contract.validate('laneState', {
          'acceptedThrough': 1,
          'nextSeq': 1,
          'headState': 'empty',
          'sequenceExhausted': false,
        }),
        bad,
      );
    },
  );

  test(
    'NotPrepared requires native unassigned proof and complete lane snapshot',
    () {
      expect(
        () => contract.validate('transportReply', {
          'disposition': 'NotPreparedThisIntent',
          'grant': false,
        }),
        bad,
      );
      contract.validate('transportReply', {
        'disposition': 'NotPreparedThisIntent',
        'grant': false,
        'ticket': ticket,
        'intentState': 'unassigned',
        'laneState': {
          'acceptedThrough': 1,
          'nextSeq': 2,
          'headState': 'empty',
          'sequenceExhausted': false,
        },
      });
    },
  );

  test('immutable snapshots do not silently drop unknown key types', () {
    final original = {
      'nested': [1, 2],
    };
    final frozen = controlV2Freeze(original) as Map;
    original['nested']!.add(3);
    expect(frozen['nested'], [1, 2]);
    expect(() => (frozen['nested'] as List).add(4), throwsUnsupportedError);
    expect(() => controlV2Freeze({3: true}), bad);
  });

  test(
    'error distinguishes ambiguous acceptance and rejects unknown error code',
    () {
      contract.validate('error', {
        'code': 'Fault',
        'accepted': null,
        'retryable': false,
      });
      expect(
        () => contract.validate('error', {
          'code': 'ignored',
          'accepted': false,
          'retryable': true,
        }),
        bad,
      );
    },
  );

  test(
    'Ran outcome binds original child and rejects NotRun without real proof',
    () {
      final child = ticket['consumerOwner'];
      expect(
        () => contract.validate('businessCommand', {
          'businessMethod': 'endUnitWithOutcome',
          'payload': {
            'handle': child,
            'disposition': {
              'kind': 'Ran',
              'workIdentity': 'work',
              'outcomeId': ticket['intentNonce'],
              'outcome': 'NoProgress',
              'nowMs': 1,
            },
          },
        }),
        bad,
      );
      expect(
        () => contract.validate('businessCommand', {
          'businessMethod': 'endUnitWithOutcome',
          'payload': {
            'handle': child,
            'disposition': {
              'kind': 'NotRun',
              'reason': 'prepared_skip',
              'proof': {
                'operationId': child,
                'consumerOwner': child,
                'nativeAdmission': 'entered',
                'businessBodyLatch': 'started',
                'preparationEnded': true,
                'childrenEnded': true,
              },
            },
          },
        }),
        bad,
      );
    },
  );
}
