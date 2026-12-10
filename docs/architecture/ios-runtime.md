# iOS 실행 경계 (phase 0)

기준: Flutter 3.47.5, 앱 2.7.0+213. iPhone·iPad 시뮬레이터용 빌드 설정이며 배포·서명 설정은 아니다.

## 빌드

```sh
export PATH="$HOME/.local/bin:$PATH"
flutter build ios --simulator --debug --build-name=2.7.0 --build-number=213
flutter build ios --debug --no-codesign --build-name=2.7.0 --build-number=213
```

`VERSION`은 2.7.0+213이지만 pubspec의 기본 버전은 2.2.0+42다. 직접 Flutter를 실행하면 기본 메타데이터를 쓰므로 위처럼 VERSION에 맞춘 빌드 인자를 넘긴다. VERSION·pubspec을 수정하지 않는다.

Flutter의 자동 이관을 보존한다: iOS 최소 15.0, SwiftPM 생성 패키지 연결, CocoaPods 미지원 플러그인용 Podfile·잠금 파일·xcconfig. 생성된 ephemeral 패키지·Pods 자체는 추적하지 않는다. 알림 권한은 `permission_handler_apple`의 `PERMISSION_NOTIFICATIONS=1`로 컴파일한다. 위치 권한은 기존 geolocator 경로다.

Implicit engine의 앱 채널 messenger는 `engineBridge.applicationRegistrar.messenger()`에서 가져온다. scene 연결 인자는 `UIScene.ConnectionOptions`다. Android 네이티브 코드는 이 설정과 무관하다.

## 아직 보장하지 않는 실행 경로

- `app_file_storage`의 비 Android 경로는 Linux용이다. `libc.so.6`, `statx`, Linux `struct flock`/OFD 상수를 쓴다. iOS에서 DB를 열거나 교체할 수 있다고 가정하지 않는다. DB 무결성 검사를 끄거나 잠금을 메모리 락으로 대체해서는 안 된다.
- Darwin용 저장 구현은 파일 식별의 no-follow 동작, open/fcntl의 arm64 가변인자 ABI, 독립 isolate/engine의 잠금 충돌, 디렉터리 fsync, 원자 교체·중단 복구를 함께 검증해야 한다. `DynamicLibrary.process()`로 바꾸는 것만으로는 충분하지 않다.
- `AuthSessionWriterLatch`는 Android만 허용한다. 커뮤니티 로그인 확정은 iOS에서 지원되지 않는다. 필수 인증 게이트를 우회하지 않는다.
- 기기 증명·캠페인 제어·네이티브 작업 예약·파일 내보내기·로컬 알림용 Android 채널 구현이 iOS에 없다. App Attest, 백그라운드 동기화, 알림 자동 수집 대안은 별도 설계 대상이다.
- 앱용 공식 API 식별정보는 Android 값/빈 기기 값이 남아 있다. iOS 공식 요청 규격이 정해지기 전에는 임의로 바꾸지 않는다.
- 커뮤니티 서버 공개 설정은 기존 `--dart-define` 주입 방식이다. 설정 없는 빌드의 로그인 전 화면 확인으로 카카오 로그인이 검증된 것은 아니다.

## 코드 대조 정정

- S1의 Darwin 파일 코어는 `packages/app_file_storage/native/sr_storage.c`이며 SDK가 stat/flock·open/fcntl ABI를 컴파일한다. root에서만 alias를 해소하고, 하위 경로는 no-follow openat으로 걷는다. opaque handle을 사용하며 OFD 3개 range, exclusive-create, fullfsync, renameat 및 directory fsync를 제공한다. 이 코어는 `app_file_storage`의 정적 CocoaPods 플러그인이 한 번만 링크하며, 최종 앱의 dead stripping에서 FFI export를 보존한다. 별도 native asset으로 중복 링크하지 않는다.
- `darwin_file_io.dart`는 같은 코어를 IO worker에서 호출하는 준비 단계 드라이버다. Mac은 명시적 dylib 경로, iOS는 process symbols를 사용한다. 기존 DatabaseStorage/DatabaseFiles/PosixIo의 dispatch는 그대로다. 이 드라이버만으로 DB를 열면 안 된다. 공용 owner coordinator·reservation/receipt·detach barrier·quarantine/첫 생성 검사·SQLite 생성 파일의 보호 속성까지 연결한 뒤 facade 선택을 바꿔야 한다.
- 네이티브 시험 재현: `sh packages/app_file_storage/native/test/run_host.sh`, 의존성 준비 후 `sh packages/app_file_storage/native/test/run_dart_host.sh`, boot된 Intel 시뮬레이터에서 `sh packages/app_file_storage/native/test/run_simulator.sh <UUID>`. simulator runner는 별도 실행 파일이므로 Flutter 제품 sandbox/engine/AOT 검증을 대신하지 않는다. iOS15 object compile도 최소 OS 실행을 증명하지 않는다.

