# M1f native 계약 r3 (2026-11-03)

**계약 변경 r1 — Astra 사전 대조 `reviews/m1f-native-contract-check.md` P2-A/P3-B 반영(2026-11-02).** `recordUnitOutcome`은 원 자식의 **실제 End 완료 뒤** driver가 호출하는 좁은 종료 결과 기록 경로다. 원 child handle이 Ended(actual_end)이고 원 engine/process/DB/unit 및 현재 Running parent driver와 일치해야 한다. driver handle로 대신 기록할 수 없다. 새 body/업무 쓰기 grant는 없다. 정상 code에 Held·Released·InProgress를 추가했다. §5의 파일 유실 통지는 observedDbUuid=null로 명시하며 원 handle의 종료 상태·현재 binding을 검사한다.

**공통 인증 세대 대조(2026-11-03): r2 ABI 변경 없음.** `reports/auth-fence-astra.md` SHA-256 `2d1fc60cf4828f2e58aa2d5071a47ab73364fd625059f74fc4fc6500927064a6` 일치를 확인했다. 그 §5.3/§7은 native r1 ABI 유지를 명시한다. native permit은 실제 업무 tx를 **시도할 실행권**이며 인증 승인이나 auth_generation 정본/거울이 아니다. native 원장·메서드 인자에 auth_generation/owner 로그인 세대 복제·맞춤 호출을 추가하지 않는다. Dart 공통 withAuthWrite가 permit begin/enter를 SQL tx 밖에서 수행하고, 같은 community executor 안의 requireAuthInTx/validLocal이 non-null AuthTicket의 dbUuid·authGeneration·ownerId·loginInstance·ScopeFence 및 기존 CAS를 검사한다. SQL tx 안 MethodChannel/secure session/HTTP await는 0이다. auth 거절/rollback 후에도 actualTxnEnd/End는 원 native handle/permit identity로 실제 Future 종료 뒤 수행하며 옛 auth ticket 무효를 이유로 막지 않는다. 종료 제어는 업무 쓰기 권한을 되살리지 않는다. AuthCommitFence 공통 서비스 소유자는 sol-m3a, branch `feat/2.7.0-authfence`(base `f934ccc6`)다. M1f Dart write executor가 이 API와 native permit 수명을 연결한다. 실제 session-writer latch와 auth authority/전환 producer를 native counter로 대체하지 않는다.


작업: `safetyreport-m1f-native` / `feat/2.7.0-m1f-native`, base `1399c42b1da192dd4c5be237ca03daf742aa3a8d`. 설계 정본 `reports/m1f-core-astra.md` SHA-256 `9489797241b0f67a445969095c911d428f6ee3af88e60c6cfa68be6e7dc39879`. M1c 지적은 이 구현보다 우선 처리한다. native만 구현하며 Dart 소비/업무 DB incarnation·withWrite 배선은 sonnet-m2 소유다. push/PR 금지.

채널: **`com.fentanest.mysafetyreport/campaign_control_v1`**, StandardMethodCodec. GeneratedPluginRegistrant가 붙이는 모든 engine에 같은 native singleton을 연결한다. engineId는 native가 engine attach마다 발급하며 호출자가 바꿀 수 없다. detach는 revoke만 하며 End/permit Close/lock release가 아니다.

공통: Map 인자, `protocol:1`. 변경 호출에는 재사용하지 않는 UUID `requestId`. `status/processIncarnation/beginBootstrap` 외에는 `ledgerEpoch,processEpoch`를 요구한다. 새 업무 허가는 `dbUuid`도 현재 bound 값과 비교한다. handle/permit/barrier는 opaque String ID이며 원 engine/process/DB에 결합한다. barrier 조작은 `barrierId,ownerId,generation`도 전달한다. seq는 signed 64-bit 양수이며 ticket은 `{ledgerEpoch,seq}` 전체로 사용한다. `processIncarnation`은 processEpoch와 **동일한 프로세스 단일 값**이다.

