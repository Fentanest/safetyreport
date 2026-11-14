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
사용한다. 케이스가 17개(before 14 + after 3)에 못 미치면 도구가 실패한다.

## 채널 × engine (이 프로그램이 부르는 모든 채널)

줄 번호는 새 Kotlin `hotfix/2.7.x-ledger-kotlin@2614a7c8` 기준이다(worker 3파일은
`7ab34e01`과 같다).

| 채널 | 부르는 engine | native 처리기 등록 위치 |
|---|---|---|
| `campaign_control_v2` | 앱 화면(MainActivity) engine — 모든 typed 제어 호출. worker engine도 자기 것을 가진다(같은 worker session에 묶임) | `CommunityAttestationPlugin.onAttachedToEngine`이 engine마다 등록하는 `CampaignControlChannel`. worker engine에서는 `completionContext`로 worker session에 묶인다(`CampaignControl.kt:41-45`, `CommunityBackgroundWorker.kt:153-154`) |
| `attestation` (`scheduleWork`·`workStatus`) | 앱 화면 engine — worker 예약 1회, 실행 결과 읽기 | 같은 플러그인 (`CommunityAttestationPlugin.kt:104-105` → `CommunityBackgroundWorker.status`·`schedule`) |
| `community_work` (`ready`·`finish`) | worker가 만든 자기 engine에서만 있다. 앱 화면 engine에는 처리기가 없어 부르면 `MissingPluginException`이다 | `CommunityBackgroundWorker.kt:157` (worker engine 생성 직후 등록, 성공 finish 뒤 `:145`에서 해제) |

따라서 worker 검증은 앱 화면에서 `community_work`를 직접 부르는 형태가 아니라,
실제 WorkManager worker를 예약해 worker engine에서 도는 형태로만 가능하다.

순서는 다음과 같다(before 14).

1. typed bootstrap runner가 실제 native capability 아래 DB incarnation을 확인하고
   Ready에 도달한다. store open은 정확히 1회, transport 잔류 0.
2. auth 준비·업무 단위(`M1fAuthBusinessUnits` + `AuthCommitFence`)가 실제
   permit으로 SQL 1행을 쓰고 실제 end로 닫는다. 원 ticket이 DB에 묶여 있고,
   `beginWrite`·`enterWrite`·`actualTxnEnd`이 같은 원 intent nonce로 1회씩만
   실행됐음을 단언한다.
3. 미선택(공유 거부)·바뀐 DB UUID에서는 body 0행, 새 permit 0, native 호출 0,
   store open 0임을 단언한다.
4. 실제 end 응답을 받은 뒤 전달만 잃게 한다. 같은 원 intent nonce·consumer로
   재시도해 확정하고, body는 총 1회·SQL은 총 1행임을 단언한다. 케이스 끝에는
   lane이 비어 있음을 단언한다.
5. 실제 응답의 형태를 깨뜨린 경우 unit이 시작되지 않고 body 0행임을 단언한다.
   훼손은 1회에만 가하고, 같은 원 nonce의 재진입(resolve→consume)으로 lane
   head를 푼 뒤 같은 lane에서 정상 쓰기가 진행됨을 단언한다.
   (수리된 lane 규칙: 유실·훼손은 원 intent 보존, 해소는 같은 intent 재시도.
   훼손은 실응답 수신 뒤 전달본만 바꾸며 위조가 아니다.)
6. 알 수 없는 부모 handle의 typed intent는 거절되고, 원 소비자가 취소해 lane이
   풀린 뒤 다음 driver가 진행됨을 단언한다.
7. capture 뒤 scope가 바뀌면 tx 안 fence가 `scope_changed`로 거절하고 body
   0행임을 단언한다. native에는 scope 판정이 없다 — 여섯 도메인 관측 wire는
   계약에서 제거됐고(`Removed`), pin 검증은 Dart tx 안 fence가 맡는다.
   permit 수명주기는 정상 완료되고, 다음 쓰기가 진행됨을 단언한다.
8. protection barrier를 잡고 live에서는 drain되지 않음을 확인한 뒤, 실제 쓰기 후
   종료·해제하면 drain됨을 단언한다.
