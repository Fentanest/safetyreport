import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../services/app_prefs_keys.dart';
import '../services/report_filter_spec.dart';
import '../services/report_policy.dart';
import 'report.dart';

/// 자동 별점의 처분 결과 버킷. 한 신고는 정확히 한 버킷에만 들어간다.
enum AutoRatingDisposition {
  fine('과태료'),
  warning('경고/범칙금'),
  reject('불수용/기타'),
  acceptNoPenalty('수용 (처분 없음)'),
  partialNoPenalty('일부수용 (처분 없음)'),
  answeredUnknown('답변완료 (처분 미확인)');

  const AutoRatingDisposition(this.label);

  final String label;

  /// 신고를 단일 버킷으로 판정한다. 미완료·제외 상태는 null(규칙에 매칭하지 않음).
  static AutoRatingDisposition? classify(Report report) {
    if (ReportPolicy.hasFine(report.fineInfo)) return fine;
    if (ReportPolicy.hasWarning(report.fineInfo)) return warning;
    if (ReportPolicy.isReject(report.status)) return reject;
    return switch (ReportPolicy.norm(report.status)) {
      '수용' => acceptNoPenalty,
      '일부수용' => partialNoPenalty,
      '답변완료' => answeredUnknown,
      _ => null,
    };
  }

  static AutoRatingDisposition? fromName(String? name) {
    for (final value in values) {
      if (value.name == name) return value;
    }
    return null;
  }
}

/// 「담당자(특정 이름 또는 모두) + 처분 결과 → 별점 1~5」 규칙 하나.
/// 분류(category) 조건은 두지 않는다.
class AutoRatingRule {
  const AutoRatingRule({
    this.manager = '',
    required this.disposition,
    required this.score,
  });

  /// 담당자 이름. 비어 있으면 '모두'.
  final String manager;
  final AutoRatingDisposition disposition;
  final int score;

  bool get isAllManagers => managerKey.isEmpty;

  /// 비교용 담당자 키(앞뒤 공백 제거, 대소문자 구분).
  String get managerKey => ReportPolicy.norm(manager);

  String get managerLabel => isAllManagers ? '모두' : managerKey;

  int get clampedScore => score.clamp(1, 5);

  bool matchesManager(Report report) =>
      isAllManagers ||
      ReportFilterSpec.matchesExactText(report.manager, manager);

  Map<String, dynamic> toJson() => {
    'manager': managerKey,
    'disposition': disposition.name,
    'score': clampedScore,
  };

  static AutoRatingRule? fromJson(Map<String, dynamic> json) {
    final disposition = AutoRatingDisposition.fromName(
      json['disposition']?.toString(),
    );
    if (disposition == null) return null;
    final rawScore = json['score'];
    final score = rawScore is num
        ? rawScore.toInt()
        : int.tryParse(rawScore?.toString() ?? '');
    if (score == null || score < 1 || score > 5) return null;
    return AutoRatingRule(
      manager: ReportPolicy.norm(json['manager']?.toString() ?? ''),
      disposition: disposition,
      score: score,
    );
  }

  AutoRatingRule copyWith({
    String? manager,
    AutoRatingDisposition? disposition,
    int? score,
  }) => AutoRatingRule(
    manager: manager ?? this.manager,
    disposition: disposition ?? this.disposition,
    score: score ?? this.score,
  );

  @override
  bool operator ==(Object other) =>
      other is AutoRatingRule &&
      other.managerKey == managerKey &&
      other.disposition == disposition &&
      other.score == score;

  @override
  int get hashCode => Object.hash(managerKey, disposition, score);
}

/// 자동 별점 전체 설정. 기본값은 꺼짐 + 규칙 없음.
class AutoRatingConfig {
  const AutoRatingConfig({this.enabled = false, this.rules = const []});

  final bool enabled;
  final List<AutoRatingRule> rules;