응답: Map `{code:String,grant:bool,...}`. `grant:true`만 최초 body/transaction 실행권이다. 같은 requestId 재호출은 `replayed:true,grant:false`와 저장 결과/현재 상태를 반환하며 실행권을 재발급하지 않는다. 다른 메서드/인자로 requestId 재사용은 Invalid. 정상 대기/거절은 code로 반환한다: `Ready,Recovering,Reserved,Running,Granted,InUse,Closed,Ended,Fenced,Revoking,Held,Released,InProgress,Stopped,Busy,AlreadyEntered,Coalesced,Drained,DrainedFenced,Timeout,NotHeld,Lost,RetryPlan,Published,Applied,ScheduleWait,Suspended,RejectedObsolete,AlreadyClaimed,AlreadyFinished`. PlatformException 코드는 **`Invalid,Unsupported,UnsupportedProcess,Unavailable,Fault,StorageWait,Stale,Foreign,InvalidTransition,CapacityWait`**. **grant:false는 실패 뜻이 아니다.** Held/Released/InProgress/Reserved/Granted/Published/Closed 등은 정상 제어 결과이며, 실행 시작 여부만 해당 enter/first grant로 판단한다. 알 수 없는 호출/공개 `wakeIssue/wakeSubmit/wakeAck`는 Unsupported이며 변화 0. Fault는 같은 process에서 재초기화하지 않는다.