9. 폐지 task(`community-campaign-wake` 등)는 native 호출 0·store open 0·예약 0으로
   끝나고, 쓰지 않은 worker 정리·관찰자 finish는 완료 증명을 만들지 않음을
   단언한다.
10. 제품 설치 등록이 기본으로 있고, 실제 store open보다 제품 추적이
    일어남을 단언한다. 설치 뒤에도 같은 binding·Ready를 유지한다.
11. DB UUID가 바뀌면 `AuthDbObservedMismatch`로 검증하지 않고 관찰 intent 1개를
    낸 뒤, 복원하면 다음 쓰기가 진행됨을 단언한다.
12. 재시작 뒤 거절 확인할 driver handle을 확보해 둔다(정상 종료됨).
13. 실제 one-off worker(`community-status-check-v3`)를 이번 실행 식별자
    `probeRun`과 함께 예약한다. worker engine이 `communityBackgroundMain`을
    실행해 worker 케이스 5개를 **첫 성공 finish 앞에서** 끝내고 기록한다(아래
    「worker 케이스」). foreground는 이 `probeRun`의 기록만 읽어 5/5 통과,
    실행이 1회뿐임, native `workStatus`의 `last_outcome == "executed"`(첫 finish
    시도 뒤에 기록된 값)를 단언한다. 새 Kotlin 병합이 전제다. 옛 native에서는
    ready가 `{task, run_id}`만 돌려줘 `workerReadyReply` 검증
    (`required at $.completionSession`)에서 `worker-fatal`로 떨어진다.
14. 재시작 경계 상태(state.json)를 남기고, 이 패키지의 검증된 PID만 SIGKILL한다.
    SQL 행 수는 이 경계에서 업무 DB를 직접 세어 남긴다(케이스 11과 worker도 같은
    표에 쓰므로, 앞 케이스에서 잰 값은 재시작 뒤 비교 기준이 될 수 없다).
    Android force-stop은 OS job을 막으므로 쓰지 않는다.

after 3.

15. 재시작 뒤 같은 ledger epoch·같은 bound DB·바뀐 process epoch·같은 SQL 행 수를
    단언한다.
16. 이전 epoch의 driver handle 재사용은 `Foreign`/`Stale`로 거절되고 lane에
    잔류가 없음을 단언한다.
17. 재시작 뒤 bootstrap을 다시 검증한다(새 binding 없음).

이전 수열에서 빠진 것(폐지 — 같은 이름으로 되살리지 않는다):

- Ready/warm/cold campaign ticket wake와 WorkManager WorkSpec 단언. campaign
  예약·실행 자체가 제품에서 제거됐다(`isRetiredCommunityWork`).
- native 원장 DB 파일 직접 복사·대조. 무결성 경계이므로 판독은 실제 API 응답으로만
  한다. 그 대조가 지키던 "Dart가 본 결과 = native 저장 상태"는 status 3종 +
  관찰 intent + 거절·재진입 거절 단언으로 이었다. `permits>0`(`lastRecovery`)는
  optlink-4 observation 응답에서 제거돼 단언하지 않는다.
- `m1f_r8_evidence.py` 호출. R8 수열은 제품 요구가 아니다.
- planner/plan(`acquirePlanner`·`finishDriverWithPlan` 등). 계약에서 폐지된 요구다.
- native scope 거절: native에 scope 판정이 없으므로 단언하지 않는다. 여섯 키 값
  자체는 `test/community/auth/authorized_sql_test.dart`의
  `AP05 six-key $key is exact typed and derives from one core snapshot`
  (151–198행, `ProductAuthFence.scopeKeys` 순회)가 같은 값(ticket 동일 객체·
  capture 1회·checker 전원 원 ticket·거절 시 body 0·lease 해제)을 단언한다.

## worker 케이스와 engine 수명

### worker engine 수명 사실표 (새 Kotlin `2614a7c8`)

