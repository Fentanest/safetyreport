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

앱 내부 원본은 `getApplicationSupportDirectory()/raw_details`에 그대로 둔다. 파일 관리의 기본 공용 위치는 `Documents/mysafetyreport/`, 시험 환경은 `Documents/mysafetyreport-staging/`이다. 기존 Download 폴더도 목록에 함께 보인다. 읽기만 하는 파일 목록은 폴더를 만들거나 다른 폴더를 선택하지 않는다. `.app-file-storage`는 모듈의 임시·잠금 자료이며 사용자 파일 목록에서 제외한다.

## 내부 파일

`PrivateFiles.writeText`, `writeBytes`, `copy`, `ensureDirectory`, `createTemp`, `remove`를 사용한다. Android는 모듈의 native 구현이 앱 files/cache/noBackup 루트와 대상을 모두 canonical 경로로 바꿔 포함 여부를 검사한다. OS가 제공한 루트 자체나 그 위의 별칭/링크는 허용하고, 그 루트 아래 구성 요소는 lstat으로 확인해 링크를 거절한다. 복사·원자적 쓰기·재귀 삭제·공용 저장도 같은 검사기를 사용한다. 재귀 삭제에서 하위 링크는 링크 자체만 지우고 연결된 자료를 따라가지 않는다. 공용 저장 경로를 내부 API로 넘기면 거절한다. Dart VM 시험에서는 같은 API의 파일 구현을 사용한다.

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

A단계에서는 나머지 파일 쓰기를 완료했다고 주장하지 않는다. 정확한 잔여 호출은 `tool/file_storage/temporary_writers.json`에 단계·심볼·호출 코드 해시·허용 횟수·이유로 기록한다.

- B: 자동 CSV, HTTP/첨부 캐시 stream, raw 공유 임시 사본, 재시도 의도 파일, 일반 cache 청소·파일 삭제 등의 이관.
- C: SQLite 파일 교체·복구·일관 snapshot의 파일 조작, native journal·sequence·설치 ID·process lock·attestation 패키지 이관. C 전용 계획과 Astra 검토 전까지 기존 형식·잠금 inode·단조 sequence를 바꾸지 않는다.
- `PublicFileStorage.legacyPublicDirectory`는 남은 B/C에서 폴더 생성이 갑자기 사라지는 회귀를 막기 위한 임시 경계다. 기존 Documents 생성만 유지하고 Download 자동 대체를 제거했다. 호출은 AppStoragePaths의 정확한 두 심볼만 임시 허용한다. **A단계 저장이나 읽기 목록에는 사용하지 않으며 새 기능에서 호출하면 경계 시험에 실패한다.** B/C가 끝나면 API와 예외를 함께 제거한다.
- SQLite 엔진의 row/transaction/DB/WAL 쓰기는 엔진에 맡긴다. 엔진 예외를 근거로 앱 코드의 File.copy/rename을 허용하지 않는다. 외부 플러그인 내부 구현은 검사 범위 밖이며, 자체 패키지 src/main은 검사 대상이다.

## 우회 방지와 검증

`test/tool/file_write_boundary_test.dart`가 product `lib/`와 자체 패키지를 검사한다. Dart는 analyzer의 resolved AST로 File/Directory/IOSink/RandomAccessFile 쓰기, alias·cascade·메서드 tear-off, FilePicker 저장을 검사한다. 네트워크 request/response sink는 파일 쓰기로 세지 않는다. Kotlin/Java는 native IO 호출의 정확한 코드 fingerprint를 검사한다. 모듈 폴더만 구현 경계로 인정하며, B/C 예외는 파일 전체나 wildcard가 될 수 없다. 같은 허용 호출을 하나 더 복사해도 횟수가 달라져 실패한다. 사라진 예외도 오류다.

독립 검사 명령은 `dart tool/check_file_write_boundary.dart`이다. 전체 Flutter 시험에도 같은 검사를 포함한다. 미래에 새로운 primitive/새 native 문법을 사용하려면 scanner와 mutant 시험을 함께 보강한다. 이는 보안 sandbox가 아니라 검토 누락 방지 장치다.

새 저장 기능은 내용 생성만 기존 업무 서비스에 두고 모듈 API를 고른다. 저장 위치·충돌·취소·백그라운드·정리 실패를 명시하고, 실제 성공한 이름과 위치만 안내한다. API 28/29/33 분기·사용자 선택·기존 데이터 보존을 확인한 뒤 검수한다.
