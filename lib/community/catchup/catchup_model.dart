// M2 재동의(ConsentCatchup) v3 branch: 값 모델 (Job 읽기 · Pass · binding · 설정).
//
// 설계: .team/status/sonnet-m2.md (v4→v1). Job 값은 어떤 경우에도 다시 쓰지
// 않는다(legacy 바이트 보존). 변경 가능한 상태는 Pass(`ccpass:`)와 Job
// overlay(`ccjobx:`)에만 있다.
library;

export '../auth/authorized_sql.dart' show WriteRunner;

import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import '../campaign/campaign_coordinator.dart' show CampaignStatusInput;
import '../campaign/run_key.dart';

/// 프로토콜 선택 결과 (M1b/M1f가 공급). 기본 해석기는 v2(Legacy)다.
enum CatchupProtocol { v2, v3, undetermined }

enum CatchupOutcome {
  ignore,
  skip,
  wait,
  legacy,
  superseded,
  done,
  hold,
  quarantine,
  yielded,
  progressed,
}

/// 한 번의 `runCampaign` 호출 결과. [trace]는 진입한 게이트·스테이지 이름이다.
class CatchupResult {
  CatchupResult(
    this.outcome,
    this.reason,
    this.trace, {
    this.nextEligibleAt,
    this.detail,
  });

  /// 저장 실패 진단(원문·토큰 없음). 시험이 주입 지점 도달 여부를 구분하는 데 쓴다.
  final String? detail;
  final CatchupOutcome outcome;
  final String reason;
  final List<String> trace;
  final DateTime? nextEligibleAt;
  @override
  String toString() => '$outcome($reason) trace=$trace';
}

/// M1f가 공급하는 campaign 지시(D).
class CatchupDirective {
  const CatchupDirective({
    required this.key,
    required this.status,
    this.advertisement,
    this.isStaging = false,
  });
  final CampaignRunKey key;
  final CampaignStatusInput status;
  final Map<String, Object?>? advertisement;
  final bool isStaging;
}

/// 운영 설정(주입 가능). 기본값은 D53 Q-A3: 최소 간격 10분, run당 16회.
class CatchupTuning {
  const CatchupTuning({
    this.minGap = const Duration(minutes: 10),
    this.maxRollsPerRun = 16,
    this.maxBatches = 5,
    this.budget = const Duration(seconds: 20),
    this.batchSize = 200,
    this.leaseTtl = const Duration(minutes: 2),
  });
  final Duration minGap;
  final int maxRollsPerRun;
  final int maxBatches;
  final Duration budget;
  final int batchSize;
  final Duration leaseTtl;
}

/// 전체 binding (owner·fp·dataset·local·connection·epoch·grant).
class CatchupBinding {
  const CatchupBinding({
    required this.ownerId,
    required this.fingerprint,
    required this.dataset,
    required this.local,
    required this.connection,
    required this.epoch,
    required this.grant,
  });

  final String ownerId;
  final String fingerprint;
  final String dataset;
  final String local;
  final String connection;
  final int epoch;
  final String grant;

  Map<String, Object?> toJson() => {
    'owner_id': ownerId,
    'fp': fingerprint,
    'dataset': dataset,
    'local': local,
    'connection': connection,
    'epoch': epoch,
    'grant': grant,
  };

  static CatchupBinding? fromJson(Object? json) {
    if (json is! Map) return null;
    final epoch = json['epoch'];
    if (json['owner_id'] is! String ||
        json['fp'] is! String ||
        json['dataset'] is! String ||
        json['local'] is! String ||
        json['connection'] is! String ||
        epoch is! int ||
        json['grant'] is! String) {
      return null;
    }
    return CatchupBinding(
      ownerId: json['owner_id'] as String,
      fingerprint: json['fp'] as String,
      dataset: json['dataset'] as String,
      local: json['local'] as String,
      connection: json['connection'] as String,
      epoch: epoch,
      grant: json['grant'] as String,
    );
  }

  /// Pass의 결정적 기반 id (순번 `#k` 제외) — 앞 32자.
  String get base => sha256
      .convert(
        utf8.encode(
          [
            ownerId,
            fingerprint,
            dataset,
            local,
            connection,
            '$epoch',
            grant,
          ].join('␟'),
        ),
      )
      .toString()
      .substring(0, 32);

  /// campaign attempt가 저장하는 binding (sender의 `observeSignal`과 같은 모양).
  Map<String, Object?> get campaignBinding => {
    'connection_id': connection,
    'consent_grant_id': grant,
    'writer_epoch': epoch,
    'contributor_fingerprint': fingerprint,
  };
}

bool sameCampaignBinding(Map<String, Object?> a, Map<String, Object?> b) {
  const keys = [
    'connection_id',
    'consent_grant_id',
    'writer_epoch',
    'contributor_fingerprint',
  ];
  if (a.isEmpty || b.isEmpty) return false;
  return keys.every((k) => a[k] != null && '${a[k]}' == '${b[k]}');
}

class PassPhases {
  static const rebinding = 'rebinding';
  static const rebound = 'rebound';
  static const handed = 'handed';
  static const done = 'done';
  static const superseded = 'superseded';
  static const terminal = {done, superseded};
}

