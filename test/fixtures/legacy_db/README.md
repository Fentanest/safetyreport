# M5 / A8: 옛 DB 재업로드 합성 fixture

실제 사용자 DB·원문·계정은 사용하지 않는다. `historical_schemas.json`의 SQL을
빈 임시 SQLite 파일에 실행하고 `test/community/legacy_db/fixture_support.dart`의
합성 행을 넣는다. 현재 앱으로 DB를 만든 뒤 열을 제거하는 방식은 쓰지 않는다.
시험은 pinned Flutter 3.47.5와 bundled SQLite FFI를 사용하며 HTTP는 전부 mock이다.

## 출처와 재생성

`generate.py`는 다음 고정 git 객체의 `community_store.dart` 안 `_schema`,
`_migrations`, `_uploadRunResults`와 `backfill_store.dart`의 `backfillSchema`를
추출해 Dart로 상수만 평가한다. 개인 DB는 `local_db_service.dart`의
`_createSchema`, `_createRawTable`, `_createDetailRawTable`, `_createGeocodeCacheTable`,
`_createStorageTables`와 `duplicate_projection_service.dart`의 `createSchema`에 있는
9개 CREATE TABLE 문을 추출한다. 중복군의 두 테이블 이름 상수만 문자열로 치환한다.
개인 DB의 effective view는 현재 `LocalDbService.db`가 정상 열기 경로에서 만든다.
출처 파일의 SHA256과 스키마별 digest도 JSON에 저장되어 있다.

| fixture 출처 | 고정 commit | community / 개인 schema |
|---|---|---|
| v2.5.2 | `10fa6cd3cfaf5e9bd38036d1d1a89f16bc4577bc` | 4 / 18 |
| v2.6.0 | `4614fb833ed7708060bf9bc8116d887da9277f88` | 4 / 18 |
| v2.6.1 | `2a1f68e7f320251044c04dd979f2e4b8e813c52e` | 4 / 18 |
| v2.6.2 | `bb0e4c095d53816c1ad9d0abaf62c787e00da20d` | 4 / 18 |
| v2.6.3 | `47aba142f608913c0363edcab90a1d4dce3386b9` | 4 / 18 |
| v2.6.4 | `fbe17f0772d14292f3dc6dc95cd5c81196bb781d` | 4 / 18 |
| origin/release/2.6.3 | `676514f495813e730fd782498b706f8fafcb2e43` | 4 / 18 |
| origin/release/v2.6.4-direct | `74e74e0a619f0c9de717ee8c70b44ad6c27347e2` | 4 / 18 |
| schema-v1 (초기 계보) | `b39875fa6d0ad431f1315f5052ede93d7ef8d4cb` | 1 / 대상외 |
| schema-v2 (초기 계보) | `5393d69d24f6188a849ad7276a81f0f02de59fe9` | 2 / 대상외 |
| schema-v3 (초기 계보) | `3b52c207a6acb7b86be6eb6d0c1b88a1b71cd791` | 3 / 대상외 |

릴리스 태그의 `pubspec.yaml`은 공통으로 2.2.0+42를 담고 있으므로 위 버전은
태그·release ref와 고정 commit으로 식별한다. 8개 릴리스 출처의 DDL과 migration은
동일한 스키마 digest를 갖는다. 따라서 2.5.2→2.6.4는 **4→4의 보존 경로**이며,
DB 버전을 억지로 낮춰 실제 업그레이드라고 주장하지 않는다. `mixed-2.5.2-to-2.6.4`는
2.5.2로 생성·적재 → 2.6.4의 역사적 초기화·migration 실행 → 다른 event/revision의
새 행 적재 → 현재 앱 열기 순서로 만든다. 초기 v1~v3 fixture는 별도 계보 시험이며
해당 릴리스에서 새로 만든 DB라고 부르지 않는다.

```sh
python3 test/fixtures/legacy_db/generate.py
git diff -- test/fixtures/legacy_db/historical_schemas.json
~/development/flutter-3.47.5/bin/flutter test test/community/legacy_db
~/development/flutter-3.47.5/bin/flutter test
~/development/flutter-3.47.5/bin/flutter analyze
```

재생성에는 로컬 git 이력과 pinned Dart가 필요하다. 일반 시험은 고정 JSON만 읽으므로
git 이력이 없는 checkout에서도 실행할 수 있다. 브랜치 ref가 움직여도 고정 SHA를 읽는다.

## 행·선택 기준

출처마다 journal 12행, outbox 10행, 과거 upload_runs 1행을 넣는다. mixed는 journal
24행 / outbox 20행이며 나머지 기준이 두 배다. due 시각은 2026-11-01로 고정한다.