- “공유 위치 인자 없으면 iPad에서 항상 크래시”라는 사전 조사와 달리 설치된 `share_plus 13.3.1`의 iOS 코드는 빈 origin에 화면 중앙 앵커를 제공한다. 앱 호출부에는 명시적 앵커가 없다. phase 0의 합성 텍스트 공유에서 iPad 시트 표시를 확인했다. 실제 파일과 호출 화면별 UX는 별도 확인한다.
- 두 로컬 플러그인의 iOS 선언 부재는 시뮬레이터 컴파일 자체를 막지 않는다. 실행 시 채널 공백과 Linux 경로가 문제다.
- Mac 호스트 저장 시험은 Linux 전용 `/proc/self/fd`, `libc.so.6`, 임시 경로의 심볼릭 링크 가정 때문에 실패할 수 있다. 이를 통과시키려고 제품 무결성 검사를 완화하지 않는다.

## S1a 제품 링크·보호 속성 경계

- iOS 플러그인의 `darwin/environment`는 OS의 Documents/Application Support 루트와 protected-data 가용성만 관찰한다. engine 등록 성공을 DB admission/close receipt로 취급하지 않는다. 수명 coordinator는 S1b 잔여다.
- 설치된 `sqflite_darwin 2.4.4`는 iOS에서 Documents를 `getDatabasesPath()`로 반환한다. 기존 앱 DB 경로를 Application Support로 조용히 옮기지 않는다. 기존 DB를 변경하지 않는 합성 IO 계약 fixture만 Application Support의 독립 임시 하위 디렉터리를 쓴다.
- C 코어는 iOS에서 root/open/mkdir의 checked FD에 보호등급 C(`CompleteUntilFirstUserAuthentication`)를 설정하고 읽어 확인한다. 설정 실패를 성공으로 반환하거나 생성 파일을 삭제하지 않는다. macOS에서는 이 보호 기능을 지원했다고 보고하지 않으며 조회는 ENOTSUP이다. iCloud 백업 제외는 결정하지 않았다.
- 이 경계는 shim이 연 파일의 보호 속성이다. SQLite VFS가 생성하는 WAL/SHM/journal의 보호·FULL/fullfsync 검증, 첫 unlock 전 admission, engine detach/receipt, 일반 PrivateFiles GC 차단은 별도로 연결해야 한다. facade dispatch가 Linux 상태인 동안 제품 DB 사용이 가능하다고 판정하지 않는다.
- 제품 sandbox에서의 링크·IO 계약: `flutter test --no-pub -d <simulator UUID> integration_test/ios_storage_core_test.dart`. 두 IO worker의 단일 C registry·OFD 충돌을 검사한다. 두 Flutter engine의 수명/회수 시험이나 release/AOT 시험은 아니다. 실기기 및 iOS15 실행 결과로 대체하지 않는다.

## S1a checked 파일 커널 (제품 admission 연결 전)

- `DatabaseFileOperations`는 기존 커널과 Darwin 커널의 바이트 작업 경계다. 기존 Android/Linux `DatabaseFileKernel`은 인터페이스 선언과 override 표시만 추가했으며 메서드 본문은 동일하다. `DurableFileIo`와 immutable `FileIdentity`는 FD를 노출하지 않는 하위 IO 경계다.
- `DarwinDatabaseFileKernel`은 canonical private root, 그 root를 pin한 worker, 작업 종료까지 lease를 유지하는 admission callback을 요구한다. hash도 checked FD에서 읽는다. 복사는 sibling exclusive staging·chunk write·FULLFSYNC·크기/해시·원본 inode 일치 확인 후 rename한다. journal v1 이름/JSON 직렬화는 유지한다. 실패한 staging/tmp는 복구 판단 전까지 보존한다.
- **제품 facade는 `StoragePlatform` factory에서 Darwin adapter와 커널을 선택한다.** process 공용 owner coordinator 및 family lease 검증이 아직 없어 mutable 파일 작업과 실제 DB open은 명시적으로 거절한다. read/hash/identity는 OS가 공급한 Documents/Application Support/temporary 루트 아래 checked FD로 처리한다. 미구현 lease를 성공으로 대체하거나 Linux 경로로 우회하지 않는다. 현재 `writeBytes`는 exclusive 생성만 허용하며 기존 파일 truncate 호환 정책은 미완료다. 재귀 삭제도 owned-tree 정책이 연결되기 전까지 거절한다. 이를 기존 facade의 완전한 대체물로 판정하지 않는다. root별 IO 선택·DB/temporary 간 사본·GC 경계도 플랫폼 adapter의 잔여다.
- worker 종료 시 대기 호출을 실패로 완료하고, close 결과가 EBUSY가 아니면 오류여도 소비된 handle을 worker 목록에서 제거한다. 이는 native owner receipt나 creator-exit SQLite close 증명이 아니다. 비정상 worker의 남은 C handle 정리는 coordinator/barrier 잔여다.
- host 재현은 기존 `run_dart_host.sh`가 worker 계약 다음에 `dart_kernel_contract.dart`를 실행한다. 제품 simulator는 `ios_storage_core_test.dart`의 두 번째 시험이 동일 kernel fixture를 실행한다. 이 fixture의 admission은 시험 전용이며 SQLite/교환 전수·engine 수명 검증을 대체하지 않는다.

