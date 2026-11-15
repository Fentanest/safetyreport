// Review P3-1: a helper scope-settle attempt that produces no evidence still releases NOTHING (fail-safe, same
// claim retries later), and its failure is recorded by a closed kind instead of vanishing in `catch (_) {}`.
import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';

class _Receipts implements ScopeReceiptSource {
  _Receipts(this.fail);
  final Object Function() fail;
  var calls = 0;
  @override
  Future<int> finishScopes(
    ReclaimClaim c,
    String o,
    String f,
    String h,
    List<int> s,
  ) async {
    calls++;
    throw fail();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ReceivePort observer;
  setUp(() {
    OrphanDbRecovery.scopeSettleFailures.clear();
    // The helper's exit is on record: the settle reaches the native receipt step.
    observer = ReceivePort()
      ..listen((m) {
        if (m is List && m.first == 'record')
          (m[2] as SendPort).send({'exited': true});
      });
    IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
    IsolateNameServer.registerPortWithName(
      observer.sendPort,
      HelperExitObserver.portName,
    );
  });
  tearDown(() {
    IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
    observer.close();
  });

  for (final (name, fail, kind)
      in <(String, Object Function(), ScopeSettleFailure)>[
        (
          'native refusal',
          () => PlatformException(code: 'FILE_STORAGE'),
          ScopeSettleFailure.nativeRefused,
        ),
        ('timeout', () => TimeoutException('x'), ScopeSettleFailure.timeout),
        (
          'protocol',
          () => StateError('reply'),
          ScopeSettleFailure.helperProtocol,
        ),
        ('anything else', () => Exception('x'), ScopeSettleFailure.other),
      ]) {
    test('$name: nothing released, kind recorded', () async {
      final receipts = _Receipts(fail);
      final released = await OrphanDbRecovery.debugSettleScopes(
        receipts,
        const ReclaimClaim('claim', 'op'),
        'owner',
        '/data/community.db',
        [
          {'host': 'abcdef12', 'id': 7},
        ],
      );
      expect(
        receipts.calls,
        1,
        reason: 'the receipt step was actually attempted',
      );
      expect(released, 0);
      expect(OrphanDbRecovery.scopeSettleFailures, {kind: 1});
    });
  }
}
