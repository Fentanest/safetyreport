// M1f 제어 원장 값 타입 (정본: .team/reports/m1f-core-astra.md).
library;

import 'dart:convert';

enum ControlHealth { cold, recovering, ready, fault }

enum BarrierState { held, stale, released }

enum PartState { reserved, running, revoking, fenced, ended }

enum PermitKind {
  businessWrite,
  communityPrepare,
  personalDestructive,
  dbReset,
}

enum PermitState { granted, inUse, closed }

/// 모든 연산의 결과: 상태 문자열 + 작은 데이터. G4 재호출은 저장된 값을 돌려준다.
class Res {
  const Res(this.status, [this.data = const {}]);
  final String status;
  final Map<String, Object?> data;

  bool get ok => const {
    'Ok',
    'Acquired',
    'Granted',
    'FirstExecutionGrant',
    'Drained',
    'DrainedFenced',
    'Applied',
    'Claimed',
  }.contains(status);

  String encode() => jsonEncode({'s': status, 'd': data});

  static Res decode(String text) {
    final m = jsonDecode(text) as Map;
    return Res(m['s'] as String, (m['d'] as Map).cast<String, Object?>());
  }

  Res withReplay() => Res(status, {...data, 'replay': true});

  @override
  String toString() => 'Res($status, $data)';
}

class ControlConfig {
  const ControlConfig({
    this.barrierTtlMs = 60000,
    this.maxSeq = 0x7fffffffffffffff,
    this.maxRows = 100000,
  });
  final int barrierTtlMs;
  final int maxSeq;
  final int maxRows;
}
