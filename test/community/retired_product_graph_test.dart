// OPTLINK-CONTROL-CLEANUP: 없앤 캠페인·재조회 검사 제품 파일 56개가 돌아오지 않았는지,
// 남은 production 코드가 그것들을 import·등록·MethodChannel·Worker dispatch으로
// 참조하지 않는지 단언한다. 다른 갈래 소유 파일의 미정리 참조는 아래 알려진 경계와
// 정확히 일치할 때만 허용하고, 목록에 없는 새 참조가 생기면 실패한다.
// 경계를 정리한 갈래는 이 파일의 허용 목록도 함께 고친다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 설계 부록 A "지움 55" + Astra 확인 §1 정정(slice_units 전부 제거) = 56개.
/// lib/ 상대 경로.
const List<String> retiredProductFiles = <String>[
  'community/campaign/campaign_codec.dart',
  'community/campaign/campaign_coordinator.dart',
  'community/campaign/campaign_raw_inputs.dart',
  'community/campaign/campaign_run_adapter.dart',
  'community/campaign/campaign_sender.dart',
  'community/campaign/campaign_store.dart',
  'community/campaign/control/control_plan.dart',
  'community/campaign/manifest.dart',
  'community/campaign/reconcile.dart',
  'community/campaign/reconcile_attempt_view.dart',
  'community/campaign/reconcile_cert.dart',
  'community/campaign/reconcile_client.dart',
  'community/campaign/reconcile_constants.dart',
  'community/campaign/reconcile_decide.dart',
  'community/campaign/reconcile_due.dart',
  'community/campaign/reconcile_fence.dart',
  'community/campaign/reconcile_finalize.dart',
  'community/campaign/reconcile_gc.dart',
  'community/campaign/reconcile_gc_decode.dart',
  'community/campaign/reconcile_gc_proof.dart',
  'community/campaign/reconcile_gc_receipts.dart',
  'community/campaign/reconcile_gc_rules.dart',
  'community/campaign/reconcile_gc_schema.dart',
  'community/campaign/reconcile_lane.dart',
  'community/campaign/reconcile_model.dart',
  'community/campaign/reconcile_rec_store.dart',
  'community/campaign/reconcile_request.dart',
  'community/campaign/reconcile_resolution.dart',
  'community/campaign/reconcile_scope_fence.dart',
  'community/campaign/reconcile_sender.dart',
  'community/campaign/reconcile_transport.dart',
  'community/campaign/reconcile_write.dart',
  'community/campaign/run_key.dart',
  'community/campaign/slice/campaign_activation.dart',
  'community/campaign/slice/campaign_lifecycle.dart',
  'community/campaign/slice/product_slice_units.dart',
  'community/campaign/slice/slice_auth_services.dart',
  'community/campaign/slice/slice_unit_registry.dart',
  'community/campaign/slice/slice_units.dart',
  'community/campaign/slice/unit_scope_fence.dart',
  'community/challenge/challenge_coordinator.dart',
  'community/challenge/challenge_disposition.dart',
  'community/challenge/challenge_entry_fence.dart',
  'community/challenge/challenge_gate.dart',
  'community/challenge/challenge_gc_gate.dart',
  'community/challenge/challenge_http.dart',
  'community/challenge/challenge_join.dart',
  'community/challenge/challenge_models.dart',
  'community/challenge/challenge_recovery.dart',
  'community/challenge/challenge_store.dart',
  'community/challenge/challenge_sweep_state.dart',
  'community/challenge/challenge_worker.dart',
  'community/challenge/raw_identifier_extractor.dart',
  'community/catchup/campaign_board_builder.dart',
  'community/catchup/catchup_model.dart',
  'community/catchup/catchup_v3.dart',
];

/// 알려진 경계: 다른 갈래가 아직 정리하지 못한 import 참조. lib/ 상대 경로 →
/// 참조하는 삭제 파일 집합. 정확히 일치해야 한다.
const Map<String, Set<String>> knownImportBoundary = <String, Set<String>>{
  'community/campaign/control/control_ledger.dart': {
    'community/campaign/control/control_plan.dart',
  },
  'community/campaign/slice/auth_product_adapters.dart': {
    'community/campaign/slice/campaign_activation.dart',
    'community/campaign/slice/product_slice_units.dart',
  },
  'community/campaign/slice/slice_runner.dart': {
    'community/campaign/control/control_plan.dart',
    'community/campaign/slice/slice_auth_services.dart',
  },
  'community/campaign/slice/slice_wiring.dart': {
    'community/campaign/slice/campaign_activation.dart',
    'community/campaign/slice/product_slice_units.dart',
    'community/campaign/slice/slice_auth_services.dart',
    'community/campaign/slice/slice_unit_registry.dart',
    'community/campaign/slice/slice_units.dart',
  },
  'community/consent_catchup.dart': {
    'community/catchup/campaign_board_builder.dart',
    'community/catchup/catchup_model.dart',
    'community/catchup/catchup_v3.dart',
  },
  'community/v3/app_runtime.dart': {
    'community/campaign/campaign_run_adapter.dart',
    'community/campaign/run_key.dart',
    'community/challenge/challenge_join.dart',
    'community/challenge/challenge_store.dart',
  },
  'community/v3/upload.dart': {
    'community/challenge/challenge_join.dart',
  },
};

