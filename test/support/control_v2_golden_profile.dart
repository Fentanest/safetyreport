part of 'control_v2_golden_driver.dart';

// Frozen optlink-4.9 wire executes assignments, but release stays blocked: L1
// source-lost disposition is still UNRESOLVED in the frozen schema
// (x-originalCleanupConfirmation.L1) and CREATION-SCOPE.md §7 keeps every
// unexecuted adapter/cut INCOMPLETE and release-blocking.
const _contractReviewApproved = false;
const _contractRevision = 'optlink-4.9';
// E9 (D274): case61 (user-confirmed sharing restart) follows D227 like the other recovery cases.
const _deferredIos = <int>{46, 47, 48, 49, 50, 51, 52, 53, 55, 56, 57, 58, 59, 61};
Never _invalid() => throw const ControlV2ProtocolError('selected_profile');
Map _map(Object? value) => value is Map ? value : _invalid();
List _list(Object? value) => value is List ? value : _invalid();
bool _same(Object? a, Object? b) =>
    controlV2Canonical(a) == controlV2Canonical(b);

/// Execution metadata, never source/ledger evidence. Policies must be explicitly
/// selected in BOTH frozen assets. No platform/first-choice/default inference.
final class ControlV2SelectedProfile {
  ControlV2SelectedProfile._(this._vectors);
  factory ControlV2SelectedProfile.fromAssets({
    required Map schema,
    required Map vectors,
  }) {
    // Executes only against a FROZEN optlink-4.9 contract read from the
    // assets themselves (4.9, 4.9.1 E2, ...). A review-required or other
    // revision is refused; the exact frozen label is not duplicated here.
    final status = schema['x-reviewStatus'];
    if (schema['contractRevision'] != _contractRevision ||
        vectors['contractRevision'] != _contractRevision ||
        status is! String ||
        !status.startsWith('FROZEN_OPTLINK_4_9')) {
      _invalid();
    }
    final a = _map(schema['x-policyDecisions']),
        b = _map(vectors['policyDecisions']);
    if (!_same(a, b) ||
        a.length != 2 ||
        !a.containsKey('legacyUnprovenEmpty') ||
        !a.containsKey('iosRecoveryTiming')) {
      _invalid();
    }
    for (final entry in const {
      'legacyUnprovenEmpty': ('first_binding_exception', 'D228'),
      'iosRecoveryTiming': ('defer_ios', 'D227'),
    }.entries) {
      final policy = _map(a[entry.key]);
      if (policy['status'] != 'SELECTED' ||
          policy['selected'] != entry.value.$1 ||
          policy['decision'] != entry.value.$2 ||
          !_map(policy['choices']).containsKey(entry.value.$1)) {
        _invalid();
      }
    }
    final frozen = controlV2Freeze(vectors) as Map;
    final profile = ControlV2SelectedProfile._(frozen);
    final ids = _list(
      frozen['scenarios'],
    ).map((c) => _map(c)['caseId']).toList();
    if (!_same(ids, List.generate(61, (i) => i + 1))) _invalid();
    final ios = profile.assignment(platform: 'ios');
    if (!_same(
      ios.deferredIds.toList()..sort(),
      _deferredIos.toList()..sort(),
    )) {
      _invalid();
    }
    profile.assignment(platform: 'android');
    return profile;
  }
  final Map _vectors;

