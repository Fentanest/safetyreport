# 파일 쓰기 규칙

앱이 관리하는 파일 쓰기는 `packages/app_file_storage`를 사용한다. 앱 Dart 코드는 `lib/services/file_storage.dart`에서 API를 가져온다. Android 앱의 기존 저장 채널과 파일 선택 화면도 이 패키지의 native 구현을 호출한다. 파일 내용 생성·신고 직렬화·DB snapshot 검증은 해당 업무 서비스가 맡고, 파일을 실제로 쓰거나 옮기는 코드는 저장 모듈에 둔다.

## A단계에서 적용한 범위

| 작업 | 호출 API / 처리 |
|---|---|
| 상세 원본 JSON | `PrivateFiles.writeText(..., recoverRawTmp: true)`; 신고자 정보 제거와 JSON 형식은 raw_detail에서 유지 |
| 사용자 DB 백업·공유 기록 | 기존 검증된 snapshot을 cache에 완성한 뒤 `PublicFileStorage.publish` |
| 엑셀 | workbook 계산은 기존 서비스, 준비 파일은 `PrivateFiles.writeBytes`, 공용 저장은 `publish` |
| 파일 화면의 사용자 다운로드 | cache 사본을 모듈로 만들고 `publish(subdirectory: 'downloads')` |
| 파일 열기용 사본 | `PrivateFiles.copy` |
| 문의 요약 저장·공유 | 마스킹된 JSON을 private staging에 원자적으로 쓰고, 저장은 `publish`, 공유는 기존 공유 창 |
| 파일 관리의 직접 내보내기 | 사용자가 고른 SAF 문서/폴더에 모듈의 `PickedFiles`가 복사; DB 짝 파일의 충돌 이름 유지 |
| 예전 raw `.json.tmp` | 내부는 해당 신고를 다시 쓸 때, 공용 Documents/Download는 파일 목록 진입 때 정상 `.json` 쌍만 조건부 정리 |

앱 내부 원본은 `getApplicationSupportDirectory()/raw_details`에 그대로 둔다. 파일 관리의 기본 공용 위치는 `Documents/mysafetyreport/`, 시험 환경은 `Documents/mysafetyreport-staging/`이다. 기존 Download 폴더도 목록에 함께 보인다. 읽기만 하는 파일 목록은 폴더를 만들거나 다른 폴더를 선택하지 않는다. `.app-file-storage`는 모듈의 임시·잠금 자료이며 사용자 파일 목록에서 제외한다. 공용 폴더의 임시 작업 폴더는 같은 폴더 안에 있어야 마지막 이름 바꾸기가 한 번에 끝나므로 앱 전용 영역으로 옮기지 않고, 저장이 끝나 비어 있으면 지운다.

## 내부 파일

`PrivateFiles.writeText`, `writeBytes`, `copy`, `ensureDirectory`, `createTemp`, `remove`를 사용한다. Android는 모듈의 native 구현이 앱 files/cache/noBackup 루트와 Flutter 문서 폴더(`getApplicationDocumentsDirectory()` = `getDir("flutter")` = `<data>/app_flutter`), 그리고 대상을 모두 canonical 경로로 바꿔 포함 여부를 검사한다. OS가 제공한 루트 자체나 그 위의 별칭/링크는 허용하고, 그 루트 아래 구성 요소는 lstat으로 확인해 링크를 거절한다. 복사·원자적 쓰기·재귀 삭제·공용 저장도 같은 검사기를 사용한다. 재귀 삭제에서 하위 링크는 링크 자체만 지우고 연결된 자료를 따라가지 않는다. 공용 저장 경로를 내부 API로 넘기면 거절한다. Dart VM 시험에서는 같은 API의 파일 구현을 사용한다.