/// 알려진 경계: 제품 worker/task/평가 등록 이름이 그대로 남은 곳. lib/ 상대 경로 →
/// 들어 있는 등록 문자열별 발생 횟수. 정확히 일치해야 한다 — 허용 파일 안에서
/// 지워진 기능의 호출이 새로 추가되는 것도 잡는다.
/// (tombstone 목록인 retired_community_work.dart의 옛 task 이름은 의도된 것이다.)
/// `.reference` 파일은 test/ 아래에 있어 이 시험의 검사 대상(lib/만)이 아니다.
const List<String> retiredDispatchMarkers = <String>[
  'community-campaign-wake',
  'campaign-control-recovery-v2',
  'campaign-control-drain-v2',
  'ccw:',
  'dispatchCampaignWake',
  'requestEvaluation',
];

const Map<String, Map<String, int>> knownDispatchBoundary =
    <String, Map<String, int>>{
      'community/diagnostics/runtime_diagnostics.dart': {'requestEvaluation': 1},
      'community/campaign/slice/slice_wiring.dart': {'requestEvaluation': 1},
      'community/campaign/control/control_channel.dart': {'requestEvaluation': 1},
      'community/campaign/control/control_evaluation.dart': {
        'requestEvaluation': 1,
      },
      'community/campaign/control/control_ledger.dart': {
        'ccw:': 1,
        'requestEvaluation': 2,
      },
      'community/campaign/control/control_v2_schema.g.dart': {
        'requestEvaluation': 1,
      },
      'community/v3/app_runtime.dart': {'requestEvaluation': 1},
      'services/background_login_check.dart': {
        'community-campaign-wake': 1,
        'dispatchCampaignWake': 1,
      },
      'services/retired_community_work.dart': {
        'campaign-control-drain-v2': 1,
        'campaign-control-recovery-v2': 1,
        'community-campaign-wake': 1,
      },
    };

String _resolve(String base, String uri) {
  if (uri.startsWith('package:safetyreport/')) {
    return uri.substring('package:safetyreport/'.length);
  }
  if (uri.startsWith('dart:')) return '';
  final List<String> parts = base.split('/')..removeLast();
  for (final seg in uri.split('/')) {
    if (seg == '.') continue;
    if (seg == '..') {
      if (parts.isNotEmpty) parts.removeLast();
    } else {
      parts.add(seg);
    }
  }
  return parts.join('/');
}

final RegExp _directive = RegExp(
  r"""(?:import|export)\s+["']([^"']+)["']""",
);
final Set<String> _retired = retiredProductFiles.toSet();

void main() {
  Map<String, Set<String>> scanImports(Directory lib) {
    final Map<String, Set<String>> out = <String, Set<String>>{};
    for (final e in lib.listSync(recursive: true)) {
      if (e is! File || !e.path.endsWith('.dart')) continue;
      final rel = e.path.substring(lib.path.length + 1);
      final src = e.readAsStringSync();
      final refs = <String>{};
      for (final m in _directive.allMatches(src)) {
        final r = _resolve(rel, m.group(1)!);
        if (_retired.contains(r)) refs.add(r);
      }
      if (refs.isNotEmpty) out[rel] = refs;
    }
    return out;
  }

  int countOccurrences(String src, String marker) {
    var count = 0, index = 0;
    while (true) {
      index = src.indexOf(marker, index);
      if (index < 0) return count;
      count++;
      index += marker.length;
    }
  }

  Map<String, Map<String, int>> scanDispatch(Directory lib) {
    final Map<String, Map<String, int>> out = <String, Map<String, int>>{};
    for (final e in lib.listSync(recursive: true)) {
      if (e is! File || !e.path.endsWith('.dart')) continue;
      final rel = e.path.substring(lib.path.length + 1);
      final src = e.readAsStringSync();
      final hits = <String, int>{
        for (final marker in retiredDispatchMarkers)
          if (src.contains(marker)) marker: countOccurrences(src, marker),
      };
      if (hits.isNotEmpty) out[rel] = hits;
    }
    return out;
  }

  test('retired 56 files are absent', () {
    final lib = Directory('lib');
    expect(lib.existsSync(), isTrue, reason: 'flutter test는 패키지 루트에서 돈다');
    final missing = <String>[
      for (final f in retiredProductFiles)
        if (File('${lib.path}/$f').existsSync()) f,
    ];
    expect(missing, isEmpty, reason: '되살아난 제품 파일: $missing');
  });

  test('no production import of retired modules beyond the known boundary', () {
    final actual = scanImports(Directory('lib'));
    expect(
      actual.keys.toSet(),
      knownImportBoundary.keys.toSet(),
      reason:
          '경계 밖 새 참조 또는 정리된 경계: 실제=$actual, 허용=$knownImportBoundary. '
          '정리한 갈래는 이 시험의 허용 목록을 함께 고친다.',
    );
    for (final file in knownImportBoundary.keys) {
      expect(
        actual[file],
        knownImportBoundary[file],
        reason: '$file 의 참조 집합이 바뀌었다: 실제=${actual[file]}',
      );
    }
  });

  test('no production worker/dispatch registration beyond the known boundary',
      () {
    final actual = scanDispatch(Directory('lib'));
    expect(
      actual.keys.toSet(),
      knownDispatchBoundary.keys.toSet(),
      reason:
          '경계 밖 새 등록 또는 정리된 경계: 실제=$actual. 정리한 갈래는 이 시험의 허용 목록을 함께 고친다.',
    );
    for (final file in knownDispatchBoundary.keys) {
      expect(
        actual[file],
        knownDispatchBoundary[file],
        reason: '$file 의 등록 집합이 바뀌었다: 실제=${actual[file]}',
      );
    }
  });
}
