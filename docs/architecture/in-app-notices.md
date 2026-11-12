# 앱 안 안내의 소유권과 표시 수명

## 코드 대조 정정

|내용|현재 코드|
|---|---|
|버튼 안내 만료|고정 Flutter3.47.5는 action이 있으면 persist 기본값이 true. 공통 factory와 커스텀 배너에 false를 명시한다.|
|SDK 대기열의 clear|Flutter는 지운 대기 controller의 closed를 완료하지 않는다. closed만으로 앱 큐를 진행시키면 영구 정지할 수 있다.|

## 소유자와 공개 API

`lib/widgets/sr_snack_bar.dart`만 SDK의 show/hide/remove/clearSnackBar를 호출한다.
`showSrSnack`/`showSrSnackOn`은 보통 문구, `showSrSnackBarOn`은 기존 native 제목·본문·버튼처럼 커스텀 SnackBar를 같은 소유 경로로 보낸다.
SDK controller 대신 `SrSnackHandle`을 반환한다. 화면 dispose/build 중의 close는 취소 의도를 즉시 기록하되 tree 순회와 SDK 변경은 프레임 끝에서 한다. `close()`는 그 항목만 닫으며, 아직 대기 중인 native 안내를 읽음 처리해도 다른 오류를 닫지 않는다. `closed`는 실제 앱 항목의 최종 완료 결과다.

`SafetyReportAppState`가 `SrSnackOwner` 하나를 보관한다. MaterialApp.builder의 가장 바깥 SrSnackHost가 현재 messenger를 연결하고 그 안에 기존 demo/ClientNoticeHost/CommunityAuthPrompt 분기를 합성한다. 테마·MediaQuery·Provider의 상속 위치는 바꾸지 않는다. owner는 messenger state가 교체되어도 유지되며, 읽지 못한 안내와 handle을 새 표시 대상으로 옮긴다. 앱 소유자 dispose는 수명의 종료다. 독립 앱이나 다음 시험으로 안내를 재방송하지 않는다.

Host 없이 기존 helper를 쓰는 화면·시험은 messenger별 독립 큐를 사용한다. 그 messenger 자체가 끝나면 큐 수명도 끝난다. messenger 교체를 견뎌야 하는 앱은 앱 State에 owner를 두고 host를 사용한다. 여러 Navigator가 같은 messenger를 공유할 때는 SDK가 원래 등록 Scaffold 각각에 그리되 논리 항목은 한 건이다. 중첩 messenger는 다른 소유 범위다.

## 순서와 완료

- 대기는 앱이 보관하고 SDK에는 한 번에 앱 항목 하나만 넘긴다. 오류·경고끼리는 FIFO, 정보보다 우선한다.
- `hideCurrent:true`는 기존의 명시 교체 계약이다. 이미 대기 중인 항목을 삭제하지 않고 새 안내 뒤에 둔다. 실제 동기화 뒤로가기·계정 상태·native 최신 안내는 강제 교체 대신 정보 교체 키를 쓴다.
- 정보 교체 키는 같은 흐름의 최신 한 건만 남긴다. 중요한 안내 뒤에서 기다릴 때는 같은 슬롯에서 바꾼다. 현재 정보 안내를 바꿀 때는 새 정보를 먼저 보여 주되 나머지 항목 사이의 순서는 보존한다.
- 정보의 `isInfoRelevant`가 표시 직전 false면 생략한다. 동기화 안내는 원래 화면·동기화 상태, 계정 안내는 noticeSerial/phase/문구를 확인한다.
- 사용자 action/swipe/dismiss, 앱 handle의 명시 close, 정상 표시 뒤 duration 만료는 완료다. 이를 다시 넣지 않는다.
- 외부 hide/remove/clear나 표시 대상 소실로 오류·경고가 일찍 지워졌으면 같은 객체 한 건만 다시 넣는다. '보았다'의 기준은 임의 유예시간이 아니라 그 안내에 지정된 duration 전체다. 현재 route의 Scaffold에 완전히 펼쳐진 marker가 foreground에 붙어 있던 프레임 시간만 누적한다. pause·미표시 구간은 세지 않는다. Scaffold 자체가 없는 구간은 정보도 넘기지 않고 기다리며, 이미 넘겼던 안내도 돌아온 표시 대상에서 유효성을 다시 확인한다.

## closed 외의 실제 관측

