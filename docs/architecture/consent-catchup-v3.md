# 재동의 이관(ConsentCatchup v3 branch)

설계 정본: `.team/status/sonnet-m2.md`(M2 v1~v4). 이 문서는 구현의 구조와 주입점만 적는다.

## 진입
- 호출처(`community_wiring.dart` 포그라운드 훅, `background_login_check.dart` headless)는 `ConsentCatchup(store).dispatch(...)`를 부른다.
- `ConsentCatchup.protocolResolver`가 `v3`를 돌려줄 때만 campaign branch(`lib/community/catchup/catchup_v3.dart`)가 돈다. 기본은 v2(Legacy, 기존 `run` 동결). `undetermined`는 아무것도 부르지 않는다.
- `ConsentCatchup.directiveProvider`(campaign 지시)와 주기 호출은 M1f가 채운다. 지시가 없으면 `wait(campaign)`이다.

## 저장(meta 키)
| 키 | 내용 |
|---|---|
| `consent_catchup:<fp>:<grant>:<dataset>` | Job. 읽기 전용(legacy 바이트 보존) |
| `ccjobx:<sha32(job)>` | Job overlay(`superseded_by_grant`) |
| `ccpass:<base>#<k>` / `ccpassk:<base>` | binding별 Pass와 현재 순번 |
| `ccjobp:<sha32(job)>` | Job의 Pass id 목록 |
| `ccm:<passId>:…` | rebind/ReRev 표식(멱등) |
| `ccrate:<run_key>` | 후속 판 roll 기록과 due 힌트 |

## 단계
G1~G15 게이트 → X1 Pass → X2 rebind → X3 Link(최초/접수/rollover/연결) → X5 ReRev → X4 DemandRoll. 모든 변경은 단일 tx이고 tx 안에서 ctx·local·lease·Job·Pass `ver`를 확인한다. 저장 실패는 `wait(storage)`이며 부분 전이는 없다.

## 경계
- attempt 표·CAS·동결 색인은 M1c-A(`campaign_store.dart`)가 소유한다.
- 완료 증거(certificate, device 면제)는 M1d가 소유한다. M2는 `campaign_runs.state==complete`만 읽는다.
- board 공급: `ConsentCatchup(store).boardBuilder().items(key, binding)`을 lane 호출 직전에 부른다(M1f).
