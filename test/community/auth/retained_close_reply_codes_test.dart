// Schema gate for permit-close replies: actualTxnEnd / abandonWrite /
// closeProtected only admit Closed. The real host never emits anything else
// for these methods (it Closes or throws), so the forged replies below are
// built by the test deliberately — that is the point. They go through the
// product's actual response entry (ControlV2Contract.instance.validate, the
// same call ControlV2Transport._businessResult makes before constructing a
// ControlV2Result). No validation logic is reimplemented here: a passing
// Closed and the rejection of everything else are both decided by the
// shipped contract asset.
//
// Why this matters: the inline `reply.code != 'Closed'` checks in
// M1fAuthWritePort._close / _closeProtected are unreachable through the
// typed API (anything non-Closed dies here first), so this gate is the live
// defense that "non-Closed is never treated as closed". Unit-level, no host.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';

import '../../support/control_v2_native_process.dart';

void main() {
  Map<String, Object?> reply(String method, String code) => {
    'businessMethod': method,
    'result': {'code': code, 'grant': false, 'replayed': false},
  };

  group('permit-close replies admit only Closed', () {
    for (final method in ['actualTxnEnd', 'abandonWrite', 'closeProtected']) {
      test('$method admits Closed', () {
        ControlV2Contract.instance.validate(
          'businessReply',
          reply(method, 'Closed'),
        );
      });
      for (final code in ['Busy', 'Ended', 'Granted', 'Stopped']) {
        test('$method rejects $code', () {
          expect(
            () => ControlV2Contract.instance.validate(
              'businessReply',
              reply(method, code),
            ),
            throwsA(isA<ControlV2ProtocolError>()),
          );
        });
      }
      // §6 C: malformed grant/replayed types reach the strict decoder —
      // they throw instead of being coerced to false.
      for (final bad in ['true', 1, 0, null]) {
        test('$method rejects grant=$bad without coercion', () {
          expect(
            () => ControlV2Contract.instance.validate('businessReply', {
              'businessMethod': method,
              'result': {'code': 'Closed', 'grant': bad, 'replayed': false},
            }),
            throwsA(isA<ControlV2ProtocolError>()),
          );
        });
        test('$method rejects replayed=$bad without coercion', () {
          expect(
            () => ControlV2Contract.instance.validate('businessReply', {
              'businessMethod': method,
              'result': {'code': 'Closed', 'grant': false, 'replayed': bad},
            }),
            throwsA(isA<ControlV2ProtocolError>()),
          );
        });
      }
    }
  });

  group('malformed status preserves already acquired native identity', () {
    test('forged status is rejected and epochs do not move', () async {
      final executable = Platform.environment['SR_CONTROL_V2_HOST'];
      if (executable == null || !File(executable).existsSync()) {
        throw StateError(
          'SR_CONTROL_V2_HOST must name actual retained Kotlin host',
        );
      }
      final host = await ControlV2NativeProcess.start(executable);
      try {
        var malformed = false;
        final client = CampaignControlClient(
          (method, args) async {
            final reply = await host.invoke(method, args);
            if (malformed && method == 'status' && reply != null) {
              // Real reply bytes with a broken grant type and foreign
              // epochs: the entry must reject before adopting anything.
              final forged = Map<Object?, Object?>.from(reply);
              forged['code'] = 'Ready';
              forged['grant'] = 'false';
              forged['ledgerEpoch'] = 'foreign';
              forged['processEpoch'] = 'foreign';
              forged['engineId'] = 'foreign';
              return forged;
            }
            return reply;
          },
          newRequestId: controlV2NewNonce,
        );
        await client.status();
        final epoch = client.ledgerEpoch, engine = client.engineId;
        expect(epoch, isNotNull);
        malformed = true;
        await expectLater(
          client.status(),
          throwsA(
            isA<ControlError>().having((e) => e.code, 'code', 'ProtocolUnknown'),
          ),
        );
        expect(client.ledgerEpoch, epoch);
        expect(client.engineId, engine);
        malformed = false;
        expect((await client.status()).code, isNotEmpty);
        expect(client.ledgerEpoch, epoch);
      } finally {
        await host.close();
      }
    });
  });
}
