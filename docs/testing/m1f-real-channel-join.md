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