  AutoRatingConfig copyWith({bool? enabled, List<AutoRatingRule>? rules}) =>
      AutoRatingConfig(
        enabled: enabled ?? this.enabled,
        rules: List<AutoRatingRule>.unmodifiable(rules ?? this.rules),
      );

  /// 같은 (담당자, 처분 결과) 조합이 이미 있는지. [exceptIndex] 는 수정 중인 규칙.
  bool hasRule(
    String manager,
    AutoRatingDisposition disposition, {
    int? exceptIndex,
  }) {
    final key = ReportPolicy.norm(manager);
    for (var i = 0; i < rules.length; i++) {
      if (i == exceptIndex) continue;
      final rule = rules[i];
      if (rule.managerKey == key && rule.disposition == disposition) {
        return true;
      }
    }
    return false;
  }

  AutoRatingConfig upsertRule(AutoRatingRule rule, {int? replaceIndex}) {
    final next = List<AutoRatingRule>.of(rules);
    if (replaceIndex != null &&
        replaceIndex >= 0 &&
        replaceIndex < next.length) {
      next[replaceIndex] = rule;
      return copyWith(rules: next);
    }
    if (!rule.isAllManagers) {
      final allIndex = next.indexWhere((item) => item.isAllManagers);
      if (allIndex >= 0) {
        next.insert(allIndex, rule);
        return copyWith(rules: next);
      }
    }
    next.add(rule);
    return copyWith(rules: next);
  }

  /// 규칙을 위(-1)·아래(+1)로 한 칸 옮긴다.
  AutoRatingConfig moveRule(int index, int delta) {
    final target = index + delta;
    if (index < 0 ||
        index >= rules.length ||
        target < 0 ||
        target >= rules.length) {
      return this;
    }
    final next = List<AutoRatingRule>.of(rules);
    final rule = next.removeAt(index);
    next.insert(target, rule);
    return copyWith(rules: next);
  }

  AutoRatingConfig removeRuleAt(int index) {
    if (index < 0 || index >= rules.length) return this;
    final next = List<AutoRatingRule>.of(rules)..removeAt(index);
    return copyWith(rules: next);
  }

  /// 목록 위에서 아래 순서로 검사해 처음 일치하는 규칙 하나를 쓴다.
  AutoRatingRule? ruleFor(Report report, AutoRatingDisposition disposition) {
    for (final rule in rules) {
      if (rule.disposition == disposition && rule.matchesManager(report)) {
        return rule;
      }
    }
    return null;
  }

  /// 매칭되는 규칙의 별점. 매칭이 없으면 null.
  int? matchScore(Report report) {
    final disposition = AutoRatingDisposition.classify(report);
    if (disposition == null) return null;
    return ruleFor(report, disposition)?.clampedScore;
  }

  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    'rules': rules.map((rule) => rule.toJson()).toList(growable: false),
  };

  static AutoRatingConfig fromJson(Map<String, dynamic> json) {
    final rawRules = json['rules'];
    final rules = <AutoRatingRule>[];
    if (rawRules is List) {
      for (final item in rawRules) {
        if (item is! Map) continue;
        final rule = AutoRatingRule.fromJson(Map<String, dynamic>.from(item));
        if (rule != null) rules.add(rule);
      }
    }
    return AutoRatingConfig(
      enabled: json['enabled'] == true,
      rules: List<AutoRatingRule>.unmodifiable(rules),
    );
  }

  static AutoRatingConfig fromJsonString(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const AutoRatingConfig();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {
      // 저장된 값이 깨졌으면 기본값(꺼짐)으로 시작한다.
    }
    return const AutoRatingConfig();
  }

  static Future<AutoRatingConfig> load() async {
    final prefs = await SharedPreferences.getInstance();
    return fromJsonString(prefs.getString(AppPrefsKeys.autoRatingConfig));
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(AppPrefsKeys.autoRatingConfig, jsonEncode(toJson()));
  }
}
