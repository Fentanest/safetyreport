# M1f 실제 채널 결합 시험

`integration_test/m1f_channel_app.dart`는 시험 전용 APK entrypoint다. 실제
`CampaignControlClient → MethodChannel → CampaignLedger/Worker → WorkManager`를
사용한다. invoker 기록기는 실제 호출에 그대로 위임하며 native 결과를 주입하지 않는다.
외부 HTTP/계정은 사용하지 않고, 앱 전용 SQLite에 합성 행 하나만 쓴다.
공통 AuthCommitFence의 실제 인증 producer 결합을 검증하는 시험은 아니다.

```sh
python3 tool/m1f_channel_join.py --serial emulator-5582
```

host는 emulator serial만 허용한다. 별도 application ID
`com.fentanest.mysafetyreport.m1fjoinprobe`로 debug APK를 빌드·설치·초기화한다.
기존 앱/실기기에는 적용하지 않는다. `/tmp/sol-m1f-join-real`에 결과를 보존한다.
SDK는 `tool/flutter-version`에 맞는 3.47.5, JBR/Android SDK 로컬 환경을 사용한다.

순서는 다음과 같다.

1. 제품 bootstrap runner의 native capability 아래 DB incarnation 생성/확인.
2. 제품 ControlExecutor와 실제 SQLite commit. 응답 Future만 보류한 동안
   stop/drain은 Timeout, 실제 Future 반납 뒤 Drained임을 확인.
3. Ready ticket을 실제 WorkManager에 KEEP로 적용하고 별도 headless engine의
   제품 `dispatchCampaignWake`와 Native finish를 실행.
4. 명시 DB reset 뒤 같은 Dart client가 새 driver의 올바른 DB UUID를 전달하는지 대조.
5. 고정 At ticket과 InUse permit을 남기고 HOME 뒤 이 패키지의 검증된 PID만
   SIGKILL한다. Android force-stop은 OS job을 막으므로 재시작 주입에 쓰지 않는다.
6. cold bootstrap-only와 같은 UUID의 retry/business engine을 관찰한다. 새 process
   epoch·기존 ledger/DB UUID·업무 SQL 보존 및 old permit/participant 정리를 확인한다.
7. native 원장과 WorkManager DB의 read-only 복사본을 독립 대조한다. 고정 WorkSpec의
   SUCCEEDED(state=2)와 retry attempt, 서로 다른 engine/same process를 확인한다.

2026-11-03 고정 결합: Dart `0190e29b` + native `91abf503`, merge `fab68e92`.
앱 단언은 **6 통과/1 실패**였다. 실패는 DB reset 뒤 Dart client의 `_boundDb`가
이전 UUID를 `beginWrite`에 전달해 Native Stale를 받는 계약 불일치다. native의
현재 bound 비교는 맞다. 제품 코드는 고치지 않았으며 원 Dart 담당자에게 인계했다.

실제 PID는 7836→8419, cold ticket UUID는 동일했고 WorkManager state=2,
run_attempt_count=2였다. bootstrap ready→business ready 관측 간격은 약 54.04초로,
OS backoff와 engine 초기화/스케줄링을 모두 포함한다. 이를 순수 backoff/성능 보장으로
해석하지 않는다. native P3-A의 현재-process replay 상한 위험은 기록만 했고 완화하지 않았다.

## R8 결합 수열

Dart `379ec376`(기준 `494d8abc`)와 승인 native r3 `91abf503`을 merge commit으로
결합한다. `CampaignSliceWiring`의 scheduling flag와 별개인 제품 등록도 실행한다.
fixture의 driver는 이제 제품 `ControlExecutor`로 입장하고 실제 work phase를 닫은 뒤
proof로 최종 계획을 보낸다. Worker도 제품 typed dispatch와 `sendWorkerFinish`를 쓴다.

추가 수열:

- session 없는 최초 bootstrap I/O를 보류한 동안 같은 engine의 Worker 관찰에는
  completion proof가 없고, native는 계속 Recovering이다.
- A의 완료 proof로 B의 3개 finish encoder를 호출하면 채널 전송 0이다.
  B의 자기 proof도 work Future가 살아 있는 동안 발급되지 않는다.
- 기본 off인 scheduling flag에서도 productBootstrap이 등록된다. bound store open을
  보류하면 Running driver/unit이 drain을 막으며 실제 완료 뒤에만 Drained다.
- 제품 설치→실제 AuthCommitFence SQL을 보류→원 enter 요청 재관찰→동일 owner 유지→
  SQL commit→원 owner의 native Close 정확히 1회를 단언한다. 합성 로컬 authority만 사용한다.
- 실제 native가 돌려준 enterUnit 응답의 replayed 타입을 fault injector로 훼손한다.
  제품은 ProtocolUnknown으로 거절하고 body를 실행하지 않는다. native가 이 malformed 값을
  생산한다는 시험이 아니며, 해당 참가자는 의도한 PID 종료에서 수거됨을 별도로 확인한다.
