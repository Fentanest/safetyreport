# M1f 실제 채널 결합 시험 (typed v2)

`integration_test/m1f_channel_app.dart`는 시험 전용 APK entrypoint다. 실제
`CampaignControlClient → MethodChannel(campaign_control_v2) → CampaignLedger`와
실제 SQLite를 사용한다. invoker 기록기는 실제 호출에 그대로 위임하며 native
결과를 주입·위조하지 않는다. 외부 HTTP/계정은 사용하지 않고, 앱 전용 SQLite에
합성 행만 쓴다(`_prepareAuthRows`는 앱 DB 시험 데이터이며 native 상태가 아니다.
native 상태는 실제 bootstrap 호출로만 생긴다). 옛 수단(슬라이스 실행기·
planner/plan·campaign wake·v1 FakeNative)은 제품에서 제거됐으므로 이 프로그램에서
다루지 않는다. 원문은 `integration_test/m1f_channel_app.dart.reference`에 보존했다.

```sh
python3 tool/m1f_channel_join.py --serial emulator-5582
```

host는 emulator serial만 허용한다. 별도 application ID
`com.fentanest.mysafetyreport.m1fjoinprobe`로 debug APK를 빌드·설치·초기화한다.
기존 앱/실기기에는 적용하지 않는다. 결과는 `--output`(기본 `/tmp/m1f-join-real`)에
보존한다. SDK는 `tool/flutter-version`에 맞는 3.47.5, JBR/Android SDK 로컬 환경을
사용한다. 케이스가 16개(before 13 + after 3)에 못 미치면 도구가 실패한다.

순서는 다음과 같다(before 13).

1. typed bootstrap runner가 실제 native capability 아래 DB incarnation을 확인하고
   Ready에 도달한다. store open은 정확히 1회, transport 잔류 0.
2. auth 준비·업무 단위(`M1fAuthBusinessUnits` + `AuthCommitFence`)가 실제
   permit으로 SQL 1행을 쓰고 실제 end로 닫는다. 원 ticket이 DB에 묶여 있고,
   `beginWrite`·`enterWrite`·`actualTxnEnd`가 같은 원 intent nonce로 1회씩만
   실행됐음을 단언한다.
3. 미선택(공유 거부)·바뀐 DB UUID에서는 body 0행, 새 permit 0, native 호출 0,
   store open 0임을 단언한다.
4. 실제 end 응답을 받은 뒤 전달만 잃게 한다. 같은 원 intent nonce·consumer로
   재시도해 확정하고, body는 총 1회·SQL은 총 1행임을 단언한다. 케이스 끝에는
   lane이 비어 있음을 단언한다.
5. 실제 응답의 형태를 깨뜨린 경우 `ProtocolUnknown`으로 거절하고 body 0행임을
   단언한다. 거절 뒤 같은 lane에서 정상 쓰기가 진행됨을 단언한다(수리된 lane
   규칙). 훼손은 실응답 수신 뒤 전달본에만 가한다(위조 아님 — T10 선례와 같은
   수단이며 native가 실제로 보낼 수 없는 형태라 대안이 없다).
6. 알 수 없는 부모 handle의 typed intent는 거절되고, 원 소비자가 취소해 lane이
   풀린 뒤 다음 driver가 진행됨을 단언한다(수리된 lane 규칙).
7. protection barrier를 잡고 live에서는 drain되지 않음을 확인한 뒤, 실제 쓰기 후
   종료·해제하면 drain됨을 단언한다.
8. 폐지 task(`community-campaign-wake` 등)는 native 호출 0·store open 0·예약 0으로
   끝나고, 쓰지 않은 worker 정리·관찰자 finish는 완료 증명을 만들지 않음을
   단언한다.
9. 제품 설치 등록이 기본으로 있고, 실제 store open보다 먼저 제품 추적이
   일어남을 단언한다. 설치 뒤에도 같은 binding·Ready를 유지한다.
10. DB UUID가 바뀌면 `AuthDbObservedMismatch`로 검증하지 않고 관찰 intent 1개를
    낸 뒤, 복원하면 다음 쓰기가 진행됨을 단언한다.
