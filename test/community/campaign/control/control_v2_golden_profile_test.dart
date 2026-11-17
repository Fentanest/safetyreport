import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import '../../../support/control_v2_golden_driver.dart';

Map copy(Map value) =>
    (jsonDecode(jsonEncode(value)) as Map).cast<String, dynamic>();

final class _NeverRun implements ControlV2GoldenDriver {
  int calls = 0;
  @override
  Future<void> reset(Map<String, dynamic> seed) async {
    calls++;
    throw StateError('must_not_execute');
  }

  @override
  Future<Map<String, Object?>> act(
    String action,
    Map<String, dynamic> args,
  ) async {
    calls++;
    throw StateError('must_not_execute');
  }
}

void main() {
  late Map schema, vectors;
  setUp(() {
    schema = loadControlV2Asset('schema.json');
    vectors = loadControlV2Asset('golden-transitions.json');
  });
  ControlV2SelectedProfile profile() =>
      ControlV2SelectedProfile.fromAssets(schema: schema, vectors: vectors);
  test(
    'selected Android61 and iOS47 plus14 blockers stay separately assigned (E9: case61)',
    () {
      final p = profile();
      final android = p.assignment(platform: 'android');
      final ios = p.assignment(platform: 'ios');
      expect(android.runtimeIds, hasLength(61));
      expect(android.deferredIds, isEmpty);
      expect(ios.runtimeIds, hasLength(47));
      expect(ios.deferredIds, [
        46,
        47,
        48,
        49,
        50,
        51,
        52,
        53,
        55,
        56,
        57,
        58,
        59,
        61,
      ]);
      for (final pair in [
        ('native_only', 28, 24, 4),
        ('dart_only', 2, 3, 0),
        ('dart_native', 31, 20, 10),
      ]) {
        expect(
          p.assignment(platform: 'android', executor: pair.$1).runtimeIds,
          hasLength(pair.$2),
        );
        final own = p.assignment(platform: 'ios', executor: pair.$1);
        expect(own.runtimeIds, hasLength(pair.$3));
        expect(own.deferredIds, hasLength(pair.$4));
      }
    },
  );
  test('case59 executes common plus explicitly selected D228 branch only', () {
    final c = profile()
        .assignment(platform: 'android')
        .cases
        .singleWhere((c) => c.id == 59);
    expect(c.steps, hasLength(5));
    final branch = c.steps.singleWhere(
      (s) => s['action'] == 'creation_execute_unproven_legacy_policy',
    );
    expect((branch['args'] as Map)['profile'], 'first_binding_exception');
    expect(
      c.steps.last['action'],
      'creation_exception_reject_positive_unreadable_or_current_generation',
    );
    expect(jsonEncode(c.steps), isNot(contains('reject_unknown')));
  });
  test(
    'pending profile metadata never claims executed tests or iOS release readiness',
    () {
      final report = ControlV2GoldenReport.pending(
        profile().assignment(platform: 'ios'),
      );
      expect(report.executedIds, isEmpty);
      expect(report.supportedCasesComplete, isFalse);
      expect(report.releaseReady, isFalse);
      expect(report.requireReleaseReady, throwsStateError);
      final wire = report.toJson();
      expect(wire['notRun'], hasLength(47));
      final deferred = wire['deferred'] as List;
      expect(deferred, hasLength(14));
      expect(
        deferred.every(
          (c) =>
              (c as Map)['status'] == 'DEFERRED_IOS' &&
              c['implementation'] == 'NOT_IMPLEMENTED' &&
              c['releaseBlocker'] == true,
        ),
        isTrue,
      );
    },
  );
  test(
    'legacy void runner fails before native actions when deferred cannot be reported',
    () async {
      final driver = _NeverRun();
      await expectLater(
        runControlV2GoldenTransitions(
          driver,
          platform: 'ios',
          executor: 'dart_native',
        ),
        throwsStateError,
      );
      expect(driver.calls, 0);
    },
  );
  for (final name in [
    'missing',
    'unselected',
    'wrong',
    'conflicting',
    'absent-decision',
  ]) {
    test(
      'invalid selected policy $name cannot choose a default or first variant',
      () {
        schema = copy(schema);
        vectors = copy(vectors);
        final a =
            (schema['x-policyDecisions'] as Map)['iosRecoveryTiming'] as Map;
        final b =
            (vectors['policyDecisions'] as Map)['iosRecoveryTiming'] as Map;
        switch (name) {
          case 'missing':
            a.remove('selected');
          case 'unselected':
            a['status'] = b['status'] = 'PENDING';
          case 'wrong':
            a['selected'] = b['selected'] = 'together';
          case 'conflicting':
            b['selected'] = 'together';
          case 'absent-decision':
            a.remove('decision');
            b.remove('decision');
        }
        expect(profile, throwsA(isA<ControlV2ProtocolError>()));
      },
    );
  }
  test(
    'inactive case59 materialization is rejected even if its steps are nonempty',
    () {
      vectors = copy(vectors);
      final c = (vectors['scenarios'] as List)[58] as Map;
      final branch = (c['decisionBranches'] as List).single as Map;
      c['steps'] = [
        ...c['commonSteps'] as List,
        ...((branch['variants'] as Map)['reject_unknown'] as Map)['steps']
            as List,
      ];
      expect(profile, throwsA(isA<ControlV2ProtocolError>()));
    },
  );
  for (final key in [
    'releaseBlocker',
    'requiredBeforeIosRelease',
    'selected',
    'steps',
  ]) {
    test('deferred metadata $key is required, not an ordinary skip', () {
      vectors = copy(vectors);
      final policy =
          (((vectors['scenarios'] as List)[45] as Map)['platforms']
                  as Map)['ios']
              as Map;
      policy.remove(key);
      expect(profile, throwsA(isA<ControlV2ProtocolError>()));
    });
  }
  test(
    'changed deferred set or an empty supported case cannot vanish from totals',
    () {
      vectors = copy(vectors);
      final policy =
          (((vectors['scenarios'] as List)[53] as Map)['platforms']
                  as Map)['ios']
              as Map;
      policy.addAll(<String, dynamic>{
        'mode': 'DEFERRED_IOS',
        'releaseBlocker': true,
        'requiredBeforeIosRelease': true,
        'scope': 'ios_release',
        'selected': 'defer_ios',
        'decision': 'D227',
        'decisionId': 'iosRecoveryTiming',
        'steps': [],
      });
      expect(profile, throwsA(isA<ControlV2ProtocolError>()));
    },
  );
  test(
    'empty supported Android steps fail instead of being silently skipped',
    () {
      vectors = copy(vectors);
      ((vectors['scenarios'] as List)[0] as Map)['steps'] = [];
      expect(profile, throwsA(isA<ControlV2ProtocolError>()));
    },
  );
  test(
    'an extra unreviewed decision cannot escape selected profile validation',
    () {
      schema = copy(schema);
      vectors = copy(vectors);
      (schema['x-policyDecisions'] as Map)['extra'] = {
        'status': 'SELECTED',
        'selected': 'invented',
      };
      (vectors['policyDecisions'] as Map)['extra'] = {
        'status': 'SELECTED',
        'selected': 'invented',
      };
      expect(profile, throwsA(isA<ControlV2ProtocolError>()));
    },
  );
  test('unknown mode, platform or executor cannot be inferred as runtime', () {
    final p = profile();
    expect(
      () => p.assignment(platform: 'web'),
      throwsA(isA<ControlV2ProtocolError>()),
    );
    expect(
      () => p.assignment(platform: 'android', executor: 'first'),
      throwsA(isA<ControlV2ProtocolError>()),
    );
    vectors = copy(vectors);
    ((((vectors['scenarios'] as List).first as Map)['platforms']
                as Map)['android']
            as Map)['mode'] =
        'unknown';
    expect(profile, throwsA(isA<ControlV2ProtocolError>()));
  });
  test(
    'global iOS blockers remain visible even for a role with zero own deferrals',
    () {
      final assignment = profile().assignment(
        platform: 'ios',
        executor: 'dart_only',
      );
      expect(assignment.deferredIds, isEmpty);
      expect(assignment.platformReleaseBlockerIds, [
        46,
        47,
        48,
        49,
        50,
        51,
        52,
        53,
        55,
        56,
        57,
        58,
        59,
        61,
      ]);
      final report = ControlV2GoldenReport.pending(assignment);
      expect(
        report.toJson()['platformReleaseBlockerIds'],
        assignment.platformReleaseBlockerIds,
      );
      expect(report.requireReleaseReady, throwsStateError);
    },
  );
}
