# R8 유지 요구의 typed 대응

옛 `test/community/campaign/control/r8_proof_transport_test.dart` 원문은
`test/community/_retained_requirements/r8_proof_transport_test.dart.reference`에 보존한다.
폐지된 planner/v1 encoder·임의 dbA/handle fixture를 stub으로 부활시키지 않는다.

| 원 행 | 현재 public 진입과 값 |
|---|---|
| bootstrap 원 request/actual slot·첫 status 중 완료 금지 | `bootstrapSources`는 기존 원 bootstrap record의 읽기 전용 view다. 첫 status 대기에는 source1/request없음/actual없음, 원 source가 미확정인 동안 completion 미완료. fresh grant 뒤 실제 I/O slot만1, 원 intent 객체는ACK뒤retired·sourceactual끝까지같음. `dart_bootstrap_source_lifetime_test.dart` 2건이 실제Native/SQLite로 단언한다. |
| malformed status 뒤 identity 보존 | PORT `retained_close_reply_codes_test.dart`의 `malformed status preserves already acquired native identity`가 실제status 전달단계 위조/해제 및 epoch불변을 지킨다. |
| foreign/stale phase proof의 전송 전 거절 | planner/finishWithPlan 문법은 D185 폐지. 유지된 original proof 격리/새 work version 검증은 PORT `retained_ownership_classification_test.dart`, 실제 owned lifecycle의 타broker proof 거절·새Native call0은 `dart_retained_control_integration.dart`가 지킨다. |
| worker finish payload 불변·미확인 재시도 | `sendWorkerFinish`의 private packet cache, `dart_completion_progress_delivery_test.dart`의 원 worker held/exhausted reply·busy handoff·duplicate/late오류0·packet1, runtime diagnostics/원worker Source 시험이 실제 cachedNative reply/codec로 지킨다. Native4.6 mailbox 생산 실물은 별도 관문이다. |
| unknown allocation→빈 bootstrap 완료 금지 | `dart_retained_control_integration.dart`의 lost bootstrap execute DBopen0·원cap cleanup, 위 source lifetime의 미확정 source proof 대기가 지킨다. 가짜 v1 `recordRequest` 호출로 슬롯을 채우지 않는다. |
| malformed wire 7종→body0·ProtocolUnknown | 같은 이름의 새 `r8_proof_transport_test.dart`: 실제 native admission/result를 전달할 때만 malformed로 바꾼다. 각 원 intent의 typed `ControlError('ProtocolUnknown')`, body0, 같은 intent/nonce resolve·ACK, 다음 같은lane heartbeat진행, 원 cleanup뒤participant0을 단언한다. v1 UnitOutcome.grant 문자열은 typed exception code로 이행했다. |

`BootstrapSourceObservation`은 내부 기존 record를 관찰할 뿐 새로운 registry·I/O·권한·proof를 만들지 않는다. caller는 future를 임의 완료하거나 native capability를 얻을 수 없다. 첫 status만 진행 중인데 business I/O가 이미 시작됐다고 표시하는 옛 slot 모양은 유지하지 않는다. Source의 원 orchestrating Future는 그 전부터 collector에 등록되므로 premature unused proof는 계속 거절한다.

## 사용되지 않는 product helper

`test/support/product_unit_harness.dart`는 현 `.dart` 파일의 import/호출0으로 확인했다. 폐지된 SliceContext 조립을 포함한 원문은 `_retained_requirements/product_unit_harness.dart.reference`로 보존한다. helper를 쓰던 product graph는 D185/aec58c30/cleanup에서 제거됐다. 원 auth/ticket/원 transaction 요구는 normal `v3_joint_transaction_test.dart`와 public typed/native retained/auth SQL 시험으로 유지하며, helper를 새 SliceContext stub으로 컴파일시키지 않는다. 실제 production `LazyProductAuthFence`는 그대로 유지하며 별도 AP21 DB 교체 거절 시험이 지킨다.