/// binding별 이관 실행. 변경은 항상 `ver` CAS로만 한다.
class CatchupPass {
  CatchupPass({
    required this.id,
    required this.ver,
    required this.binding,
    required this.job,
    required this.phase,
    required this.cursor,
    required this.count,
    required this.rebindDone,
    required this.createdAt,
    this.run,
    this.attemptSeq,
    this.handoff,
  });

  final String id; // "<base>#<k>"
  final int ver;
  final CatchupBinding binding;
  final String job;
  final String phase;
  final String cursor;
  final int count;
  final bool rebindDone;
  final String createdAt;
  final CampaignRunKey? run;
  final int? attemptSeq;
  final String? handoff;

  bool get terminal => PassPhases.terminal.contains(phase);

  CatchupPass copyWith({
    int? ver,
    String? phase,
    String? cursor,
    int? count,
    bool? rebindDone,
    CampaignRunKey? run,
    int? attemptSeq,
    String? handoff,
  }) => CatchupPass(
    id: id,
    ver: ver ?? this.ver,
    binding: binding,
    job: job,
    phase: phase ?? this.phase,
    cursor: cursor ?? this.cursor,
    count: count ?? this.count,
    rebindDone: rebindDone ?? this.rebindDone,
    createdAt: createdAt,
    run: run ?? this.run,
    attemptSeq: attemptSeq ?? this.attemptSeq,
    handoff: handoff ?? this.handoff,
  );

  String encode() {
    final text = jsonEncode({
      'v': 3,
      'ver': ver,
      'binding': binding.toJson(),
      'job': job,
      'phase': phase,
      'cursor': cursor,
      'count': count,
      'rebind_done': rebindDone,
      'created_at': createdAt,
      if (run != null)
        'run': {
          'a': run!.accountId,
          'd': run!.datasetKey,
          'l': run!.localDatasetId,
          'g': run!.generation,
        },
      'attempt_seq': ?attemptSeq,
      'handoff': ?handoff,
    });
    if (utf8.encode(text).length > 4096) {
      throw StateError('pass_too_large');
    }
    return text;
  }

  /// null = decode 실패 또는 미지원 버전([unsupported]로 구분).
  static CatchupPass? decode(
    String id,
    String text, {
    void Function()? onUnsupported,
  }) {
    try {
      final map = jsonDecode(text);
      if (map is! Map) return null;
      if (map['v'] != 3) {
        onUnsupported?.call();
        return null;
      }
      final binding = CatchupBinding.fromJson(map['binding']);
      if (binding == null ||
          map['ver'] is! int ||
          map['job'] is! String ||
          map['phase'] is! String ||
          map['created_at'] is! String) {
        return null;
      }
      CampaignRunKey? run;
      final runMap = map['run'];
      if (runMap is Map) {
        run = CampaignRunKey(
          accountId: runMap['a'] as String,
          datasetKey: runMap['d'] as String,
          localDatasetId: runMap['l'] as String,
          generation: runMap['g'] as int,
        );
      }
      return CatchupPass(
        id: id,
        ver: map['ver'] as int,
        binding: binding,
        job: map['job'] as String,
        phase: map['phase'] as String,
        cursor: (map['cursor'] as String?) ?? '',
        count: (map['count'] as int?) ?? 0,
        rebindDone: map['rebind_done'] == true,
        createdAt: map['created_at'] as String,
        run: run,
        attemptSeq: map['attempt_seq'] as int?,
        handoff: map['handoff'] as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

enum JobKind { corrupt, unsupported, legacyPending, legacyCompleted, v3 }

/// 저장 Job 값의 읽기 전용 해석. 값은 다시 쓰지 않는다.
class JobView {
  JobView(this.kind, this.raw, this.map);
  final JobKind kind;
  final String raw;
  final Map<String, Object?> map;

  bool get lineageChanged => map['lineage_changed'] == true;

  /// 비교용 시각 (v3/legacy pending의 scheduled_at, 없으면 completed_at).
  DateTime? get at {
    final text = (map['scheduled_at'] ?? map['completed_at']);
    return text is String ? DateTime.tryParse(text) : null;
  }

  static JobView parse(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return JobView(JobKind.corrupt, raw, const {});
      final map = decoded.cast<String, Object?>();
      if (map.containsKey('v')) {
        return JobView(
          map['v'] == 3 ? JobKind.v3 : JobKind.unsupported,
          raw,
          map,
        );
      }
      switch (map['phase']) {
        case 'pending':
          return JobView(JobKind.legacyPending, raw, map);
        case 'completed':
          return JobView(JobKind.legacyCompleted, raw, map);
      }
      return JobView(JobKind.corrupt, raw, map);
    } catch (_) {
      return JobView(JobKind.corrupt, raw, const {});
    }
  }
}

String shortHash(String text) =>
    sha256.convert(utf8.encode(text)).toString().substring(0, 32);

/// M1f permit 경로: 모든 업무 DB 쓰기를 `withWrite`로 감싸는 실행기. 거절되면 [WriteDenied].

class WriteDenied implements Exception {
  const WriteDenied(this.reason);
  final String reason;
  @override
  String toString() => 'WriteDenied($reason)';
}

/// 실행 identity(native bound DB)와 실제 DB incarnation이 다르다: [observed]가 null이면 UUID 소실.
/// slice가 DbResetObserved로 native에 알려야 하는 사건이다(단순 write_denied와 구분).
class DbIdentityDenied extends WriteDenied {
  const DbIdentityDenied(this.observed) : super('db_mismatch');
  final String? observed;
}