| 메서드 | 추가 인자 / 결과 |
|---|---|
| `processIncarnation`, `status` | 인자 protocol만. health/ledgerEpoch/processEpoch/processIncarnation/engineId/boundDbUuid/resetState/needsEvaluation/pendingEffects/barrier 관찰. Unknown은 empty가 아님. |
| `beginBootstrap` | requestId → capability, grant. Recovering의 한 engine만 UUID 생성/조회 가능. |
| `bootstrapDbVerified` | capability, dbUuid, requestId → Ready. bootstrap의 실제 DB Future/자원이 끝난 뒤에만 호출. reset 중이면 저장된 resetTargetUuid만 수용. |
| `bootstrapActualEnd` | capability, requestId (+ 원 ledgerEpoch/processEpoch) → `Ended`. **foreground auth 설치**가 자기 bootstrap I/O를 DB 검증 없이 끝냈을 때, 원 capability의 종료를 native에 알린다. 소유자는 capability·requestId·원 epoch를 최초 Granted 때 bootstrap 기록에 고정하고, 응답 유실/미확인이면 **같은 requestId·같은 인자·원 identity로 재전송**한다(새 값으로 바꾸지 않는다). reply `Ended`의 의미는 "이 capability는 이제 없다": 그 engine의 현재 같은 capability만 지우고(Recovering일 때만), 다른 engine/다른 capability/Ready에서는 아무것도 바꾸지 않은 채 같은 `Ended`로 확인한다(동시에 capability는 하나뿐). 바인딩·UUID 생성/재바인딩 없음. epoch 불일치는 Stale(원 identity 재작성 금지). 확인 전에는 Dart 쪽 bootstrap 소유 기록이 CleanupPending으로 남아 새 bootstrap I/O·admission을 막고, 인증 설치 입구의 `retryPendingCleanups`가 재전송한다. Worker의 bootstrap 전용 채널 종료(engine 수명 종료)는 별개 경로다. |
| `enterOrCoalesceDriver` | dbUuid, requestId → Reserved driver `handle` 또는 Coalesced. `enterUnit` 전 body 금지. |
| `reserveUnit` | dbUuid, parentHandle, unit (`U-M2/U-N/U-R/U-C.recv/U-C.local/U-G`), covered:bool, requestId → Reserved handle. |
| `enterUnit`, `heartbeat`, `revoke`, `end` | handle, requestId. End는 실제 자원/child 종료 뒤 호출하며 open permit/child가 있으면 Busy. heartbeat는 종료 증거 아님. uncovered Running의 revoke는 행을 Running으로 유지하고 heartbeat의 Revoking/cancelRequested=true로 취소를 통지하며 실제 End 전 drain은 Timeout이다. |
| `beginWrite` | handle,dbUuid,requestId → Granted permitId. |
| `enterWrite`, `abandonWrite`, `actualTxnEnd` | permitId,requestId. enterWrite grant 뒤 실제 tx 시작. actualTxnEnd는 실제 tx Future 종료 뒤에만. |
| `acquireStop` | ownerId,ttlMs(1,000~300,000),requestId → barrierId/generation/deadlineElapsedMs. |
| `renewStop`, `releaseStop`, `drain` | barrierId,ownerId,generation,requestId; renew는 ttlMs도 필요. drain은 **단일 관찰**이며 Dart가 deadline까지 재호출. Drained는 파괴 권한 아님. |
| `beginProtected` | barrier identity,dbUuid,kind (`community_prepare/personal_destructive/db_reset`),requestId → Granted permitId. |
| `enterProtected`, `closeProtected` | permitId,requestId. 실제 외부 로컬 단위가 끝나야 Close. |
| `dbResetBegin` | permitId,newDbUuid,requestId → InProgress. InUse db_reset permit 필요, target UUID 먼저 기록. |
| `dbResetComplete` | permitId,newDbUuid,requestId → bound 변경. 아직 보호 permit/barrier 유지, 실제 작업 종료 후 Close/Release. |
| `dbResetObserved` | handle,observedDbUuid(UUID 또는 null=파일 유실/UUID 불명),requestId. 현재 Running handle의 원 binding만 자동 내부 stop/revoke/reset 대기로 보낸다. terminal/old handle은 현재 driver·binding을 바꾸지 않는다. 자동 rebind 금지. |
| `requestEvaluation` | dbUuid,eventId,requestId → evaluationReqSeq/evaluationDueMs. 같은 event는 due 이동 0. |
| `recordUnitOutcome` | handle(**원 Ended child**, End reason=actual_end),workIdentity,outcomeId,outcome (`Progress/Yield/NoProgress/WaitExternal/Blocked`),nowMs,requestId → 원 child unit의 noProgressCount/retryAtMs. 같은 engine/process/current DB 및 현재 Running parent driver에 결합한다. Reserved/Running/Revoking/Fenced·driver 대체·옛 DB/parent 결과는 거절하며 실제 결과 ID별 1회만 갱신. |
| `unitRetry` | dbUuid,unit,workIdentity → 고정 noProgressCount/retryAtMs 조회. 조회·재시작은 시각을 이동하지 않음. |
| `acquirePlanner` | handle,requestId → plannerHandle(같은 handle),sampleRevision. |
| `releasePlanner` | handle,requestId. handle identity CAS. |
| `publishPlan` | handle,dbUuid,semantic (`Ready/At/None`),absDueMs(At만),sampleNowMs,constraints `{batteryNotLow:bool}`,requestId → intentId, ticket/고정 requestUuid/uniqueName/absDueMs. seq+intent+delivery를 단일 tx로 기록. |
| `finishDriverWithPlan` | publishPlan 인자 + sampleRevision + resourcesEnded:true → 계획+driver/delivery 종료/슬롯 해제 단일 tx. revision 변경 시 RetryPlan. |
| `finishDriverWithoutPlan` | handle,resourcesEnded:true,outcome (`stopped/failed/yield`),requestId → 종료+재평가 의무. |
| `repairPendingDeliveries` | requestId,limit(1~20) → bounded OS 관찰/KEEP 적용. WM await 동안 native mutex/SQLite tx 없음. |

r1 소비 순서: `withUnit 반환/실제 자원 종료→native.end(child)→recordUnitOutcome(child)→unitRetry(dbUuid,원 unit,같은 workIdentity)→유닛 입구/최종 계획`이다. 결과 반환 유실은 같은 outcomeId·내용을 재생하며 시각/카운터를 다시 올리지 않는다. Progress/Yield는 count를 초기화하고, WaitExternal/Blocked는 새 retry를 만들지 않으며 이미 고정된 하한을 줄이지 않는다. 옛 DB/parent의 결과를 새 binding에 이월하지 않는다.