SnackBar.content에 레이아웃을 만들지 않는 marker를 붙인다. 관측은 해당 messenger 아래의 활성 Scaffold/SnackBar/marker에 한정하며 Offstage·현재가 아닌 route·중첩 messenger는 제외한다. 앱이 이미 제거한 시도나 이전 messenger에 남아 있는 marker는 퇴역 token으로 구분해 외부 배너로 오인하지 않는다. SDK private queue나 private State에는 접근하지 않는다.

`closed` 결과와 함께, 넘긴 marker와 SDK SnackBar가 실제 tree에서 모두 사라졌는지를 프레임 끝에 확인한다. 지워진 SDK 대기 항목의 closed가 영영 끝나지 않아도 이 소실을 알 수 있다. 아직 보이는 외부 SDK 배너는 우리 handle인 것처럼 닫지 않는다. 그 외부 배너 뒤에 SDK 대기 중이던 앱 항목도 표시 정체성이나 실제 소실이 관측될 때 처리한다.

관측은 취소 가능한 `scheduleFrameCallback(scheduleNewFrame:false)` 한 건이 자연 발생 프레임에서 post-frame 검사를 거는 방식이다. 상시 persistent callback·관측용 timer·새 프레임 요청을 사용하지 않는다. 항목이 비면 callback ID와 lifecycle observer를 정리한다. 현재 프레임에 이미 들어간 post-frame callback은 그 프레임에서 한 번 끝나며 다시 등록하지 않는다. Scaffold가 없거나 배경에 있으면 SDK 표시를 반복하지 않는다. 예약된 다른 UI 프레임이 있다는 이유만으로 안내를 미루지는 않는다(기존 한 pump 표시 계약 보존).

## 직접 호출 이관의 보존표

줄 번호는 검수 고정55305b80 기준이다.

|호출부|기존|공통 소유 이관 뒤|
|---|---|---|
|main.dart:1716/1718 native|전체 SDK queue clear 후 제목·본문, 4초, persist:false, 상세/알림 버튼; controller로 읽음 닫기|같은 내용·4초·버튼을 custom API에 전달. native-notification 키로 최신 한 건, 다른 오류·경고는 보존. SrSnackHandle로 그 항목만 읽음 닫기(대기 중 포함).|
|report_map_screen.dart:314/373/437 위치 설정 안내|공통 정보4초, 위치/권한 설정 버튼|기존 공통 경로와 시간·버튼 유지.|
|report_map_screen.dart:1277 브라우저 실패|SDK 기본 모양·4초·버튼 없음|기존 SnackBar 모양/문구/4초 그대로 custom API, 중요도는 오류로 분류하여 정보 뒤로 밀리지 않음.|
|community_rebuild_screen.dart:155|완료 문구·4초·버튼 없음, onDone 호출|같은 문구·4초·콜백 순서 유지, 공통 정보 큐.|
|settings_screen.dart:866 staging|합성 자료 안내·4초·버튼 없음|같은 문구·4초 공통 정보 큐.|
|report_detail_sheet.dart:116|상세 진입 때 현재 SDK 안내 숨김|정보만 공통 hide, 읽음 native는 기존 history 관찰자가 정확한 handle로 닫음. 오류·경고는 지우지 않음.|
|report_detail_sheet.dart:761/776|외부 파일 열기 완료/실패 때 진행 안내 숨김|현재 정보 진행 안내만 숨기고 뒤 오류는 공통 중요도 순서에 보존.|
|duplicate_group_detail_sheet.dart:27|중복군 읽음·상세 진입 때 현재 안내 숨김|정보만 숨김, 읽음 native는 정확한 handle로 닫음. 오류·경고 보존.|
|file_browser_screen.dart:554/563|다운로드 성공/실패 때 진행 안내 숨김|정보 진행 안내만 숨김, 저장 위치 버튼·오류 문구는 기존 동작 유지.|

`test/tool/snack_bar_ownership_test.dart`는 lib의 SDK 직접 조작이 이 모듈 밖에 다시 생기면 실패한다. `origin/dev` 검수 기준4bcf9de1의 report_detail_sheet.dart:119/766/781에도 직접 hide가 있다. 이 브랜치 구현에 합치지 않고 목록으로 남기며, dev 병합 담당자가 공통 정보 숨김으로 맞춘다.

회귀: 원래 DIRECT→INFO1→외부 clear→ERROR-LATER, 외부 clear/hide/remove 복구, messenger 교체, Scaffold 없는 route/dialog, 배경 복귀, 사용자 닫기/만료 종료, 중복 한 건, 유휴 callback0와 hasScheduledFrame=false, 중첩 messenger/두 Navigator, native 읽음 handle, 기존 theme 바이트 동일.
