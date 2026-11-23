import 'package:flutter_test/flutter_test.dart';
import '../../integration_test/support/restore_gate_protocol.dart';

void main() {
  test('public backup filename identifies exactly the host run', () {
    final run = 'a' * 32;
    expect(gatePublicBackupFilename(run), 'backup_data_gate_$run.db');
    expect(
      gatePublicBackupFilename('b' * 32),
      isNot(gatePublicBackupFilename(run)),
    );
    expect(() => gatePublicBackupFilename('../other'), throwsStateError);
  });
  test(
    'checkpoint not reached and restore error both fail kill phase',
    () async {
      await expectLater(requireGateInterruption(() async {}), throwsStateError);
      await expectLater(
        requireGateInterruption(() async {
          throw Exception('restore failed');
        }),
        throwsException,
      );
    },
  );

  test(
    'verify requires matching checkpoint, nonce, PID and host death evidence',
    () {
      final killRequest = {
        'run': 'a' * 32,
        'phase': 'kill:after-copy:exchange-good:1',
      };
      final marker = {
        ...killRequest,
        'pid': 777,
        'point': 'after-copy',
        'path': '/db.exchange-good-x',
        'nth': 1,
      };
      final event = {
        ...killRequest,
        'pid': 777,
        'event': 'kill-reached',
        'marker': marker,
      };
      final receipt = {
        'request': killRequest,
        'event': event,
        'marker': marker,
        'status': 'killed',
        'observed_dead': true,
      };
      final request = {
        'run': 'b' * 32,
        'phase': 'verify',
        'killEvidence': receipt,
      };
      final state = {...killRequest, 'pid': 777};
      void verify({
        Map? req,
        Map? savedState,
        Map? savedMarker,
        int pid = 999,
      }) => requireGateKillEvidence(
        request: req ?? request,
        state: savedState ?? state,
        marker: savedMarker ?? marker,
        verifyPid: pid,
      );
      verify();
      expect(
        () => verify(savedState: {...state, 'verifiedRun': killRequest['run']}),
        throwsStateError,
      );
      verify(savedState: {...state, 'verifiedRun': 'a-different-old-run'});
      expect(() => verify(req: {'run': 'b' * 32}), throwsStateError);
      expect(
        () => verify(
          req: {
            ...request,
            'killEvidence': {...receipt, 'observed_dead': false},
          },
        ),
        throwsStateError,
      );
      expect(() => verify(savedMarker: {}), throwsStateError);
      expect(
        () => verify(savedMarker: {...marker, 'run': 'previous'}),
        throwsStateError,
      );
      expect(
        () => verify(savedState: {...state, 'run': 'previous'}),
        throwsStateError,
      );
      expect(
        () => verify(savedMarker: {...marker, 'nth': 2}),
        throwsStateError,
      );
      expect(
        () => verify(savedMarker: {...marker, 'point': 'wrong'}),
        throwsStateError,
      );
      expect(
        () => verify(savedMarker: {...marker, 'path': '/wrong'}),
        throwsStateError,
      );
      expect(
        () => verify(savedState: {...state, 'pid': 888}),
        throwsStateError,
      );
      expect(() => verify(pid: 777), throwsStateError);
      expect(
        () => verify(req: {...request, 'run': killRequest['run']}),
        throwsStateError,
      );
    },
  );
}
