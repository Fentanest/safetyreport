// M2 설계 §S 78수열 중 나머지: curated 18 추가(총 30) + seeded 18 추가(총 48), 확장 알파벳.
import 'package:flutter_test/flutter_test.dart';

import 'catchup_sequence_test.dart' show opsExt, runSeq;

const base = 0x4d324341;

void main() {
  test('curated 추가 18 (설계 §P·§Q·§R·§J 단언을 수열로)', () async {
    final curated = <List<String>>[
      // §P rollover / 접수 / 같은 호출 X4 0
      ['run', 'freezeCommit', 'epochChange', 'run', 'reopen', 'run'],
      ['run', 'epochChange', 'run', 'epochChange', 'run'],
      ['run', 'takeover', 'takeover', 'run', 'lateWrite'],
      ['run', 'freezeCommit', 'takeover', 'run', 'rawReplace', 'run'],
      // §J legacy / overlay / 순서
      ['takeover', 'run', 'takeover', 'run', 'run'],
      ['run', 'takeover', 'noDirective', 'run'],
      // §L demand / ReRev
      ['run', 'freezeCommit', 'rawDelete', 'run', 'clockAdvance', 'run'],
      ['run', 'freezeCommit', 'floorAdvance', 'floorAdvance', 'run', 'clockAdvance', 'run'],
      ['run', 'freezeCommit', 'rawReplace', 'run', 'freezeCommit', 'rawReplace', 'clockAdvance', 'run'],
      ['journalAdd', 'journalAdd', 'run', 'freezeCommit', 'journalAdd', 'run', 'clockAdvance', 'run'],
      // §M rate limit 반복 후 자동 재개
      ['run', 'freezeCommit', 'rawReplace', 'run', 'freezeCommit', 'rawReplace', 'run', 'clockAdvance', 'run'],
      // §O 삭제/다른 계정/동시/lease
      ['journalDeleted', 'run', 'freezeCommit', 'run'],
      ['run', 'accountSwitch', 'run', 'accountSwitch'],
      ['concurrentRun', 'reopen', 'concurrentRun'],
      ['run', 'leaseSteal', 'run'],
      // 복합: crash + 늦은 쓰기 + 세대 상승
      ['run', 'freezeCommit', 'crash', 'takeover', 'crash', 'run', 'lateWrite'],
      ['run', 'freezeCommit', 'certify', 'generationUp', 'run', 'freezeCommit', 'rawReplace', 'run'],
      ['protocolFlip', 'noDirective', 'run', 'protocolFlip', 'takeover', 'run'],
    ];
    expect(curated.length, 18);
    for (var i = 0; i < curated.length; i++) {
      await runSeq(base + 2000 + i, fixed: curated[i], alphabet: opsExt);
    }
  }, timeout: const Timeout(Duration(minutes: 8)));

  test('seeded 추가 18 (인덱스 30..47, 확장 알파벳 길이 14)', () async {
    for (var i = 30; i < 48; i++) {
      await runSeq(base + i, alphabet: opsExt, length: 14);
    }
  }, timeout: const Timeout(Duration(minutes: 8)));
}
