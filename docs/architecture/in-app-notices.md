# 앱 안 안내의 소유권과 표시 수명

## 코드 대조 정정

|내용|현재 코드|
|---|---|
|버튼 안내 만료|고정 Flutter3.47.5는 action이 있으면 persist 기본값이 true. 공통 factory와 커스텀 배너에 false를 명시한다.|
|SDK 대기열의 clear|Flutter는 지운 대기 controller의 closed를 완료하지 않는다. closed만으로 앱 큐를 진행시키면 영구 정지할 수 있다.|

## 소유자와 공개 API

`lib/widgets/sr_snack_bar.dart`만 SDK의 show/hide/remove/clearSnackBar를 호출한다.
`showSrSnack`/`showSrSnackOn`은 보통 문구, `showSrSnackBarOn`은 기존 native 제목·본문·버튼처럼 커스텀 SnackBar를 같은 소유 경로로 보낸다.
SDK SnackBarAction은 앱 callback 뒤에 SDK current를 자동으로 닫는다. 그래서 callback 도중 자기 handle을 닫거나 다음 오류를 보내면 SDK 인계를 callback 스택이 끝나는 microtask 경계까지 보류한다. SDK의 자동 닫기는 원래 항목에 적용되고 다음 오류/정보를 잘못 닫지 않는다. 시간 대기가 아니라 SDK 호출 순서를 지키는 경계다. action의 key/label/각 색상은 그대로 보존한다.

SDK controller 대신 `SrSnackHandle`을 반환한다. 화면 dispose/build 중의 close는 취소 의도를 즉시 기록하되 tree 순회와 SDK 변경은 프레임 끝에서 한다. `close()`는 그 항목만 닫으며, 아직 대기 중인 native 안내를 읽음 처리해도 다른 오류를 닫지 않는다. `closed`는 실제 앱 항목의 최종 완료 결과다.

`SafetyReportAppState`가 `SrSnackOwner` 하나를 보관한다. MaterialApp.builder의 가장 바깥 SrSnackHost가 현재 messenger를 연결하고 그 안에 기존 demo/ClientNoticeHost/CommunityAuthPrompt 분기를 합성한다. 테마·MediaQuery·Provider의 상속 위치는 바꾸지 않는다. owner는 messenger state가 교체되어도 유지되며, 읽지 못한 안내와 handle을 새 표시 대상으로 옮긴다. 앱 소유자 dispose는 수명의 종료다. 독립 앱이나 다음 시험으로 안내를 재방송하지 않는다.

Host 없이 기존 helper를 쓰는 화면·시험은 messenger별 독립 큐를 사용한다. 그 messenger 자체가 끝나면 큐 수명도 끝난다. messenger 교체를 견뎌야 하는 앱은 앱 State에 owner를 두고 host를 사용한다. 여러 Navigator가 같은 messenger를 공유할 때는 SDK가 원래 등록 Scaffold 각각에 그리되 논리 항목은 한 건이다. 중첩 messenger는 다른 소유 범위다.

## 순서와 완료