- `DatabaseStorage`의 기존 coordinator 메시지는 플랫폼 adapter로 전달한다. Android는 같은 채널·payload·drain handler를 사용하며, Linux `_Slot`/`_LinuxLocks`는 `linux_storage_platform.dart`로 본문 그대로 이동했다. 기존 PosixIo와 파일 커널 본문은 변경하지 않았다. Linux의 명시적 recovery 채널 호출도 기존대로 남긴다.
- iOS `resolve`는 OS root의 alias만 canonical spelling으로 바꾸고 descendant traversal/앱 private root 이탈을 거절한다. 최종 파일 IO는 C의 no-follow 검사로 수행한다. root가 다른 copy는 아직 거절하며 독립 checked snapshot 복사를 연결해야 한다. first-unlock 관찰이 false일 때는 root worker 생성 전에 작업을 거절한다. 이 관찰은 S1b의 atomic admission/engine barrier를 대체하지 않는다.

## S5 파일 경계 — 코드 대조 정정

phase 0의 ‘파일 내보내기 Android 채널 공백’은 S5에서 대체한다. `PublicFileStorage`의 iOS 분기는 Application Support의 `exports/mysafetyreport`(시험 환경은 `mysafetyreport-staging`)에 완성된 명시적 사본만 게시한다. 파일 화면은 이 폴더와 기존 private 원본 JSON만 읽는다. live DB가 Documents에 있으므로 `UIFileSharingEnabled`·`LSSupportsOpeningDocumentsInPlace`는 켜지 않는다. 파일 앱 저장은 공유 시트의 사용자 선택으로 처리한다.

`IOSDocumentImport`는 외부 문서 URL의 security scope와 NSFileCoordinator 안에서 `IOSDocumentCopy`로 초기 사본을 만든다. 원본의 전후 dev/inode·길이·수정/변경 시각과 SHA-256, 사본의 길이·SHA-256·경로 식별을 비교한 뒤에만 반환한다. 파일이 바뀌거나 읽기/비교가 실패하면 사본을 버리고 재선택을 안내한다. iOS는 한 파일로 완성된 백업만 받는다. 부속 파일 존재/조회 실패, SQLite WAL 형식, 복수 선택은 거절한다. 서로 다른 시점의 DB 본체/부속 파일을 합치지 않는다. (2026-12-10 갱신: 설정의 로컬 파일 DB 백업·복원 UI와 `file_picker` 의존성, Dart 쪽 `com.fentanest.mysafetyreport/ios_documents` 호출은 3-a/3-b에서 제거했다. `packages/app_file_storage/ios/Classes/IOSDocumentImport.m` 네이티브 피커·채널 정리는 Mac mini iOS 후속 대상이다.)

초기 사본은 OS temporary의 `ios-document-import-v2/<UUID>/data/`에 둔다. 생성 표식과 `.lease`를 만들고 복사·확인창·Dart staging 동안 flock을 유지한다. 다음 plugin 등록 시 생성 표식이 확인되고 활성 lease가 없는 사본만 정리한다. 다른 engine/process의 진행 중 사본, 생성 표식이 없거나 불명확한 자료는 보존한다. 이전 v1의 표식 없는 scratch도 임의로 삭제하지 않는다. 이 임시 lease는 초기 문서 사본 전용이며 S1 live DB 잠금과 독립이다. 초기 사본 경로는 pending action에 저장하지 않고 prepared-imports의 새 사본만 넘긴다. prepared-imports/S1의 미확정 복구 자료·영속 잠금·완료 표식 정책은 바꾸지 않는다. 처리 완료/취소의 초기 사본은 네이티브 소유권 확인 후 정리하고, 백업 사본·파일 목록 DB 삭제는 기존 S1 exchange/DatabaseFiles 경로를 쓴다. 내보내기 중단의 준비 파일과 내부 lock 파일은 목록에서 숨긴다.

`share_plus 13.3.1`의 중앙 앵커 fallback은 그대로 존재하며, S5는 앱의 기존 파일 공유 호출에도 명시적 iOS 앵커를 준다. 화면 문맥이 없는 API는 화면 가운데의 비어 있지 않은 작은 rect를 쓴다. 첨부 preview는 기존 open_filex Darwin 구현을 유지한다. 시험 및 미확인 범위는 [S5 검증 기록](../reviews/2026-11-12-ios-s5-files.md)을 따른다.
