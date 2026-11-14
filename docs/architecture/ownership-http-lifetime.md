# OwnershipEgress 원 응답 Future와 호출자 timeout

`Submission.actualResponse`는 timeout을 적용하지 않은 원 헤더 Future다.
기존 `response`는 그 Future의 30초 timed view를 **읽을 때만** 만든다.
읽지 않는 timed Future가 뒤늦게 unhandled timeout을 발생시키지 않게 한다.
`actualResponse`를 읽거나 `response`를 다시 읽어도 새 요청을 보내지 않는다.

변경은 Submission의 두 view와 `_enterSink`의 timeout 분리뿐이다.
publication fence, 최종 ownership 검사, 준비/전송 순서, budget 소비, CommitPermit의
one-use 검사, 요청 bytes, 기존 AbortableRequest/abortTrigger는 바꾸지 않는다.
실제 raw sink 진입은 `_enterSink`의 `_sink.send(request)` 한 곳으로 유지한다.

## 사용처 전체 조사

| 직접/간접 사용처 | 기존 의미 |
|---|---|
| `v3/client.dart` `_post` | 모든 post/status-cache load/nonce/session, 401 재시도도 하나의 egress.submit. 현재는 response 30초 뒤 body stream 30초. 후속 runActual 결합에서 actualResponse+body 전체를 등록 |
| `ownership/egress_http.dart` `sendStreamedViaEgress` | cloud 없는 반환과 cloud.complete callback 두 분기 모두 response를 한 번 읽음. 호출자 30초 view 유지 |
| `ownership/egress_http.dart` `sendViaEgress` | 위 stream을 Response.fromStream으로 읽고 외부 timeout을 적용. onActual은 기존 내부 header timed view를 포함하는 한계가 있음(아래) |
| `CommunityIngestClient._viaEgress` | sendStreamedViaEgress 직접 사용; 기존 v1/v2 bytes/abort 및 body 처리 유지 |
| `CommunityIngestClient` 일반 JSON post | sendViaEgress; 기존 timed caller view 유지 |
| `CommunityAccountClient._post` | sendViaEgress + onActualRequest; 기존 view 유지 |
| `CommunityAuthService._viaEgress` | sendViaEgress; 기존 token/auth 요청 view 유지 |
| 폐지 예정 `ChallengeHttp` | sendViaEgress; 이 노출 변경으로 새 실행/등록을 만들지 않음 |

다른 production 직접 Submission 생성자는 없다. `.response`를 Future identity로 비교하거나
새 sink를 시작하는 용도로 쓰는 production caller도 없다. 구조 시험의 유일 raw sink·permit·
publication/budget 경합과 legacy adapter 시험을 함께 실행한다. 새 C 복구의 api.post 두 곳은
V3Api DOMAIN이며 raw client 추가가 아님을 structural 목록에 분류했다.

## 실제 완료와 범위 한계

헤더 도착은 body stream 완료가 아니다. V3Http 후속 변경은
`egress.submit -> actualResponse -> 기존 bounded body read` 전체를 시작 전에 원
AuthExecutionContext.runActual의 children에 등록해야 한다. caller timeout은 그 바깥이다.
정상 unit 밖에 가짜 unit/ticket을 만들지 않는다. timeout의 기존 abortTrigger로 실제 취소를
요청하되 실제 Future가 끝나기 전 native End라고 하지 않는다.

이 최소 노출 자체는 강제 종료/취소 정책이나 actual Future의 시간 상한을 추가하지 않는다.
취소를 무시하고 영원히 끝나지 않는 sink라면 actual Future도 끝나지 않는다. timed view만
끝났다고 원 요청 종료를 만들지 않는다. V3Http의 abort/join/late-body 시험과 관련 진단은
runActual API 결합 단계에서 별도로 검증한다.

non-V3 `sendViaEgress.onActual`은 내부 stream adapter가 timed response를 사용하므로
헤더 timeout을 포함하는 기존 한계가 남는다. 이번 변경으로 전역 auth/non-V3 수명 보장까지
PASS라고 하지 않는다. 이 경계는 CONTROL/총괄에게 전달했다.