- **Flutter 문서 폴더도 내부 루트다(2026-11-09, 폴드 알파 209).** 공유 재시도 기록(`community_capture_retry.json`과 `.events-v1`)은 처음부터 `getApplicationDocumentsDirectory()`에 있었다. 89ec19c6(알파 206부터)이 이 기록의 쓰기·삭제를 `PrivateFiles`로 옮겼는데 루트 목록에 이 폴더가 없어, Android에서 재시도 기록 쓰기가 모두 거절됐다('허용된 저장 위치가 아니에요' → `FILE_STORAGE`). 신고 상세는 재시도 기록을 남긴 뒤에만 저장하므로(H-01) 단건·전체·알림 동기화 모두 상세를 저장하지 못했다. 기록 위치를 옮기면 기존 기록을 이관해야 하므로, 위치는 두고 루트에 더했다. staging은 `getDir`를 `app_staging_runtime/app_flutter`로 돌리므로 같은 호출로 맞는다. 루트 자체는 지우지 않는다.

내용을 먼저 완성하고 같은 파일시스템의 임시 파일에 쓴다. 스트림 닫기와 flush/fsync를 마친 뒤 이름을 바꾼다. Android 버전에 따라 최종 파일을 쓰면서 backup으로 보호하는 `AtomicFile` 방식 대신, 모든 지원 버전에서 별도의 `.file-storage-part`를 사용한다. 같은 대상은 모듈 전용 process/OS 잠금으로 직렬화한다. 기존 업무의 process lock이나 journal 파일은 이 잠금으로 바꾸지 않는다.

쓰기·이름 변경 실패 시 기존 최종 파일을 유지하고 이번 임시 파일을 정리한다. 프로세스가 강제 종료되면 finally를 실행할 수 없으므로, 내부 임시 파일은 같은 대상을 다시 쓸 때 잠금 안에서 정리한다. 정상 종료·처리된 실패와 강제 종료 순간의 잔여물을 같은 뜻으로 보고하지 않는다.

기존 `<ID>.json.tmp`는 **기존** `<ID>.json`이 완전한 UTF-8 JSON 객체일 때만 삭제한다. 최종 파일이 없거나 깨진 경우 `.tmp`를 보존하고, 새 쓰기에는 별도의 임시 파일을 사용한다. 공용 폴더에서는 안전한 신고 ID의 이름만 확인하며, 심볼릭 링크·읽을 수 없는 파일·16 MiB를 넘는 JSON은 정리하지 않는다. 재설치로 접근할 수 없는 이전 파일도 보존한다. 새로 저장한 정상 JSON과 오래된 복구 사본의 내용이 다를 수 있으므로, 보존 사본을 무조건 새 파일로 승격하지 않는다.

## 휴대폰 공용 폴더

`PublicFileStorage.publish(source, context: context, subdirectory: ...)`는 **완성된 cache 파일**을 받는다. API가 반환한 `SavedPublicFile`의 실제 이름·위치·URI를 안내한다. 입력 이름으로 저장 위치를 추정하거나, 취소/미저장을 완료로 표시하지 않는다. DB용 `DbExportLocation`은 호환 API와 완료 안내만 맡는다.

| Android | 기본 저장 |
|---|---|
| API 24–28 | 왜 필요한지 설명한 뒤 `WRITE_EXTERNAL_STORAGE` 허용을 확인하고 Documents 일반 파일 경로에 저장 |
| API 29 | MediaStore Files의 Documents 항목을 pending 상태로 만든 뒤 복사·크기 확인·완료 |
| API 30 이상 | Documents 일반 파일 경로에 먼저 저장. 별도의 공용 폴더 저장 권한 요청은 하지 않음 |

Manifest의 저장 권한은 `android:maxSdkVersion="28"`로 제한한다. 권한을 거절하면 저장하지 않는다. 앱 내부 저장과 사용자가 직접 고른 SAF 문서에는 이 권한을 요구하지 않는다.

Documents 저장에 실패하면 화면에서 다음 선택을 제공한다.

