# M3b Q2 공통 authority 소비 범위

검수 `mobile-m3b-auth-48c5da07.md` 26–45행과 Astra 공통 계약 §5.2/§7.4:
Q2는 **legacy 처분/예약/해당 H 연결 commit**의 조건이다. 일반 v3 업로드의
state/queue/HTTP 전체를 personal_sync/native auth 입장 조건으로 묶지 않는다.

기본 uploader는 기존 `V3AppRuntime.upload`로 들어간다.
`uploadWithProductAuthority`는 호환 alias이며 같은 정상 upload 경로다.
제품 API의 임의 `legacyAuthority` bool 콜백은 제거했다.
일반 `SqlV3State`/`V3SourceQueue`는 기존 upload scope/lease fence만 사용하며
common writer를 주입하지 않는다. Q2 provider가 없거나 다른 동기화가 admission을
점유해도 정상 보고서는 전송된다. 인증 성공으로 Q1/Q4/M1d 역사를 추정하지 않는다.

legacy 행이 있을 때만 별도 bounded 소비를 시도한다.
`LegacyProductAuthority.run`의 #23 admission → actual native unit → common ticket,
`atomic`의 actual writer 한 개에서 init/index/scan/reserve/처분/H/Q/checkpoint를 처리한다.
소비가 끝나면 unit/admission을 끝내고 정상 upload로 돌아온다.
Q2가 공급되지 않은 경우 이 소비만 대기한다. 실제 DB 저장 실패를 권한 부재로 바꾸지 않는다.

M1c selection은 ordinary tx 안에서 indexed H 조회를 먼저 한다.
예약 H가 없으면 원래 event/head/link 경로를 사용한다.
예약 H가 있으면 변경 전 ordinary tx를 끝내고 `LegacySelectionExecutor`로 재시도한다.
이때만 native/common writer 하나에 H/event/intent와 기존 queue scope/lease 검사를 합성한다.
SQL helper는 같은 ticket/context의 `requireBoundExecutor`를 검증한다.
Q2가 없으면 그 legacy item만 대기하고 같은 run의 무관한 source는 계속 전송한다.

index가 아직 없는 구형 H 저장소에서도 ordinary selection은 migration DDL을 하지 않는다.
read-only JSON lookup으로 요청 item의 H만 확인하며, metadata 본문 반환은 16KiB로 제한한다.
해당 item의 초과 metadata는 StorageWait다. 무관한 item은 진행한다.
실제 index 생성/backfill은 guarded legacy initialization/selection에서만 한다.
이미 indexed인 정상 저장소는 기존 indexed IN 조회를 그대로 쓴다.

| 고정 수열 | 오라클 |
|---|---|
| provider 없음 + 정상 stored-raw/pending report | mock attestation/HTTP ACK 성공, legacy 처분 0 |
| 다른 SyncOperationAdmission owner가 실행 중 | 정상 upload 성공, Q2 입장 대기로 전체 lane 정지 0 |
| legacy 예약 + 무관한 정상 Q, provider 없음 | 예약 H/Q 보존, 정상 source ACK, Q2 native write 0 |
| 위 상태에서 provider 공급 | ordinary read tx 종료 뒤 guarded selection 1회, H event_bound |
| 구형 index 없음 | 무권한 migration 0, 정상 source 진행; 공급 후 guarded index 생성 |
| 처분 writer 먼저 / T_begin 먼저 | 합법 commit 후 전환 / H/Q/처분 전체 변경 0 |
| 최종 fence/SQL 실패 | 기존 H/Q/history/checkpoint 원자성 유지, 부분 성공 0 |

`entry_order_test.dart`의 protocol adapter 우회 3줄을 제거했다.
원본 단언으로 공통 제품 수정의 provider 없는 초기화를 검증한다.
공통 반입·startup 복구/실제 native 공급 게이트는 `authfence-release-gate.md`를 따른다.
M2 실제 stage 및 M1f T04/T10/T33/T37/T38/T42와 실기기 검증은 이 SQL/Mock 시험으로 대체하지 않는다.


## M6 운영 참고: Q2 미등록·downgrade의 예약 대기

`reviews/mobile-m3b-auth-3148797b.md` P3-3의 현재 동작이다. 이미 생성된 H가
reserved이면 처분이 sealed여도 Q2가 없는 환경에서는 그 항목이 대기한다.
H/event 연결 쓰기에 fence가 필요하기 때문이다. 무관한 정상 source는 계속 진행한다.
Q2가 계속 미등록이면 자동으로 풀리지 않는다. D66 묶음의 등록/실제 unit 공급을
확인한 뒤 기존 검증 절차로 재시도한다. H/Q 삭제나 봉인 처분 변경으로 우회하지 않는다.

아래 조회는 M6 합성 DB 또는 읽기 전용 검수 사본에서 사용할 수동 진단이다.
앱에 새 카운터/API를 추가한 것이 아니다. 먼저 표 존재를 확인하고, 없는 표는
미생성으로 기록하며 만들거나 이관하지 않는다. H가 없으면 후속 조회를 생략하고,
H만 있으면 두 번째 조회까지만 수행한다.

```sql
SELECT name FROM sqlite_master
WHERE type='table'
  AND name IN ('legacy_outbox_handoff', 'legacy_outbox_disposition');
```

```sql
SELECT COUNT(*) AS reserved_h
FROM legacy_outbox_handoff
WHERE CASE WHEN json_valid(value)
  THEN json_extract(value, '$.stage')='reserved' ELSE 0 END;
```

```sql
SELECT COUNT(*) AS sealed_with_reserved_h
FROM legacy_outbox_handoff h
WHERE CASE WHEN json_valid(h.value)
  THEN json_extract(h.value, '$.stage')='reserved' ELSE 0 END
  AND EXISTS (
    SELECT 1 FROM legacy_outbox_disposition d
    WHERE d.origin=h.origin AND d.decision='sealed'
  );
```

수치는 H 행 수이며 source 수·전송 수·기간 증가량이 아니다. owner/scope를 합산한
검수 관찰값이므로 인증 가능 여부나 역사 owner 증거로 사용하지 않는다.
잘못된 JSON/다른 stage는 reserved에 포함되지 않아, 0건만으로 저장소 정상이나
전송 완료를 판단할 수 없다. 출력에는 집계값만 남기고 H/value·원문·식별자는 남기지 않는다.

후속 의미 결정이 필요한 항목:

- P3-1: isUnavailable을 인증/admission 명시 목록으로 한정하고 데이터/계약 이상을
  진단으로 올리면 오류 분류·계속 진행/중단 정책이 달라진다.
- P3-2: sweep 완료 시 두 번의 scan을 생략하면 실행·재발견 시점이 달라진다.
  늦은 ACK/처분 변화/repair·resolution 재발견까지 고려한 검증이 필요하다.
- P3-3: 런타임 진단 카운터는 집계 scope·갱신 시점·노출 위치를 정한 뒤 별도로 추가한다.
  이번 변경은 운영 설명과 수동 읽기 전용 조회까지만이다.
