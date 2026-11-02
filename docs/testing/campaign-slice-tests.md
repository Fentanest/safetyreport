# Campaign 100건 slice 기능 시험

`campaign_lane_test.dart`의 P2-D 두 시험은 100건의 최초 전송 후
`maxRequests=4`인 재개를 세 번 실행한다. 완료/미완료 receipt가 재개 예산을
독점하지 않고 manifest/commit까지 진행하는지 확인한다. 성능 한도 시험은 아니다.

## 비용 계측 (2026-11-02, 공유 VM)

첫 시험의 전체 실행(준비·100건·재개·정리)을 sqflite SQL log와
`strace -f --seccomp-bpf -c -e trace=fsync,fdatasync,pwrite64,nanosleep,clock_nanosleep`
으로 계측했다. 계측 로그 때문에 30초를 초과하므로 **계측 실행만** CLI
`--timeout 2m`을 사용했다. 이 결과를 기본 timeout 통과로 집계하지 않는다.

- SELECT 25,960회, BEGIN/COMMIT 각각 2,485회, INSERT 1,617회,
  DELETE 204회, UPDATE 16회, CREATE IF NOT EXISTS 1,700회였다.
- context 조회 5,776회, meta 조회 5,779회, run 조회 2,812회,
  upload lease 조회 2,476회가 포함된다. 전송/저장 경계에서 실행의 유효성을
  재확인하는 실제 fence와 state 작업을 그대로 수행한다.
- fsync 677회는 합계 0.207초, pwrite64 9,721회는 0.089초였다.
  계측 대상 sleep syscall은 없었고 해당 제품 경로에 명시적 sleep도 없다.
  따라서 이 실행의 50초를 fsync 지연으로 설명할 수 없다. SQL 왕복,
  state 직렬화/검증과 fence의 누적 비용 및 공유 VM 스케줄링 비용이 남는다.
  함수별 CPU 비중까지 분리한 계측은 아니다.

이 두 시험만 `databaseFactoryFfiNoIsolate`를 사용해 SQL별 isolate 메시지
왕복을 제거한다. 실제 임시 파일 SQLite, WAL, synchronous=FULL, foreign keys와
트랜잭션은 그대로다. 같은 계측의 SQL 종류별 횟수와 fsync 677회가 모두
유지됐고 실행 표시는 50초→42초였다. 비계측 비교는 기존 base 29초/22초,
변경 후 22초/16초였다. 공유 호스트의 소수 표본이므로 고정 개선율은 보장하지 않는다.

그래도 수만 번의 실제 SQL과 안전 경계를 제거할 수 없으므로 두 기능 시험에만
명시적 `Timeout(Duration(minutes: 2))`을 둔다. 정상 18~29초 및 계측 42~50초에
스케줄링 여유를 준다. 항목 수 100, HTTP/receipt 개수, 재개 예산 4, 재개 세 번,
원 canonical 유지와 최종 commit 단언은 모두 유지한다. 다른 시험의 timeout,
성능 단언, CI 단계와 제품 DB 설정은 바꾸지 않는다. 이 브랜치의 CI 실행 결과로
해석하지 않는다.