> 문서 폴더에 저장하지 못했어요. 다운로드 폴더에 저장할까요?
>
> 다운로드에 저장 / 직접 위치 고르기 / 취소

다운로드는 사용자 선택 뒤에만 시도한다. 직접 고르기는 시스템 CreateDocument를 열고, 복수 파일의 명시적 내보내기는 기존 Tree 선택을 유지한다. 화면이 사라지거나 앱이 백그라운드로 이동하면 새 선택을 실행하지 않는다. 물을 수 없는 경로는 저장을 중단하고, 시험/정식 환경별로 분리한 미저장 안내를 SharedPreferences에 남긴다. 앱 재진입 시 안내 host가 이를 표시한다. 안내 기록 자체가 실패하면 고정 진단 코드만 남기며 실제 저장 오류를 완료로 바꾸지 않는다.

일반 경로 저장은 모듈의 잠금 안에서 고유한 준비 파일에 복사한 뒤 이름을 바꾼다. 기존 이름이 있으면 새 이름을 쓴다. 빈 최종 파일은 미리 만들지 않는다. 강제 종료로 남은 모듈 전용 준비 파일은 다음에 **같은 폴더에 저장할 때** 정리한다. 다른 앱이 같은 이름을 동시에 만드는 외부 경쟁까지 보장하는 OS의 no-replace rename은 일반 File API에 없으므로, 모듈 밖 쓰기를 병행하지 않는다. 기존에 존재하는 사용자 파일과 앱의 동시 저장은 각각 보존/직렬화 시험을 둔다.