`publishPlan`은 종료를 뜻하지 않는 primitive다. **실제 slice 최종 종료는 finishDriverWithPlan 한 호출**이며 publish→repair→나중 end로 분리하지 않는다. RetryPlan 뒤 새 관찰은 새 requestId의 acquirePlanner로 sampleRevision을 갱신한다. 최대 3회 소진은 finishDriverWithoutPlan(yield)로 고정 재평가 의무를 남긴다. drain polling의 새 관찰도 매번 새 requestId이며, 같은 ID는 과거 관찰의 재생일 뿐 현재 Drained 증명이 아니다. beginProtected는 항상 현재 상태를 다시 검사한다.

campaign wake 전용 Worker는 ticket별 `ccw:<epoch32>:<seqHex>`, task=`community-campaign-wake`, 고정 WorkRequest UUID, KEEP만 쓴다. inputData: `task,ledgerEpoch,seq,intentId,requestUuid`. native claim은 engine 생성 **전**에 한다. `community_work.ready` 응답은 기존 task/run_id에 `campaignControl:{ledgerEpoch,processEpoch,processIncarnation,engineId,handle,dbUuid,ticket}`를 추가한다. ready 수신은 Reserved 관찰이며 Dart가 위 채널 `enterUnit`의 최초 grant를 받아야 업무 DB를 연다. bootstrap 필요 시 `campaignBootstrap:true`만 주는 전용 bootstrap engine을 허용하며 body 권한은 없다. bootstrap-only는 Ready 확인 뒤 finish로 종료한다. 같은 engine의 두 번째 ready는 필요하지 않다. Worker retry는 동일 ticket/UUID/절대 due를 유지하고, 다음 업무 engine은 새 claim/Reserved/enterUnit을 거친다.

Worker의 onStopped/외부 timeout은 revoke만 하며 실행 중 engine 파괴·permit 회수·Ended 추정 없음. `community_work.finish`는 resourcesEnded=true일 때만 native 종료를 확인하고 engine을 정리한다. Dart는 먼저 child/permit/읽기/HTTP를 실제로 join하고 finishDriverWithPlan 또는 finishDriverWithoutPlan을 수행한다. 옛 token/legacy campaign 예약은 engine body 없이 재평가만 요청한다. 다른 legacy/status/upload의 WM policy는 바꾸지 않는다.

명세 문서는 커밋에 `docs/architecture/m1f-native-channel.md`로 함께 둔다. v7 게이트 통과(`reviews/design-m1f-v7.md`, P 0)를 확인했다. §6.1 native unit_retry 접근 메서드 두 개를 구현 전 계약 표에 명시했다. 구현/시험 결과는 이후 새 보고 절에 추가하며 이 계약을 조용히 바꾸지 않는다.


## Native 저장·실행 경계

- 구현은 `packages/community_attestation/android/.../CampaignControl.kt`의 application-process singleton이다. engine별 channel만 분리한다. 파일 잠금은 프로세스 수명 전체 보유하며 detach/stop/reset에서 닫거나 지우지 않는다. 다른 Android process는 원장/WorkManager/업무 DB 접근 전에 거절한다. API 28 미만은 지정한 Application.getProcessName 검사를 사용할 수 없어 M1f 참여를 UnsupportedProcess로 보수 거절한다. process 추정 fallback은 없다.
- `noBackupFilesDir/campaign_control_v1.db`의 control/barrier/participant/permit/intent/delivery/operation_receipt/unit_retry/evaluation_event 테이블은 native 전용이다. 각 행은 ID primary key와 제한된 JSON metadata를 저장한다. 행당 16 KiB, 테이블당 20,000행에서 새 기록을 CapacityWait로 거절하며 기존 의무를 삭제하지 않는다. 원문/서명/토큰을 넣지 않는다. community DB의 거울이나 두 DB 원자 commit은 없다.
- 모든 전이는 짧은 SQLite transaction 안에서 적용한다. seq·완전 intent·Pending·request receipt 저장이 함께 성공해야 반환한다. I/O/commit 불명·lock/DB 파일 유실은 같은 singleton의 sticky Fault다. owner lock을 가진 새 프로세스 bootstrap만 이전 참가자/permit/Claimed를 종료 처리하고 DB UUID 검증을 기다린다. 이전 과정의 Pending/Applying 절대 목표와 UUID는 보존한다.
- `CampaignDeliveryAdapter`는 각 ticket에 single-flight를 둔다. WorkManager 조회/완료 대기 중 원장 monitor/transaction을 보유하지 않는다. WorkInfo에 input이 없으므로 고정 WorkManager 2.11.2의 WorkSpec을 읽기 전용으로 대조하며 Room runtime 2.7.0을 명시한다. 이 제한된 internal API 사용은 라이브러리 갱신 때 다시 확인한다. 조회 오류는 확실한 없음이 아니며 고정 retry gate만 기록한다.
- `CampaignBodyLifetime`을 실제 Worker와 JVM 시험이 함께 쓴다. onStopped/8분 budget은 revoke만 하고, InUse/child/engine을 회수하지 않는다. Worker를 singleton에 유지해 실제 종료 전 engine을 잃지 않는다. 실제 resource 종료 후 native End 확인과 channel 응답을 거쳐 engine을 한 번만 정리한다.