| 단계 | 사실 (파일:줄) |
|---|---|
| 기동 | WorkManager → `CommunityBackgroundWorker.startWork`(:126). 폐지 task는 engine 없이 끝난다(:129). 아니면 worker session 생성(:133) → record `started`(:149) → main에서 worker session을 문맥으로 engine 생성(:153-154). 플러그인이 같은 session에 붙는다 |
| 처리기 | `community_work` 등록(:157) 뒤 `start()` → `communityBackgroundMain` 실행(:195, `OwnedWorkerEngine.kt:20`) |
| ready | `NativeCompletionSession.ready`(:52-55) — `{task, run_id, completionSession, controlBinding}`. 상태를 바꾸지 않고 여러 번 부를 수 있다 |
| finish 거절 | bool·`resourcesEnded` → `CompletionRequired`(`CommunityBackgroundWorker.kt:176`, `NativeCompletionSession.kt:101`), 다른 session·engine·run → `CompletionMismatch`(:110), root가 붙은 뒤 `unused` → `CompletionMismatch`(:113), owned closure 전 `closed` → `CompletionRequired`(:119). 모두 finish 값을 저장하기 전에 던지고, `reply.error`만 보낸다(`CommunityBackgroundWorker.kt:189-191`). report·destroy가 없어 engine과 처리기가 산다 |
| finish 성공 | serial에서 응답 생성(`NativeCompletionSession.kt:125-129`) → main의 **한 task 안에서** `reply.success` → `report(outcome)`(record + WorkManager 결과) → 처리기 해제 → `engine.destroy()`(`CommunityBackgroundWorker.kt:180-187`, `:143-147`) → 플러그인 detach → `sealDetached` |
| 응답 도달 | 응답은 destroy 앞에 보낸다(`OwnedCommunityWorkerTest`의 `lastReplyPrecededDestroy`). 하지만 Dart가 그 뒤 무엇을 더 실행하거나 파일에 남긴다는 보장은 없다 |
| 8분 상한 | scope가 아직 닫히지 않았으면 `stopAdmission` + `bootstrap_failed`(retry). engine은 파괴하지 않는다(:196-201) |
| onStopped | 이후 report를 막고 `interrupted`를 기록하고 `stopAdmission`한다. engine은 파괴하지 않는다(:213-223) |
| 바깥에서 보는 값 | `last:<task>` = `{run_id, outcome, at_ms}`(:81-85). `workStatus`는 `{last_at_ms, last_outcome, next_at_ms}`만 돌려준다(:86-91, run_id 없음). `executed`는 성공 finish의 report에서만 나온다 |

성공 finish 응답 뒤에 Dart가 반드시 남겨야 할 것은 없다(제어 Dart 담당 확인,
2026-11-15): 실제 정리와 closure는 finish RPC 앞(`worker_finish.dart:146-154`)에서
끝나고, 뒤에는 응답 검증·메모리 `acknowledgeFinish`(`ownership.dart:1084-1085`)·
`sent` 반환뿐이다. `background_login_check.dart:142` 뒤에도 추가 작업이 없다.
완료 근거는 native `report`가 남긴다. 그래서 성공 finish 뒤 Dart 동작을 이
프로그램에서 관찰할 수 없어도 제품의 완료 근거가 빠지지 않는다.

### worker 케이스 (worker engine, 모두 첫 성공 finish 앞)

| # | 케이스 | 단언 |
|---|---|---|
| W1 | `worker ready carries the contract session` | 실제 `ready`가 계약 검증을 통과하고, task·kind·runId가 맞으며 binding이 아직 없다 |
| W2 | `worker bootstrap and write run on the worker root` | 제품과 같은 `runOwnedSource` 안에서 실제 bootstrap과 쓰기를 한다. store open 1회, body 1회, scope binding이 생긴다. 다시 부른 `ready`가 같은 session을 가리키고 binding을 싣는다 |
| W3 | `native refuses non-owned finish packets and keeps the worker engine` | 낡은 bool → `CompletionRequired`, 쓴 뒤 `unused` → `CompletionMismatch`, 다른 session → `CompletionMismatch`, closure 전 `closed` → `CompletionRequired`. 그 뒤에도 `ready`가 같은 session으로 답하고(처리기·engine 생존), encoder 전송은 0이다 |
| W4 | `the sole encoder sends nothing for observers or a foreign session` | `Observed`·`NotAdmitted`·다른 broker의 session → `observer`, finish 호출 0, 원 session은 `active` 그대로 |
| W5 | `owned closure precedes the first finish packet` | 첫 finish packet이 나가기 직전에 기록한다. worker store 전부 닫힘, admission 봉인, `finishInFlight`, outcome `executed`, `resourcesEnded` 없음, `control == closed`, packet이 이 session·engine·run을 가리킴 |