- 대기는 앱이 보관하고 SDK에는 한 번에 앱 항목 하나만 넘긴다. 오류·경고끼리는 FIFO, 정보보다 우선한다.
- `hideCurrent:true`는 기존의 명시 교체 계약이다. 이미 대기 중인 항목을 삭제하지 않고 새 안내 뒤에 둔다. 실제 동기화 뒤로가기·계정 상태·native 최신 안내는 강제 교체 대신 정보 교체 키를 쓴다.
- 정보 교체 키는 같은 흐름의 최신 한 건만 남긴다. 중요한 안내 뒤에서 기다릴 때는 같은 슬롯에서 바꾼다. 현재 정보 안내를 바꿀 때는 새 정보를 먼저 보여 주되 나머지 항목 사이의 순서는 보존한다.
- 정보의 `isInfoRelevant`가 표시 직전 false면 생략한다. 동기화 안내는 원래 화면·동기화 상태, 계정 안내는 noticeSerial/phase/문구를 확인한다.
- 그 notice의 추적된 action callback, 실제 scene에 나왔던 notice의 swipe/dismiss, 앱 handle의 명시 close, 정상 표시 뒤 duration 만료는 완료다. 이를 다시 넣지 않는다. SDK의 닫기 사유 열거값만으로 아직 그려지지 않은 다른 오류를 사용자가 확인했다고 치지 않는다.
- **오류·경고에 밀린 일반 안내는 오류 뒤에 다시 보인다**(2026-11-13, 앞선 "밀리면 끝난다" 규칙을 바꿈). 오류가 오면 떠 있던 안내를 SDK에서 거두고 오류 줄 바로 뒤, 다른 대기 안내 앞에 되돌려 놓는다. 다시 보일 때는 지정 시간에서 이미 본 시간을 뺀 나머지만 보인다. 다시 보이지 않는 경우: 이미 지정 시간을 다 본 안내, 그 사이 같은 키로 새 안내가 와서 바뀐 옛 안내, `close()`로 닫힌 안내, 버튼을 눌러 확인한 안내(`actionInvoked`), SDK가 이미 끝냈거나 닫는 중인 안내(닫힘 결과가 도착했거나 SnackBar 애니메이션이 reverse/dismissed), `isInfoRelevant`가 false인 안내(주인 화면이 없어졌다는 판단은 이 콜백이나 소유자의 `close()`가 있을 때만 성립한다. 키·콜백·close가 없는 일반 안내의 원래 화면을 모듈이 스스로 추적하지는 않는다), 명시 교체(`hideCurrent`)로 밀린 안내. 이 항목을 되돌리려면 `_Attempt.replayInfo` 설정 두 곳(`add`, `_observe`)과 `_replaysInfo`를 없앤다.
- 외부 hide/remove/clear나 표시 대상 소실로 오류·경고가 일찍 지워졌으면 같은 객체 한 건만 다시 넣는다. '보았다'의 기준은 임의 유예시간이 아니라 그 안내에 지정된 duration 전체다. Offstage가 아닌 실제 렌더 Scaffold에 완전히 펼쳐진 marker가 foreground에 붙어 있던 시간만 누적한다. 시간은 프레임이 없어도 흐르고 시스템 시각 보정에 영향받지 않는 `dart:core` `Stopwatch`(프로세스 하나, 시험은 `debugSrSnackElapsed`로 가짜 시간에 연결) 하나로 `visibleSince`와 "지금"을 함께 읽는다. 프레임 시각은 "이 프레임에 합성됐다"는 식별에만 쓴다. 다시 넘길 때는 지정 시간에서 이미 누적한 노출을 뺀 나머지만 SDK에 준다. pause·미표시 구간은 세지 않는다. Scaffold 자체가 없는 구간은 정보도 넘기지 않고 기다리며, 이미 넘겼던 안내도 돌아온 표시 대상에서 유효성을 다시 확인한다.

- 앱이 resumed 상태를 벗어나면 현재 표시를 SDK에서 거둬 타이머를 멈추고, 복귀 뒤 표시 우선순위에 따라 남은 시간만큼 보인다. 중단된 일반 안내도 기존 교체나 닫기 요청의 대상이다. 이미 닫히기 시작한 일반 안내는 원래 종료 사유로 끝난다. 계속 표시하도록 설정한 안내는 action과 닫기 동작을 유지한다.

## closed 외의 실제 관측

SnackBar.content에 크기·제약을 그대로 전달하는 작은 RenderProxyBox marker를 둔다. marker 자신이 paint 호출을 기록한다. marker는 한 개의 repaint boundary/OffsetLayer를 사용하고, 공개 Layer.addCompositionCallback으로 그 layer가 실제 scene에 합성되거나 분리된 프레임을 기록한다. 이 API는 조상이 addRetained로 재사용되어 paint가 다시 불리지 않아도 합성 callback을 보장한다. 따라서 “이번에 paint가 안 불렸다”만으로 숨김이라고 오인하지 않는다. Opacity0/빈 clip/첫 paint 없음/현재 scene 합성 없음은 표시 증거가 아니다.

SnackBar는 Flutter가 `Hero`로 싸기 때문에 화면 전환 중에는 marker가 Overlay 비행 쪽에서 다시 만들어져 SnackBar 조상이 없다. SDK 펼침 애니메이션은 SnackBar 하나에 컨트롤러 하나이므로, 조상에서 읽은 값을 시도(attempt)가 쥐고 있다가 비행 중 marker가 같은 애니메이션을 읽는다. 이 경우에도 paint·합성 증거는 그대로 요구하므로 다른 route가 실제로 가리면 세지 않는다.

노출 시간에 쓰는 함수는 `_hasDisplayEvidence` 하나다: foreground이고, marker 자신의 paint 사실·현재 프레임의 scene 합성·SDK 펼침 완료가 함께 있어야 true다. `closed` 하나나 바깥 tree의 예측만으로 보았다고 세지 않는다. SDK private queue/State·debug 전용 API에 접근하지 않고, 자체 RenderProxyBox의 보호된 layer와 공개 Layer 속성만 사용한다.