| 합성 행 | 미활성 `[2]`에서의 기대 동작 |
|---|---|
| pending | legacy 선택·durable ACK |
| raw | v4에서는 v2 원본 전송, v1~v3에서는 payload 전송 |
| unqueued | manual 복구에서 outbox 생성 후 선택 |
| bad-receipt | 잘못된 과거 영수증 ACK를 지우고 재선택 |
| null-dataset | 귀속 dataset 불명: 임의 봉인하지 않고 기존 legacy 선택 유지 |
| old-local | 과거 local의 미ACK 행도 기존 legacy 정책에 따라 선택 |
| null-fingerprint / foreign-owner | 현재 context에 속하지 않으므로 선택 0, context_mismatch로 보존 |
| durable | 유효 UUID 영수증이 있으면 재전송 0, 중복 대기 행 정리 |
| future / later | 앞 revision이 미래 retry이면 뒤 revision도 선택 0 |
| blocked | 선택 0, 보존 |

개인 DB는 ready/missing/corrupt/unsupported 4개 합성 신고, 원본 BLOB 3개,
사용자 수정 1개를 넣는다. 현재 `LocalDbService.db`로 열고 실제
`V3StoredSource`의 기본 `loadStoredRawSnapshot`과 `V3SourceQueue`로 판정한다.
발견 4 / ready 1이다. pending 4를 업로드 가능 4로 세지 않는다.

## 결과표와 범위

아래는 고정 base `56bebde39b341591f23ae49487a09865515f76e2`에서 시험하는 결과 matrix다.
최종 실행 결과·커밋·전체 시험 수는 `.team/status/sol-a8.md`에 기록한다.

| fixture | 열기 후 community / 개인 | 미활성 legacy 선택 | v3 활성 후 legacy 선택 | 다른 dataset 전환 후 NULL 선택 | v3 발견 / ready |
|---|---|---:|---:|---:|---:|
| v2.5.2 | 4 / 18 | 6 | 0 | 1 | 4 / 1 |
| v2.6.0 | 4 / 18 | 6 | 0 | 1 | 4 / 1 |
| v2.6.1 | 4 / 18 | 6 | 0 | 1 | 4 / 1 |
| v2.6.2 | 4 / 18 | 6 | 0 | 1 | 4 / 1 |
| v2.6.3 | 4 / 18 | 6 | 0 | 1 | 4 / 1 |
| v2.6.4 | 4 / 18 | 6 | 0 | 1 | 4 / 1 |
| origin/release/2.6.3 | 4 / 18 | 6 | 0 | 1 | 4 / 1 |
| origin/release/v2.6.4-direct | 4 / 18 | 6 | 0 | 1 | 4 / 1 |
| mixed-2.5.2-to-2.6.4 | 4 / 18 | 12 | 0 | 2 | 4 / 1 |
| schema-v1 | 1→4 / 대상외 | 6 | 0 | 1 | 대상외 |
| schema-v2 | 2→4 / 대상외 | 6 | 0 | 1 | 대상외 |
| schema-v3 | 3→4 / 대상외 | 6 | 0 | 1 | 대상외 |

D23은 실제 업로더의 광고 판정 seam만 mock하여 `[3]` 활성 후 DB 재열기와 local 회전,
`[2]`·조회 실패·형식 오류·`[1]`·`[]`를 순서대로 시험한다. 매회 legacy HTTP 0,
journal/outbox 원값 보존을 단언한다. 현재 단위 시험 환경에서는 v3 runtime이
`attestation_configuration_error`에서 멈추므로 `[2]`·`[]`의 서버 `ingest_stopped` 응답이나
v3 HTTP 업로드·증명 성공을 검증했다고 해석하면 안 된다. ready 1은 별도로 실행한 실제
로컬 원본 발견·큐 선택 결과다. 증명·서버 연동은 M6와 승인된 실기기 시험 영역이다.

다른 dataset으로 전환한 legacy 실행에서는 fingerprint가 있는 봉인과 옛 dataset-wide
봉인 모두를 시험한다. 봉인에 속하는 journal/outbox는 ACK 정리·재큐·전송에서 원값을
유지한다. dataset NULL은 두 봉인 모두에서 legacy 대상이며 fingerprint NULL은 기존
context 정책대로 처리한다. 이 시험은 제품 migration/legacy 처분을 추가하지 않는다.
M5 R2 뒤 muse-mobile이 시험 자산을 반입하고 M6 최종 코드에서 다시 실행한다.