- Worker finish의 첫 전송은 native 호출 전에 Unavailable을 주입한다. 기존 session이
  FinishPending을 보유하고 새 dispatcher를 차단한 뒤 같은 proof/payload로 실제 채널에 재전송한다.
- cold wake의 최초 bootstrap I/O를 한 번 실패시킨다. r3의 StorageWait 정리 이후 같은 UUID로
  bootstrap 성공, 다시 같은 UUID의 business engine으로 진행한다. 실제 WorkSpec 성공과
  최소 3회 시도, 세 engine의 다른 ID/같은 새 processEpoch를 독립 확인한다.
  business engine 관찰 전에는 foreground를 다시 열지 않는다. 추가된 실패 bootstrap의
  30초/60초 WM backoff와 세 engine 시작을 포함해 host 대기 상한은 240초다.
  업무 timeout·native backoff·기존 시험 단언은 바꾸지 않는다.

`tool/m1f_r8_evidence.py --evidence <결과 디렉터리>`는 저장된 trace와 read-only WorkManager
DB를 별도로 대조한다. host 실행도 이 판정기를 호출한다. 임의 sleep으로 완료를 간주하지 않는다.
R8 이전 첫 결합 결과와 이번 실행의 수치는 구분하며, 세부 고정 SHA·로그·실행 결과는 담당자
`status/sol-m1c.md`의 최신 절에 보고한다.

2026-11-03 R8 실행 결과: 실제 채널 **10/10**, JVM **94/94**(기존 3,100 slice 장기 수열 포함),
Dart 집중·catchup/v3 회귀 **546/546**, Dart와 join 전체 analyze 문제 없음.
최종 cold 실행 증거는 `/tmp/sol-m1f-r8-join-cold-final`이며 foreground 재개 전
bootstrap 실패→bootstrap 성공→business의 서로 다른 세 engine을 관찰했다.
WorkSpec은 동일 UUID, state=2, run_attempt_count=3이다. JVM AuthFence fixture의
Java 8 API/child classpath 수정은 제품 코드·native ABI·기존 단언을 바꾸지 않는다.

검수자 원본 R8 boundary는 8/8 통과했다. 원본 Auth probe는 고정 FakeNative의
`beginBootstrap → Recovering/grant:true` 때문에 엄격 r3 판정에서 설치가 거절되어
미통과다. 원본을 수정하거나 제품에 호환 우회를 넣지 않았다. 같은 SQL/owner/Close
단언을 r3 fixture로 실행한 시험과 실제 채널 제품 Auth 수열은 통과했다.
이 차이는 `docs/architecture/m1f-ownership-implementation.md`에도 기록했다.

## M1f × 승인 M2 최종 scope 결합

M2 `3ca844e2`를 M1f에 병합하고, Running driver 아래에서 유닛의 요청 scope로
capture한 ticket을 gate/body 이전에 고정한다. M2는 fingerprint/dataset/local/
connection/epoch/grant 여섯 키이며, 실행과 최종 due는 같은 ticket 객체를 쓴다.
M2 G4의 정확한 scope 비교와 원 ticket으로 하는 schema/lease 검증을 유지한다.

실제 채널 fixture에 두 수열을 더했다.

- 승인 M2 엔진·실제 SQLite·실제 native permit으로 slice가 ran에 도달한다.
  여섯 키 capture 1회, body/due의 같은 객체, schema/lease의 모든 checker에 원 ticket,
  건강한 lease 즉시 해제, 실제 beginWrite 호출을 단언한다.
- pin 뒤 local scope를 바꾸면 G4가 stale_auth로 거절한다. 원 scope/capture 1회를
  유지하고 checker·쓰기 permit은 0이다.

M2 소비 포트에는 승인 M2의 SQL 시험 fixture(`TestAuthFence`)를 쓴다. native는 실제
MethodChannel이고, 공통 AuthCommitFence 제품 어댑터 경로는 기존 별도 수열도 함께 실행한다.
이 M2 수열은 후속 wake를 NoWake로 격리하고, 실제 ticket warm/cold wake는 기존 수열로 확인한다.
공통 서비스의 M2 제품 포트가 새로 구현됐다는 보고는 아니다.

2026-11-03 통합 수정 실행: 기존 실패 11건을 재현한 뒤 원래 세 slice 파일 **55/55**,
새 scope 수열 포함 결합 slice **58/58**, auth/campaign/catchup(control 포함) 집중
**537/537**, M2 원본 cleanup·SQL 오류 반례 **3/3**, 실제 채널 **12/12** 통과.
Dart와 join analyze 문제 없음, debug APK 빌드 성공. 증거는
`/tmp/sol-m1f-m2-join-real`, 담당 status는 `Astra M1f 구현 재대조 요청(통합 수정)` 절이다.