worker는 첫 finish를 보낼 때마다 그 직전에 `worker-finish-attempt`(시도 번호,
첫 packet과 같은지)를 남긴다. native가 오류로 답하면 engine이 살아 있으므로
`worker-finish-error`(코드)도 남긴다. 제품의 재시도(`worker_finish.dart:176-199`)가
실제로 일어나면 이렇게 기록되고, foreground는 모든 시도가 첫 packet과 같은지
단언한다. 재시도를 일부러 일으키지는 않는다(오류를 위조하지 않는다).

### foreground가 이번 실행을 가려내는 방법

`run_id`는 WorkRequest id라서 WorkManager가 같은 요청을 다시 실행하면 같은 값이
나온다(`CommunityBackgroundWorker.kt:133`). 새 실행은 native session·engine이 새로
생기므로(`NativeCompletionSession.kt:9,32`) worker 인스턴스는 ready의
`completionSession.sessionId`·`engineId`로 가린다.

1. 예약 전에 `probeRun`(UUID)을 `m1f-join-worker-request.json`에 쓴다. worker는
   Dart 진입 직후 `worker-entered`를 남기고, ready 뒤 모든 trace에 `probeRun`·
   `runId`·`sessionId`·`engineId`를 넣는다. foreground는 `probeRun`이 같은 기록만
   읽는다.
2. 그 기록에서 `worker-entered`와 `worker-started`가 **각각 정확히 1건**이어야
   한다(집합으로 중복을 지우지 않고 센다). 나머지 기록(첫 finish 시도·오류·
   미확인·fatal)은 모두 그 한 인스턴스의 `sessionId`·`engineId`·`runId`를 가져야
   한다. 같은 요청의 재실행은 두 번째 `worker-entered`로, ready 전에 멈춘
   실행도 같은 방식으로 드러나 실패한다.
3. worker report는 인스턴스마다 다른 파일 `m1f-join-worker-report-<sessionId>.json`에
   쓴다. 이 `probeRun`의 report가 정확히 1개이고, 파일 이름과 내용의
   `sessionId`·`engineId`·`runId`가 2의 인스턴스와 같아야 한다. 재실행이 앞
   실행의 report를 덮어쓸 수 없다.
4. `workStatus`에는 인스턴스 식별자가 없다. `executed`는 Dart가 finish를 보낸
   engine에서만 나오고(native `report`, `CommunityBackgroundWorker.kt:180-184`),
   Dart가 finish를 보내려면 먼저 `worker-entered`를 남겨야 하므로, 아래가 모두
   맞으면 이 `executed`는 2의 인스턴스 것이다: `last_at_ms`가 그 인스턴스의 첫
   `worker-finish-attempt` 시각(`atMs`) 이후이고 예약 시각 이후, 그리고 status를
   기다린 **뒤에** 2·3을 다시 확인해도 같은 인스턴스 하나뿐이다. (이 시험 앱은
   다른 worker를 예약하지 않고, `workStatus`는 diagnostics 기록을 뺀다 —
   `CommunityBackgroundWorker.kt:87`.)
5. finish 재전송은 그 인스턴스 안에서만 인정한다: 시도 번호가 1..n으로 이어지고,
   오류가 1..n-1번 시도에 하나씩 있고, 모든 시도가 첫 packet과 같아야 한다.
6. 대기 상한(worker 기록 6분, status 2분)은 진단용이다. 넘으면 지금까지 본
   기록을 붙여 **실패**한다. 상한으로 통과가 나오지 않는다.
7. 같은 종류의 식별 문제가 있던 재시작 경계 기록도 고쳤다: `restart-ready`는
   dbUuid만으로 찾지 않고, 그 경계에서 만든 `restartMark`(state.json에도 저장)가
   같은 기록이 정확히 1건인지 본다.

### 요구 ③ 항목별 분류