11. 재시작 뒤 거절 확인할 driver handle을 확보해 둔다(정상 종료됨).
12. worker owned 완료: 실제 ready 관찰 → used scope 확인 → 실제 업무 뒤
    `sendWorkerFinish`로 `sent`. 응답 유실 1회는 같은 packet으로 재전송되고,
    늦은 재전송은 새 호출 없이 끝나며, 교체된 session은 observer로 끝난다.
    관련 store가 닫히고 engine이 봉인됨을 단언한다. 이 케이스가 마지막이다.
13. 재시작 경계 상태(state.json)를 남기고, 이 패키지의 검증된 PID만 SIGKILL한다.
    Android force-stop은 OS job을 막으므로 쓰지 않는다.

after 3.

14. 재시작 뒤 같은 ledger epoch·같은 bound DB·바뀐 process epoch·같은 SQL 행 수를
    단언한다.
15. 이전 epoch의 driver handle 재사용은 `Foreign`/`Stale`로 거절되고 lane에
    잔류가 없음을 단언한다.
16. 재시작 뒤 bootstrap을 다시 검증한다(새 binding 없음).

이전 수열에서 빠진 것(폐지 — 같은 이름으로 되살리지 않는다):

- Ready/warm/cold campaign ticket wake와 WorkManager WorkSpec 단언. campaign
  예약·실행 자체가 제품에서 제거됐다(`isRetiredCommunityWork`).
- native 원장 DB 파일 직접 복사·대조. 무결성 경계이므로 판독은 실제 API 응답으로만
  한다. 그 대조가 지키던 "Dart가 본 결과 = native 저장 상태"는 status 3종 +
  관찰 intent + 거절·재진입 거절 단언으로 이었다. permits 수(`lastRecovery`)는
  optlink-4 observation 응답에서 제거돼 단언하지 않는다.
- `m1f_r8_evidence.py` 호출. R8 수열은 제품 요구가 아니다.
- planner/plan(`acquirePlanner`·`finishDriverWithPlan` 등). 계약에서 폐지된 요구다.
- `db_replaced` 바깥의 별도 stale scope 거절: G4 stale_auth 요구는 DB-identity
  fence(`db_replaced`)로 이었다. native scope 거절 단언은 없다.

## 에뮬레이터 실행 (총괄이 통합 뒤 수행 — 이번 작업 NOT_RUN)

이 도구는 emulator serial만 허용한다. 실기기에서는 실행하지 않는다.

```sh
python3 tool/m1f_channel_join.py --serial emulator-XXXX --output /tmp/m1f-join-real
```

기대 출력: `{"passed": 16, "failed": 0, ...}`, `summary.json`의 cases 16개 전부
`passed: true`, `continuity` 4개 전부 true. `before.json` 13개, `after.json` 3개.
`trace.jsonl`에 `restart-ready`·`malformed-rejected`·`invalid-rejected`가 있다.
실패 시 `last-report.json`·`trace.jsonl`·`logcat.txt`를 보고한다.

## 에뮬레이터에서 확인해야 닫히는 항목

실행은 총괄이 통합 뒤에 한다. 아래가 모두 값으로 확인돼야 한다.

1. 16/16 통과와 continuity 4개 true — 특히 케이스 4·5·6·10·12의 순서 의존.
2. 케이스 5 직후 native `status`/lane snapshot의 work lane head 상태(P2-3 실측).
3. 케이스 4에서 던져진 오류의 실제 타입, `retryPendingCleanups` 한 번 뒤
   `pendingCleanups` 0 여부.
4. 케이스 12 worker 양성: ready 응답의 session 종류, `hasControlScope` true,
   `sent` + finish 2회(유실 1회 재전송) + 동일 packet, 관련 store close,
   engine 봉인. 관측값이 이 문서와 다르면 문서를 고친다.
5. SIGKILL 뒤 재시작에서 케이스 15의 실제 거절 코드(`Foreign`/`Stale` 중 어느 것).
6. 케이스 6의 실제 거절 코드, 케이스 10의 관찰 intent 응답 코드.