SDK에 넘기기 전에는 아직 그 marker가 없으므로 사전 검사가 별도로 필요하다. 해당 messenger 아래 Scaffold/SDK SnackBar를 조사하며 공개 RenderObject.paintsChild·빈 clip·Overlay의 onstage 직계 자식(visitChildrenForSemantics)을 사용한다. 일반 ExcludeSemantics 하위 방문을 시야 판정으로 쓰지 않는다. 이 사전 검사는 SDK에 넘길 수 있는지에만 쓰며 보였음을 인정하는 근거가 아니다. route.isCurrent는 사용하지 않는다. 비불투명 대화상자 아래 Scaffold가 계속 그려지면 기존 SDK처럼 오류를 바로 표시한다.

|상태|`_hasDisplayEvidence`의 공통 기준|처리|
|---|---|---|
|비불투명 dialog 아래 Scaffold가 그려짐|marker paint + cached/새 layer의 현재 scene 합성 + foreground + 펼침 완료|바로 안내, 지정 시간 뒤 완료|
|opaque route 아래 retained Scaffold|marker layer가 실제 scene에서 빠짐(사전 검사도 onstage 대상 없음)|노출로 세지 않고 보존, 그릴 대상 복귀 뒤 표시|
|그릴 Scaffold 자체가 없음|marker/paint 증거 없음, 사전 검사 실패|SDK에 넘기지 않고 대기|
|앱 일시 정지|foreground=false이므로 layer가 남아 있어도 false|관측 프레임을 만들지 않고 보존, resume 때 다시 확인|
|사전 검사가 틀려 그릴 수 있다고 했지만 paint를 억제함|실제 paint/scene 증거가 없어 false|오류를 완료로 처리하지 않고 같은 한 건을 대기에 보존|

마지막 경우처럼 SDK가 완전히 펼쳤다고 해도 직접 증거가 없으면 그 표면은 미입증 상태다. 같은 표면으로 즉시 반복 재시도하지 않고 UI 구성/geometry·새 앱 입력·owner 재연결·resume에만 재확인한다. 이 조건은 시간 상한이 아니다. 불변 UI에서 자동 프레임/타이머 루프를 만들지 않고, 실제로 보이지 않은 오류를 완료로 치지 않기 위한 fail-closed 처리다. 고장 주입 회귀는 paint를 안 하면서 paintsChild는 true인 RenderProxyBox를 사용해 20초 뒤에도 미완료/보존/유휴 프레임 없음, 실제 paint 복귀 뒤 정상 표시·만료를 확인한다.

넘긴 marker와 SDK SnackBar가 실제 tree에서 모두 사라졌는지도 프레임 끝에 확인한다. SDK가 지운 대기 항목의 closed를 끝내지 않아도 소실을 알 수 있다. 이전 messenger나 앱이 제거한 시도의 marker는 퇴역 token으로 구분한다. 외부 SDK 배너를 우리 handle인 것처럼 닫지 않는다.

프레임 관측은 취소 가능한 scheduleFrameCallback(scheduleNewFrame:false) 한 건이 자연 발생 프레임에서 post-frame 검사를 거는 방식이다. 상시 persistent callback·관측용 timer·새 프레임 요청은 없다. 항목이 비면 예약 ID와 lifecycle observer를 정리한다. 현재 프레임에 이미 들어간 post-frame callback은 그 프레임에서 한 번 끝나며 다시 등록하지 않는다. marker의 합성 callback도 RenderObject.dispose에서 제거한다. 실제로 그릴 Scaffold가 없거나 배경일 때 SDK 표시를 반복하지 않는다. 다른 UI 프레임이 예약돼 있다는 이유만으로 표시를 미루지는 않는다(기존 한 pump 표시 계약 보존).

실제 DbExportLocation 저장 위치 dialog의 파일 열기·공유 실패는 dialog를 닫기 전 바로 보여야 하며 지정4초 뒤 종료된다. AlertDialog 자체 영역과 SnackBar 문구의 렌더 영역도 겹치지 않음을 검증한다.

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

실제 DbExportLocation 저장 위치 대화상자의 파일 열기·공유 실패는 대화상자를 닫기 전 바로 보여야 하며, 지정4초 뒤 종료된다. AlertDialog 자체 영역과 SnackBar 문구의 렌더 영역도 겹치지 않음을 검증한다.

회귀: 원래 DIRECT→INFO1→외부 clear→ERROR-LATER, 외부 clear/hide/remove 복구, messenger 교체, Scaffold 없는 route/dialog, 배경 복귀, 사용자 닫기/만료 종료, 중복 한 건, 유휴 callback0와 hasScheduledFrame=false, 중첩 messenger/두 Navigator, native 읽음 handle, 기존 theme 바이트 동일.