| 항목 | 분류 | 어디서 지켜지는가 |
|---|---|---|
| ready 관찰·bind | 실기기 관찰 | W1 |
| 실제 업무 뒤 finish → native 확인 | 실기기 관찰(native 쪽) | W2·W5 + foreground `workStatus` `executed` |
| 다른 session negative | 실기기 관찰 | W3(native `CompletionMismatch`), W4(encoder `observer`) |
| unused negative | 실기기 관찰 | W3(쓴 뒤 `unused` → `CompletionMismatch`). 쓰지 않은 worker의 `unused` 성공은 host `dart_worker_owned_integration.dart` 'sole encoder completes unused native worker with control DB/get zero' |
| late(완료 뒤 다시 보내기 0호출) | 관찰 불가(성공 finish 뒤 engine 파괴) | host `dart_worker_owned_integration.dart` 같은 시험의 두 번째 `sendWorkerFinish` → `finishes == 1` |
| 낡은 bool finish 거절 | 실기기 관찰 | W3. Kotlin `OwnedCommunityWorkerTest.legacyFinishAndStoppedWorkerNeverDestroyUntilOriginalUnusedCompletionArrives` |
| finish 응답 유실 뒤 같은 packet 재전송 | 관찰 불가. 기기에서 성공 응답이 사라지는 경우는 engine 파괴뿐이고, 그때 Dart isolate도 함께 없어져 다시 보낼 주체가 없다(`CommunityBackgroundWorker.kt:180-187`) | Kotlin `NativeCompletionSessionTest.sameWorkerBindingInReadyAndStatusClosureReplyLossCachesAndFinishRequiresMatchingId`(같은 packet → 같은 응답 재생), host `dart_worker_owned_integration.dart` 'worker finish delivery loss reuses exact completion packet without redispatch or new ready' |
| native 오류 응답 뒤 같은 isolate 재시도(제품 경로) | 일어나면 기록·단언, 일부러 일으키지 않음 | `CompletionPending`(`NativeCompletionSession.kt:126`, serial에 다른 호출이 겹칠 때)을 확실히 일으킬 실제 수단이 없다(시점 경합). Dart 쪽 재시도 고리는 host 유실 시험과 같은 catch 경로라 그 시험이 같은 packet 재전송을 지킨다. native 쪽 "`:125`에서 저장한 뒤 `:126`에서 `CompletionPending` → 같은 packet 재시도 수락"을 값으로 지키는 시험은 찾지 못했다 — 질문으로 올림 |
| 3회 재시도 뒤 회복 | 수리 대기 — 관찰 대상 아님 | `deferFinish`(`ownership.dart:1086-1087`)가 재호출을 예약하지 않는 결함을 제어 Dart 담당이 고친다. 수리가 들어오면 이 자리에 케이스를 더한다 |
| store close·engine 봉인 | 실기기 관찰(close·봉인까지), 파괴는 관찰 불가 | W5(store 닫힘·admission 봉인). engine 파괴와 응답 순서는 Kotlin `OwnedCommunityWorkerTest`(`destroyed == 1`, `lastReplyPrecededDestroy`) |
| 8분 상한·onStopped | 이 프로그램 범위 밖(기기에서 확실히 일으킬 수 없음) | Kotlin `OwnedCommunityWorkerTest.actualEightMinuteDeadlineKeepsOriginalEngineForUnassignedCancelAck`·`actualOnStoppedKeepsOriginalEngineForUnassignedCancelAck` |

### host 실측 재현 (기기 없이, 새 Kotlin을 git object에서 따로 빌드)

