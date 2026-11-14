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
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';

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
}
