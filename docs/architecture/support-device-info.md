# 문의 양식의 플랫폼·기기 정보 계약

## 코드 대조 정정

설정의 플랫폼 줄은 `SupportDeviceInfo.platformLabel()`로 실제 Flutter target platform을 표시한다. 설정의 버그 제보 및 계정 전환 오류의 문의 버튼은 공용 `SupportDeviceInfo.read()`를 기다린 뒤 공개 GitHub 양식 주소를 조립한다. Android 고정값이나 `Android / iOS` 목록을 현재 기기 값으로 쓰지 않는다.

## Dart·Android 현재 구현

`lib/services/support_device_info.dart`는 OS 종류와 native 응답의 문자열 `release`·`model`만 읽는다. `lib/services/support_links.dart`는 platform을 정확한 `Android`/`iOS` 보기로, os-version을 `Android 15`/`iOS 18.1`처럼 조립하고 device-model을 넘긴다. 이름·식별자 등 다른 반환 필드는 읽지 않는다.

- 채널: `com.fentanest.mysafetyreport/permissions`
- 메서드: `getDeviceModel`
- 인자: 없음
- 반환: `Map<String,String>` 예 `{"release":"18.1","model":"iPhone12,1"}`
- Android: 기존 MainActivity가 `Build.VERSION.RELEASE`·`Build.MODEL`을 반환한다.
- 없음/실패: MissingPlugin/null은 미구현으로, PlatformException/형식 오류는 진단 후 값 없는 정보로 취급한다. 실제 platform은 유지하고 없는 OS·모델 쿼리 칸은 생략한다. 사용자가 양식에서 적는다. Android 값·Darwin 커널·기기 이름으로 대신 채우지 않는다.

## iOS native 구현

AppDelegate의 기존 엔진 등록에서 permissions 채널의 getDeviceModel을 처리한다. release는 UIDevice.current.systemVersion, 실기기 model은 uname().machine이다. Simulator는 SIMULATOR_MODEL_IDENTIFIER가 iPhone/iPad 기종일 때만 model을 돌려주며, 없으면 model 키를 생략한다. 호스트 CPU를 대신 쓰지 않는다. 기종 조회 실패도 빈 문자열로 덮지 않고 키를 생략한다. Android와 같은 두 항목만 제공하며 개인 이름·식별자는 없다. 실기기 검증은 미뤄 둔 시험 목록에 남긴다.

기존 Flutter 채널 등록 위치에서 위 메서드를 처리한다. `UIDevice.current.systemVersion`을 release에, `uname().machine`의 실제 하드웨어 종류 문자열을 model에 넣는다. 검증된 대응표가 있으면 `iPhone 11` 같은 모델명을 사용할 수 있지만 모르는 새 기종은 실제 machine 문자열을 유지한다. Simulator는 실제 simulator model identifier를 확인하거나 model을 비운다. Mac 호스트를 iPhone으로 표시하지 않는다.

공개 게시판이므로 `UIDevice.current.name`(개인이 붙인 이름), identifierForVendor, AndroidId, 일련번호, 계정·연락처 등은 조회·전송하지 않는다. 이 설계에는 새 권한이나 개인정보용 Info.plist 항목이 필요하지 않다.

Mac에서 iPhone/iPad 각각 실제 OS·모델 및 채널 미구현/없음 동작을 확인한다. Linux 시험에서 보인 iOS 분기는 native 실기기 검증으로 세지 않는다.

## 공개 양식과 다른 문의

버그 양식의 id는 platform/os-version/device-model/app-version이며 platform 보기 글자는 Android/iOS와 정확히 일치해야 한다. 공개 레포 로컬 커밋 ca40d6ccd0214b2495276e21bf033cf9a10d3307에 iOS 설명·예시와 개인 기기 이름/일련번호 제외 문구를 준비했다(push 없음).

`OwnershipInquiryLink.fromSummary`는 inquiry-id/app-version/masked-summary만 사용한다. ownership-conflict/delete-shared-reports/question/feature_request 양식에는 기기 칸이 없어 공유 요약 JSON이나 추가 개인정보 필드를 만들지 않았다.

시험은 Android/iOS의 플랫폼 행과 실제 제보 버튼 쿼리, 미구현 iOS의 빈 OS·모델, 반환값에 이름·식별자가 있어도 주소에 들어가지 않는 것을 검증한다.