```sh
W=/tmp/m1f-worker-host; rm -rf $W; mkdir -p $W/src $W/host
git -C <hotfix worktree> archive <새 Kotlin SHA> | tar -x -C $W/src
cd $W/src && CAMPAIGN_HOST_OUT=$W/host JAVA_HOME=/opt/android-studio/jbr \
  python3 -I test/native/android_campaign_host/build_v2.py
# 1) ready shape + Dart 검증기 + finish 재생: 통합 브랜치 worktree에서
SR_CONTROL_V2_HOST=$W/host/campaign-v2-host \
  ~/development/flutter-3.47.5/bin/flutter test --concurrency=1 \
  test/native/android_campaign_host/dart_worker_owned_integration.dart
# 2) engine 수명(응답 → 해제 → 파괴, 오류 때 생존): 새 Kotlin 사본에서
cd $W/src && ~/development/flutter-3.47.5/bin/flutter pub get
cp ~/development/flutter-3.47.5/bin/cache/artifacts/gradle_wrapper/gradlew android/
mkdir -p android/gradle/wrapper && cp ~/development/flutter-3.47.5/bin/cache/artifacts/gradle_wrapper/gradle/wrapper/gradle-wrapper.jar android/gradle/wrapper/
JAVA_HOME=/opt/android-studio/jbr bash android/gradlew --no-daemon -p android \
  :community_attestation:testDebugUnitTest \
  --tests 'com.fentanest.community_attestation.NativeCompletionSessionTest' \
  --tests 'com.fentanest.community_attestation.OwnedCommunityWorkerTest'
```

기대 출력(2026-11-15, 새 Kotlin `2614a7c8`, host jar sha256 `afa9c1753c758f23…`):
1)은 `All tests passed!`(6개), 2)는 `BUILD SUCCESSFUL`,
`OwnedCommunityWorkerTest` tests=9 failures=0, `NativeCompletionSessionTest`
tests=4 failures=0. 같은 host로 이 프로그램의 worker 순서(W1~W5와 같은 호출을
같은 순서로)를 따로 돌린 결과: 거절 코드 `[CompletionRequired,
CompletionMismatch, CompletionMismatch, CompletionRequired]`, 첫 finish 직전
`{store 닫힘, admission 봉인, finishInFlight, closed, 같은 session}`, finish 1회
`sent`. 이 확인 시험은 /tmp 사본에만 두었다(host는 engine 파괴를 흉내 내지
않으므로 수명은 2)가 지킨다).

## 에뮬레이터 실행 (총괄이 통합 뒤 수행 — 이번 작업 NOT_RUN)

이 도구는 emulator serial만 허용한다. 실기기에서는 실행하지 않는다.

```sh
python3 tool/m1f_channel_join.py --serial emulator-XXXX --output /tmp/m1f-join-real
```

기대 출력: `{"passed": 17, "failed": 0, ...}`, `summary.json`의 cases 17개 전부
`passed: true`, `continuity` 4개 전부 true. `before.json` 14개, `after.json` 3개.
`before.json`의 `workerCases`가 W1~W5 5개 전부 통과, `workerStatus.last_outcome`
이 `executed`다. `trace.jsonl`에 `restart-ready`·`malformed-rejected`·
`invalid-rejected`와 이번 `probeRun`의 `worker-entered`·`worker-started`·
`worker-finish-attempt`가 있고, `worker-reports/`에 이번 인스턴스의 report 1개가 있다. 성공 finish 뒤의 worker 기록은 기대하지 않는다(engine 파괴).
실패 시 `last-report.json`·`trace.jsonl`·`logcat.txt`를 보고한다.
before 대기는 worker 실행을 포함해 최대 900초이다.

## 에뮬레이터에서 확인해야 닫히는 항목

실행은 총괄이 통합 뒤에 한다. **새 Kotlin(`hotfix/2.7.x-ledger-kotlin`, 이 문서
기준 `2614a7c8`) 병합이 먼저다.** 아래가 모두 값으로 확인돼야 한다.

1. 17/17 통과와 continuity 4개 true — 특히 케이스 5·6·7·8·11·13의 순서 의존.
2. 케이스 5의 실제 거절 전달 형태(throw vs skipped grant 값)와 native work lane
   head 해소 시점.
3. 케이스 4에서 던져진 오류의 실제 타입, sweep 1회 뒤 `pendingCleanups` 0 여부.
4. 케이스 6·16의 실제 거절 코드와 `accepted/retryable`(취소 경로 vs 보존 경로).
5. 케이스 11의 관찰 intent 응답 코드.
6. 케이스 13: 두 isolate가 같은 앱 파일 디렉터리를 쓰는지(worker 기록이 trace에
   나타나는지), 이번 `probeRun`의 실행이 1회인지, W1~W5 실값, `workStatus`의
   `executed`와 `last_at_ms`, 재시도가 저절로 일어났다면 그 오류 코드와 같은 packet.
7. SIGKILL 뒤 continuity 4개.