API 29는 다음 저장 전에 `IS_PENDING=1`이며 24시간보다 오래된 항목만 복구 정리를 시도한다. 소유 패키지가 현재 앱이고, 현재 정식/시험 환경의 정확한 Documents/Download 폴더이며, 모듈 pending 표식 또는 알려진 예전 내보내기 이름 규칙이 일치해야 한다. 소유자·시간·이름이 없거나 알 수 없으면 보존한다. 새 항목은 고유 pending 이름으로 만들고 완료 때 요청한 이름과 `IS_PENDING=0`으로 바꾼다. 삭제 조건을 DELETE에도 유지해 조회 뒤 완료된 항목을 지우지 않는다. [Android MediaColumns](https://developer.android.com/reference/android/provider/MediaStore.MediaColumns)의 소유자·pending 필드를 사용하며, metadata 조회/삭제가 거절되면 기존 항목을 보존하고 새 저장은 계속한다.

DB용 `DbExportLocation`과 해당 native 채널은 cache의 `.db`만 받는다. 일반 내보내기 API는 엑셀·JSON 등 다른 파일 형식을 계속 받는다.

MediaStore/SAF는 provider의 stream과 pending/삭제 기능을 이용한다. MediaStore insert나 모듈의 `createDocument`로 직접 만든 항목은 처리된 오류·취소 때 정리한다. 시스템 파일 선택기가 돌려준 URI는 신규 생성인지 기존 문서 덮어쓰기인지 확실히 구분할 수 없으므로, 실패해도 삭제하지 않는다. 이 경우 복사 전 검증 실패는 기존 내용을 그대로 두지만, 복사 도중 provider 오류는 일부 내용이 쓰인 상태로 남을 수 있다. SAF provider가 rename/트랜잭션을 지원하지 않거나 프로세스가 복사 중 종료되면, 일반 파일의 rename과 같은 완전 원자성을 보장할 수 없다. 삭제 권한까지 거절되면 미완료 파일 확인 안내를 표시한다. 파일을 지울 권한이 없는데 정리가 끝났다고 보고하지 않는다.

일반 파일 경로가 사용자 기기에서 동작하더라도 모든 Android 저장소에서 같은 결과를 보장하지 않는다. 특히 재설치 뒤 이전 설치본이 만든 파일을 목록에서 보거나 덮어쓰는 것이 막힐 수 있다. 전체 저장소 권한을 추가해 강제하지 않고 사용자 선택으로 처리한다.

## B·C단계 임시 호환

A/B단계 이후에도 C 파일 쓰기가 남아 있다. 정확한 잔여 호출은 `tool/file_storage/temporary_writers.json`에 단계·심볼·호출 코드 해시·허용 횟수·이유로 기록한다.

- B: 아래 B단계 범위를 모듈로 이관했다. B 임시 예외는 0이다.
- C: SQLite 파일 교체·복구·일관 snapshot의 파일 조작, native journal·sequence·설치 ID·process lock·attestation 패키지 이관. C 전용 계획과 Astra 검토 전까지 기존 형식·잠금 inode·단조 sequence를 바꾸지 않는다.
- 임시 public directory helper는 C5에서 제거했다. `ensureExportsDirectory()`는 고정 Documents 경로 생성만 유지하며 파일 저장은 `publish`로 한다.
- SQLite 엔진의 row/transaction/DB/WAL 쓰기는 엔진에 맡긴다. 엔진 예외를 근거로 앱 코드의 File.copy/rename을 허용하지 않는다. 외부 플러그인 내부 구현은 검사 범위 밖이며, 자체 패키지 src/main은 검사 대상이다.

## 우회 방지와 검증

`test/tool/file_write_boundary_test.dart`가 product `lib/`와 자체 패키지를 검사한다. Dart는 analyzer의 resolved AST로 File/Directory/IOSink/RandomAccessFile 쓰기, alias·cascade·메서드 tear-off, FilePicker 저장을 검사한다. 네트워크 request/response sink는 파일 쓰기로 세지 않는다. Kotlin/Java는 native IO 호출의 정확한 코드 fingerprint를 검사한다. 모듈 폴더만 구현 경계로 인정하며, B/C 예외는 파일 전체나 wildcard가 될 수 없다. 같은 허용 호출을 하나 더 복사해도 횟수가 달라져 실패한다. 사라진 예외도 오류다.

독립 검사 명령은 `dart tool/check_file_write_boundary.dart`이다. 전체 Flutter 시험에도 같은 검사를 포함한다. 미래에 새로운 primitive/새 native 문법을 사용하려면 scanner와 mutant 시험을 함께 보강한다. 이는 보안 sandbox가 아니라 검토 누락 방지 장치다.

새 저장 기능은 내용 생성만 기존 업무 서비스에 두고 모듈 API를 고른다. 저장 위치·충돌·취소·백그라운드·정리 실패를 명시하고, 실제 성공한 이름과 위치만 안내한다. API 28/29/33 분기·사용자 선택·기존 데이터 보존을 확인한 뒤 검수한다.

## B단계 적용 범위

B단계는 자동 CSV(sunwi), HTTP DB 다운로드, 첨부 캐시, raw 공유 사본, capture 재시도 event 파일, cache GC, 중복 재계산의 임시 디렉터리, 로그인 뒤 가져올 준비 파일, 파일 관리 삭제, native 원문 격리 파일을 모듈로 이관한다. 단계 B 임시 허용 항목은 0이며 C의 106개 항목은 유지한다.

- `PrivateFiles.withStagingFile`/`writeStream`은 모듈 소유의 고유 준비 파일에 스트림을 쓴다. sink를 업무 코드로 넘기지 않고 약 256 KiB마다 flush하며, 완료 후에만 읽기용 File을 제공한다. 업무 서비스의 Content-Length·HTTP 무응답 제한·인증·취소·첨부 SHA/확장자 검증을 유지한 뒤 모듈의 move로 fsync/rename한다. 응답 전체를 메모리에 모으지 않는다.
- `withActivity`는 GC 제외 범위이며, 기존 C의 파일/프로세스 잠금과 다르다. 이전 다운로드 대상과 첨부 캐시를 읽는 동안도 보호한다. 같은 경로의 여러 활동은 각각의 token으로 보호하고 마지막 token이 해제돼야 GC가 지울 수 있다. 임시 폴더는 생성 시 등록하고 정리 시 해제한다. Android registry는 engine 사이에서 공유하며 engine 종료 시 해당 engine의 등록을 해제한다. 프로세스가 죽으면 오래된 active 표시를 유지하지 않는다.
- cache GC는 모듈의 `removeIfInactive`를 사용한다. 정해진 캐시 접두사와 첨부 수명/예산만 적용하고 공용 파일·영구 데이터는 정리하지 않는다. `.app-file-storage`에서는 방치된 `transfer-*`만 정리하며 잠금 파일 자체를 GC하지 않는다. 재귀 삭제는 링크를 따라가지 않는다.
- sunwi CSV는 기존 UTF-8/열/행 생성기를 유지하고 `publishBytes`로 준비·저장한다. 사용자에게 물을 수 없는 경로는 context 없이 호출하므로 Download로 자동 전환하거나 위치 선택기를 열지 않고 미저장 안내를 남긴다. 성공하면 실제 URI를 반환하고, 미저장을 실제 public 경로처럼 반환하지 않는다. 사용자가 저장한 일반 파일은 A단계의 새 이름 정책을 따른다. 자동 `latest` 두 파일만 아래 명시 모드를 사용한다.
- 가져오기 준비 파일은 `getApplicationSupportDirectory()/prepared-imports[-staging]`에 둔다. 로그인 뒤 처리할 pending 경로가 cache GC로 사라지지 않게 cache와 구분한다. 아직 pending에 연결하지 않은 요청이 취소/실패하거나 화면이 닫히면 이번 사본만 정리한다. 가져오기 확정·실패 후 폐기·handoff 취소·pending 저장 실패 때는 `PreparedDbImports.release`가 pending 참조와 미해결 exchange 기록을 확인한 뒤 이번 사본만 지운다. 실패 후 재시도/결정 대기는 pending과 입력을 함께 보존한다. 사용자가 고른 다른 폴더의 원본은 지우지 않는다. 성공한 DB 교체를 cleanup 실패 때문에 다시 실행하지 않는다. 삭제 실패는 내용 hash/크기와 완료 시각을 private `.completed.json`에 남기고, 다음 준비 작업 저장/읽기 때 7일 지난 완료본만 다시 정리한다. pending·활성 입력·미해결 exchange/임시 journal/교체 파일이 있거나 내용이 바뀌었으면 보존한다. 프로세스 종료로 남은 완료 표식 없는 사본은 상태를 모르는 자료이므로 나이만 보고 지우지 않는다.
- raw 공유 사본은 모듈의 고유 임시 폴더에 만들고 공유가 끝나면 내부 bookkeeping까지 함께 정리한다. 다른 진행 중인 공유는 local 활성 목록과 모듈 registry로 보호한다. 재시도 event JSON의 format_version·UUID·필드·ACK 순서와 native 격리 원문의 UTF-8/final `.raw` 형식은 바꾸지 않는다.
- `ManagedFiles.remove`는 현재 환경의 public 내보내기와 private raw 사본에 한정한다. 앱 DB/noBackup 파일과 폴더 삭제는 허용하지 않는다. 링크 삭제는 링크 자체만 지운다. 구형 Android의 public 삭제도 사용자 권한 확인 뒤 진행한다.

쓰기 경계 검사기는 B 목록에 섞였던 SQLite 행 delete와 ByteArrayOutputStream 쓰기를 실제 파일 IO와 구분한다. 이들의 업무 코드는 옮기거나 바꾸지 않는다. 기존 C에 보수적으로 등록했던 동일 호출은 C 항목을 소비하되, 새 비파일 호출에는 파일 쓰기 예외를 요구하지 않는다. `.delete(...)`의 인자 유무로 SQLite를 판별하지 않는다. 명시한 Android SQLiteDatabase 타입의 Kotlin 매개변수 또는 확인된 CampaignLedger/ProcessingInboxStore의 DB 수신자만 row delete로 제외한다. Files/Path/java.nio 및 타입을 모르는 수신자의 인자 있는 delete도 실제 변이로 검사하며 mutant 시험으로 고정한다. File.delete/출력 스트림 등 실제 파일 IO는 계속 실패시킨다. FileProvider 회귀 시험은 링크 아래 external root에서 반환 URI를 실제 ContentResolver로 열어, canonical 대상의 바이트와 크기가 같은지 확인한다.


## 앱 소유 자동 파일 교체 모드

`publishBytes`/`publish`의 `replaceOwnedAutomatic: true`는 Documents의 현재 환경 `sunwi/` 아래 `sunwi_category_all_latest.csv`와 `sunwi_category_top5_latest.csv`에만 허용한다. 기본값 false인 일반 저장은 계속 새 이름을 만든다. 자동 모드는 사용자 파일과 다른 앱 파일을 이름만 보고 소유했다고 판단하지 않으며, 충돌 시 `_2`, `_3` 사본을 쌓지 않는다.

API24~28(권한 허용 뒤)과 30+의 직접 경로에서는 모듈의 기존 폴더 잠금 아래 새 내용을 완성·sync하고 원자 rename으로 한 파일만 교체한다. 현재 설치의 noBackup 안에 canonical 대상 경로·device/inode·크기·SHA256 소유 증거를 둔다. 이전 파일 또는 이번 준비 파일의 fingerprint를 commit 전에 기록하므로 registry 쓰기 실패와 rename 실패는 기존 파일을 건드리지 않는다. rename 직전 기존 파일의 증거를 다시 확인한다. 수정된 파일·확인할 수 없는 파일은 보존한다. C1에서 이전 두 latest CSV는 같은 앱의 정확한 MediaStore 소유/경로 증거를 확인해 이관하고, 안 되면 삭제 후 다시 저장할 수 있다는 안내를 한 번만 남긴다. API28 권한 거절도 같은 원칙이다. 외부 앱이 검증 직후 같은 경로를 바꾸는 경쟁까지 이 앱의 잠금으로 배제할 수는 없다.

**API29 제한:** MediaStore는 기존 항목의 bytes를 원자 교체하는 기능을 제공하지 않으므로 기존 문서를 truncate하거나 삭제 후 새로 만들지 않는다. 처음에는 정확한 latest 이름으로 새 항목을 저장할 수 있지만, 같은 항목이 이미 있으면 기존 파일을 유지하고 미저장 안내를 남긴다. 이름 충돌로 provider가 이름을 바꾸면 이번 새 항목을 지우고 실패로 처리한다. 다운로드로 자동 우회하지 않는다. 이는 API29에서 latest 갱신 성공을 보장한다는 뜻이 아니다. 기존 파일을 지키는 실패 경로이며, 이 제한은 검수·출고 판단에서 확인해야 한다.


## C1 foundation (호출부 이관 전)

[파일 저장 C1 계약](file-storage-c1.md)에 checked state/append backend, API별 지원 증거, DB connection/write/exchange coordinator 필요성 및 graph, 격리 manifest schema/시작 gate, 계정 변경 영구 File/cache 분리와 논리 fingerprint, 단방향 패키지 연결을 고정한다. 새 API는 기존 C 호출부에 아직 연결하지 않는다. C1 검수 전 C2 이관 금지이며 C 임시 허용 106개를 소진하지 않는다.


## C2 Dart 호출부

[파일 저장 C2 계약](file-storage-c2.md)에 DB lifetime/실제 close ACK·snapshot/exchange·계정 변경 두 구간·Dart 격리와 사용처별 이관을 기록한다. Dart의 직접 파일 변이 임시 예외 43개는 0이며 native C 63개는 C3/C4로 남긴다. 기존 DB/phase/exchange/sequence/journal 형식과 업무 owner 정책은 유지한다. C2 검수 전 C3 금지다.

## C3 선행 보완

[파일 저장 C3](file-storage-c3.md)에 C2 P3와 계정 사본 수명 예외를 기록한다. 완료된 private 계정 복구 사본은 계정 변경 흐름에서만 지우고 새 시도에서 미사용 사본을 정리한다. 기존 C1의 일반 GC 금지는 이 좁은 예외 외에는 유지한다.

C3는 sequence/installation/work-log/state/probe를 checked native facade로 연결한다. native 예외 63개 중 42개를 없앴고 C4/C5의 정확한 21개만 남긴다. Android 기본 syscall과 명시적 host 시험 port의 증거 범위는 위 C3 문서에 구분했다.

## C4 lock IO 및 native 격리

[파일 저장 C4](file-storage-c4.md)에 native/Java descriptor IO와 기존 업무 owner/TTL/detach 정책의 경계를 기록한다. native 쓰기 예외 21개 중 C4 16개를 제거하고 C5의 기존 분류 항목 5개만 남긴다. C5는 C4 정식 검수 및 총괄 GO 전 금지다.

## C5 최종 경계

[파일 저장 C5](file-storage-c5.md)는 C 임시 허용 106개 소진과 실제 파일 IO/비파일 SQL 분류, 교차 읽기·실기기 probe의 범위와 한계를 기록한다. 임시 허용 목록은 0이며 다시 추가하면 경계 시험과 CLI가 실패한다. 저장 모듈 밖 새 직접 쓰기는 허용하지 않는다.

## 코드 대조 정정 — D178 복원 입력과 내부 SQLite family (2026-11-13, 2026-12-10 갱신)

설정의 로컬 파일 DB 백업·복원 UI와 `file_picker` 의존성은 D546/D586/D623(3-a/3-b)에서 제거했다. 설정에서 사용하는 복원 경로는 서버 백업에서 복원과 직전 DB 로 되돌리기(`.before_import` 사본)이며, 공유 기록 저장은 유지한다. `LocalDbService.replaceFromBackupFiles` 내부 계약은 앱 형식 단일 파일만 받고 본체만 새 private 경로로 복사하며 외부 WAL/SHM을 취합하지 않는다(구버전 17~19·동일 소유자·무결성·교환/되돌리기 규칙과 출처 판별 한계는 [데이터 계약 D178 정정](data-contracts.md#코드-대조-정정--d178-단일-앱-백업-복원-2026-11-13)을 따른다).

`PreparedDbImports`의 소유 준비 사본·완료 표식·pending/활동/미해결 복구 보호와 잔여 family 정리는 유지한다. 실제 DB의 checkpoint/snapshot, 교환·rollback 대상의 WAL/SHM/journal 정리도 유지한다. 파일 관리가 기존 DB와 딸린 파일을 묶어 삭제·공유·내보내는 동작은 복원 수용과 다르며 변경하지 않았다.

## 코드 대조 정정: Android 중단 사본의 첫 진입 정리 (2026-11-13, 2.7.6 통합 2026-11-17)

`StartupPartCleanup.process`는 프로세스 첫 저장 진입에서 한 번만 실행된다. native `PrivateFiles.atomic`은 사본을 열기 전에 이를 호출한다. Flutter plugin 부착은 채널을 등록하기 전에 같은 초기화를 끝내며, `DatabaseBridge.call`도 응답 전에 이를 거친다. Android의 Dart DB copy는 `DatabaseFiles._path` → `DatabaseStorage.validateFile` → native 채널 응답을 기다린 다음 part를 생성한다. 따라서 처음 발견한 part는 이전 프로세스의 미완료 사본이고, 두 번째 엔진 부착 이후에는 다시 훑지 않아 현재 복사를 보존한다. 단일 프로세스 전제는 앱과 로컬 패키지 전체의 Manifest 검사로 고정한다.

정리 위치는 files의 `prepared-imports`·`prepared-imports-staging` 직접 자식(고른 파일의 `picked_db_<n>.db` 준비 사본), cache 직접 자식 및 `mysafetyreport_import_`(복원 준비 사본)·`db-snapshot-`·`sr_duplicate_stage_`(지금 코드가 만드는 폴더)와 `mysafetyreport_pick_`·`mysafetyreport_preflight_`·`mysafetyreport_restore_staged_`(이전 버전이 만들던 폴더, 지금 코드는 만들지 않음) 접두사 폴더의 직접 자식, databases의 개인 DB 파일군(main·exchange-good·exchange-recovery)이다. `.file-storage-part` regular file만 지우고 링크·하위 폴더는 따라가지 않는다. 첨부·영상 캐시 전체를 재귀로 훑지 않는다. 일반 raw 파일의 part는 기존처럼 같은 대상을 다시 쓸 때 정리한다. 공유 다시 시작에 쓰는 보관 폴더(`noBackupFilesDir/transfer-quarantine`)와 그 임시 폴더(`transfer-incarnation-…`)는 정리 위치가 아니다.

완성된 `.db`와 `.completed.json`, 교환 journal, undo snapshot(`…import-undo-pending-<id>.db`)은 이 정리에서 변경하지 않는다. undo snapshot은 `copyReadOnlyDatabaseSnapshot`이 대상 DB를 직접 열어 쓰므로 part가 생기지 않고, 그 이름(`…import-undo-pending-<id>.db`, `…before_import.<ts>.bak`)은 개인 DB 파일군 정규식에 들지 않는다. `PreparedDbImports.sweepCompleted`는 여전히 검증된 완료 표식이 있는 입력만 보존 기간 뒤 정리하며, 표식 없는 완성본은 남긴다. 판정 실패와 삭제 실패는 각각 `FILE_STORAGE`의 `part_cleanup_scan_failed` / `part_cleanup_delete_failed`로 경로 없이 기록한다. 잔재는 공간만 차지하므로 이 부가 정리 실패로 저장을 막지 않는다. 한번 입장을 허용한 뒤에는 새 주인이 생길 수 있어 같은 프로세스에서 재시도하지 않고 다음 프로세스에서 다시 시도한다. iOS 저장 모듈과 DB 교환·검증 절차는 변경하지 않는다.

## Android 백업·기기 간 이전 차단 (2.8.0, 이슈 151)

2.8.0부터 Android 클라우드 백업과 기기 간 이전(스마트 스위치·D2D 등)으로 앱 자료가 새 폰으로 복사되지 않도록 전면 차단한다.

- `AndroidManifest.xml`에 `android:allowBackup="false"`, `android:dataExtractionRules="@xml/data_extraction_rules"`, `android:fullBackupContent="@xml/backup_rules"`를 함께 지정한다.
- `android/app/src/main/res/xml/data_extraction_rules.xml`(`<cloud-backup>`·`<device-transfer>`)과 `android/app/src/main/res/xml/backup_rules.xml`(`<full-backup-content>`) 모두에서 Android 백업 도메인 9개(`root`, `file`, `database`, `sharedpref`, `external`, `device_root`, `device_file`, `device_database`, `device_sharedpref`) 전체를 `path="."`로 제외한다. 두 XML 파일은 `tool/generate_transfer_exclusion.py`로 생성하고 검증한다.
- 이전 버전에서 기기 간 이전으로 옮겨 온 자료를 시작 시 판정하고 따로 옮겨 두던 자동 격리 기능(T2/T3)은 제거했다.
- 새 기기에서는 처음 설치한 앱처럼 빈 상태로 시작한다. 기존 신고 내역과 설정은 앱 안에서 서버 백업을 복원하거나 안전신문고에 다시 로그인해 재동기화해서 복구한다.