  ControlV2GoldenAssignment assignment({
    required String platform,
    String? executor,
  }) {
    if (!{'android', 'ios'}.contains(platform) ||
        (executor != null &&
            !{'native_only', 'dart_only', 'dart_native'}.contains(executor))) {
      _invalid();
    }
    final result = <ControlV2GoldenCase>[];
    final platformBlockers = <int>[];
    for (final value in _list(_vectors['scenarios'])) {
      final scenario = _map(value);
      final id = scenario['caseId'] as int;
      final policy = _map(_map(scenario['platforms'])[platform]);
      if (!const {
        'DEFERRED_IOS',
        'engine_completion',
        'engine_unused',
        'removed_entry_policy',
        'runtime',
        'runtime_deferred_surface',
      }.contains(policy['mode'])) {
        _invalid();
      }
      var base = _list(scenario['steps']);
      if (scenario.containsKey('decisionBranches')) {
        final branches = _list(scenario['decisionBranches']);
        if (id != 59 || branches.length != 1) _invalid();
        final branch = _map(branches.single);
        if (branch['decisionId'] != 'legacyUnprovenEmpty' ||
            branch['selected'] != 'first_binding_exception' ||
            branch['decision'] != 'D228') {
          _invalid();
        }
        final selected = _list(
          _map(_map(branch['variants'])['first_binding_exception'])['steps'],
        );
        final materialized = [..._list(scenario['commonSteps']), ...selected];
        if (!_same(base, materialized) ||
            !_same(branch['inactiveVariants'], ['reject_unknown'])) {
          _invalid();
        }
        base = materialized;
      }
      final owner = policy.containsKey('executor')
          ? policy['executor']
          : scenario['executor'];
      if (!{'native_only', 'dart_only', 'dart_native'}.contains(owner)) {
        _invalid();
      }
      final deferred = policy['mode'] == 'DEFERRED_IOS';
      final steps = policy.containsKey('steps') ? _list(policy['steps']) : base;
      if (deferred) {
        if (platform != 'ios' ||
            !_deferredIos.contains(id) ||
            steps.isNotEmpty ||
            policy['releaseBlocker'] != true ||
            policy['requiredBeforeIosRelease'] != true ||
            policy['scope'] != 'ios_release' ||
            policy['decisionId'] != 'iosRecoveryTiming' ||
            policy['selected'] != 'defer_ios' ||
            policy['decision'] != 'D227') {
          _invalid();
        }
      } else {
        if ((platform == 'ios' && _deferredIos.contains(id)) ||
            steps.isEmpty ||
            policy['mode'] is! String ||
            (policy['mode'] as String).startsWith('DEFERRED')) {
          _invalid();
        }
        for (final item in steps) {
          final step = _map(item);
          if (step['action'] is! String ||
              (step['action'] as String).isEmpty ||
              step['args'] is! Map ||
              step['expect'] is! Map) {
            _invalid();
          }
        }
      }
      if (deferred) platformBlockers.add(id);
      if (executor != null && owner != executor) continue;
      final seed = <String, dynamic>{
        ..._map(_vectors['defaultSeed']).cast<String, dynamic>(),
        if (scenario.containsKey('seed'))
          ..._map(scenario['seed']).cast<String, dynamic>(),
        if (policy.containsKey('seed'))
          ..._map(policy['seed']).cast<String, dynamic>(),
      };
      result.add(
        ControlV2GoldenCase._(
          id,
          scenario['name'] as String,
          owner as String,
          deferred,
          controlV2Freeze(seed) as Map<String, dynamic>,
          List.unmodifiable(
            steps.map((s) => controlV2Freeze(s) as Map<String, dynamic>),
          ),
        ),
      );
    }
    if (result.isEmpty) _invalid();
    return ControlV2GoldenAssignment._(
      platform,
      executor,
      List.unmodifiable(result),
      List.unmodifiable(platformBlockers),
    );
  }
}

final class ControlV2GoldenCase {
  const ControlV2GoldenCase._(
    this.id,
    this.name,
    this.executor,
    this.deferred,
    this.seed,
    this.steps,
  );
  final int id;
  final String name, executor;
  final bool deferred;
  final Map<String, dynamic> seed;
  final List<Map<String, dynamic>> steps;
}

final class ControlV2GoldenAssignment {
  const ControlV2GoldenAssignment._(
    this.platform,
    this.executor,
    this.cases,
    this.platformReleaseBlockerIds,
  );
  final String platform;
  final String? executor;
  final List<ControlV2GoldenCase> cases;

  /// Platform policy blockers also apply to roles with no own deferred case.
  final List<int> platformReleaseBlockerIds;
  List<int> get runtimeIds =>
      List.unmodifiable(cases.where((c) => !c.deferred).map((c) => c.id));
  List<int> get deferredIds =>
      List.unmodifiable(cases.where((c) => c.deferred).map((c) => c.id));
  List<int> get assignedIds => List.unmodifiable(cases.map((c) => c.id));
}

/// A pending report cannot fabricate executed cases; only the runner records
/// successful actual steps. Deferred entries remain NOT_IMPLEMENTED blockers.
final class ControlV2GoldenReport {
  ControlV2GoldenReport.pending(this.assignment) : _executed = const [];
  ControlV2GoldenReport._completed(this.assignment, List<int> executed)
    : _executed = List.unmodifiable(executed) {
    if (!_same(executed, assignment.runtimeIds)) _invalid();
  }
  final ControlV2GoldenAssignment assignment;
  final List<int> _executed;
  List<int> get executedIds => _executed;
  List<int> get deferredIds => assignment.deferredIds;
  bool get supportedCasesComplete => _same(_executed, assignment.runtimeIds);

  /// This role's steps plus platform policy; other executors remain separate.
  bool get releaseReady =>
      supportedCasesComplete &&
      assignment.platformReleaseBlockerIds.isEmpty &&
      _contractReviewApproved;
  void requireReleaseReady() {
    if (!releaseReady) throw StateError('control_profile_release_blocked');
  }

  Map<String, Object?> toJson() => {
    'contractRevision': _contractRevision,
    'contractReviewApproved': _contractReviewApproved,
    'platform': assignment.platform,
    'executor': assignment.executor,
    'assigned': assignment.assignedIds,
    'executed': executedIds,
    'notRun': assignment.runtimeIds
        .where((id) => !executedIds.contains(id))
        .toList(),
    'deferred': [
      for (final id in deferredIds)
        {
          'caseId': id,
          'status': 'DEFERRED_IOS',
          'implementation': 'NOT_IMPLEMENTED',
          'releaseBlocker': true,
          'scope': 'ios_release',
        },
    ],
    'platformReleaseBlockerIds': assignment.platformReleaseBlockerIds,
    'supportedCasesComplete': supportedCasesComplete,
    'releaseReady': releaseReady,
  };
}
