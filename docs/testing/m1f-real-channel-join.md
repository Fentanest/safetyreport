# M1f 실제 채널 결합 시험 (typed v2)

`integration_test/m1f_channel_app.dart`는 시험 전용 APK entrypoint다. 실제
`CampaignControlClient → MethodChannel(campaign_control_v2) → CampaignLedger`와
실제 SQLite를 사용한다. invoker 기록기는 실제 호출에 그대로 위임하며 native
결과를 주입·위조하지 않는다. 외부 HTTP/계정은 사용하지 않고, 앱 전용 SQLite에
합성 행만 쓴다. 옛 수단(슬라이스 실행기·planner/plan·campaign wake·v1 FakeNative)은
제품에서 제거됐으므로 이 프로그램에서 다루지 않는다. 원문은
`integration_test/m1f_channel_app.dart.reference`에 보존했다.

```sh
python3 tool/m1f_channel_join.py --serial emulator-5582
```

host는 emulator serial만 허용한다. 별도 application ID
`com.fentanest.mysafetyreport.m1fjoinprobe`로 debug APK를 빌드·설치·초기화한다.
기존 앱/실기기에는 적용하지 않는다. 결과는 `--output`(기본 `/tmp/m1f-join-real`)에
보존한다. SDK는 `tool/flutter-version`에 맞는 3.47.5, JBR/Android SDK 로컬 환경을
사용한다.

순서는 다음과 같다.

1. typed bootstrap runner가 실제 native capability 아래 DB incarnation을 확인하고
   Ready에 도달한다. store open은 정확히 1회, transport 잔류 0.
2. auth 준비·업무 단위(`M1fAuthBusinessUnits` + `AuthCommitFence`)가 실제
   permit으로 SQL 1행을 쓰고 실제 end로 닫는다. 원 ticket이 DB에 묶여 있음을
   단언한다.
3. 미선택(공유 거부)·바뀐 DB UUID에서는 body 0행, 새 permit 0, native 호출 0임을
   단언한다.
4. 실제 end 응답을 받은 뒤 전달만 잃게 한다. 같은 원 intent nonce·consumer로
   재시도해 확정하고, body는 총 1회·SQL은 총 1행임을 단언한다.
5. 실제 응답의 형태를 깨뜨린 경우 `ProtocolUnknown`으로 거절하고 body 0행임을
   단언한다.
6. protection barrier를 잡고 live에서는 drain되지 않음을 확인한 뒤, 실제 쓰기 후
   종료·해제하면 drain됨을 단언한다.
7. 폐지 task(`community-campaign-wake` 등)는 native 호출 0으로 끝나고, 쓰지 않은
   worker 정리·관찰자 finish는 완료 증명을 만들지 않음을 단언한다.
8. 제품 설치 등록이 기본으로 있고, 설치 뒤에도 같은 binding·Ready를 유지한다.
9. 고정 At ticket 대신 재시작 경계 상태(state.json)를 남기고, 이 패키지의 검증된
   PID만 SIGKILL한다. Android force-stop은 OS job을 막으므로 쓰지 않는다.
10. 재시작 뒤 같은 ledger epoch·같은 bound DB·바뀐 process epoch·같은 SQL 행 수를
    단언하고, bootstrap을 다시 검증한다(새 binding 없음).

이전 수열에서 빠진 것(폐지 — 같은 이름으로 되살리지 않는다):

- Ready/warm/cold campaign ticket wake와 WorkManager WorkSpec 단언. campaign
  예약·실행 자체가 제품에서 제거됐다(`isRetiredCommunityWork`).
- native 원장 DB 파일 직접 복사·대조. 무결성 경계이므로 판독은 실제 API 응답으로만
  한다.
- `m1f_r8_evidence.py` 호출. R8 수열은 제품 요구가 아니다.
- planner/plan(`acquirePlanner`·`finishDriverWithPlan` 등). 계약에서 폐지된 요구다.

## 실기기 실행 (총괄이 통합 뒤 수행 — 이번 작업 NOT_RUN)

```sh
python3 tool/m1f_channel_join.py --serial emulator-XXXX --output /tmp/m1f-join-real
```

기대 출력: `{"passed": 11, "failed": 0, ...}`, `summary.json`의 cases 11개 전부
`passed: true`, `continuity` 4개 전부 true. `before.json` 9개, `after.json` 2개.
`trace.jsonl`에 `restart-ready`와 `malformed-rejected`가 있다.
실패 시 `last-report.json`·`trace.jsonl`·`logcat.txt`를 보고한다.