본 native 변경만으로 Dart의 business transaction·ScopeFence/lease/attempt CAS 배선이 끝난 것은 아니다. sonnet-m2가 driver/withUnit/withWrite/bootstrap/owner due 및 #23 소비를 연결한다. native JVM 시험과 Android 빌드는 실제 기기·OS process 재시작·Flutter JNI end-to-end 검수의 대체가 아니다.


## 계약 r3 수정 근거

`reviews/mobile-m1f-native-c70178f1.md` P2-1은 native 오류다. core의 bootstrap-only 순서와 Dart의 단일 ready/finish를 유지한다. Ready에서 종료 응답 뒤 engine 정리/Worker retry, Ready 전에는 StorageWait다. 실제 종료 미확인 bootstrap I/O는 timer만으로 해제하지 않는다.

P3-1: 여섯 유닛은 Running driver의 child이며 parentHandle은 non-null UUID 필수다. null parent를 허용하는 Dart 소비 타입을 정렬한다. root driver는 전용 입장 API만 쓴다. P3-2: 한 barrier의 보호 permit(Granted/InUse)은 최대 한 개다. 다른 request/kind는 Busy이며 Close/미진입 만료 뒤 다음 보호 단위를 허용한다.

P2-2: 이전 process의 실제 종료 증거로 participant/permit/barrier/operation_receipt/evaluation_event를 정리한다. 현재 intent와 live delivery/미종료 참가·permit, 고정 nonzero retry는 삭제하지 않는다. terminal delivery/obsolete intent 및 Progress의 0/NoRetry 행만 안전 조건 아래 정리한다. 같은 process의 정확한 임의 UUID replay history는 함부로 지우지 않으며 명시 용량에서 새 입장은 CapacityWait다. 기존 종료 제어는 계속 가능하고, 새 프로세스 정리 후에는 입장이 회복된다. 무제한 같은-process history 보존을 보장하지 않는다. auth authority/generation의 정본은 여전히 공통 서비스이며 native mirror가 아니다.


r3 용량 경계: 같은 process의 정확한 UUID replay history가 20,000행에 이르면 새 입장/permit/게시를 CapacityWait로 거절한다. 기록을 잊고 같은 UUID에 새 실행권을 주지 않는다. 기존 actualTxnEnd/End/revoke/Close/Release와 이미 시작한 reset/bootstrap의 완료는 자원 상태로 idempotent 정착하며 새 cache row를 요구하지 않는다. final plan을 새로 기록할 공간이 없으면 driver를 종료하고 재평가 의무를 남긴 ScheduleWait(capacityWait=true,ended=true)이며 Published가 아니다. capacityWait 상태는 무제한 같은-process 진행을 뜻하지 않는다. 실제 process 재시작은 old replay/종료 의무를 안전하게 정리해 입장을 회복한다. 현재 intent·live ticket/미종료 의무·고정 nonzero retry는 용량 때문에 삭제하지 않는다.
