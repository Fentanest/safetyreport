// 계정 변경 재작성(D213)용 가짜 SharedScope 판정기.
//
// 제품 strict reader(CONTROL `303057b2`)는 이 트리에 없다(통합 때 연결).
// 시험은 이 가짜로 세션 판독·선택·활동을 주입하고, `readLocal`은 제품 정본
// (`LocalDbService.readLocalSharedEvidence`)을 그대로 쓴다.
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/local_db_service.dart';

/// 주입된 판독값을 그대로 돌려주는 strict 세션 판독기 가짜.
///
/// `handler`가 있으면 호출마다 새로 판독하고(도중 변경 재현용),
/// 없으면 고정 `inspection`을 돌려준다. `throwOnRead`는 보안 저장소
/// 읽기 실패를 재현한다(assessment가 unavailable으로 닫아야 한다).
class FakeStrictSessionReader implements SharedScopeSessionReader {
  FakeStrictSessionReader({this.handler});

  Future<SharedSessionInspection> Function()? handler;
  SharedSessionInspection inspection = SharedSessionInspection(
    kind: SharedSessionKind.absent,
    sourceStamp: 'fake-absent-1',
  );
  bool throwOnRead = false;
  int calls = 0;

  @override
  Future<SharedSessionInspection> inspectSharedSessionStrict() async {
    calls++;
    if (throwOnRead) throw Exception('fake secure read failure');
    final read = handler;
    if (read != null) return read();
    return inspection;
  }
}

/// `prepareOfficialAccountChange`의 `scopeReader`에 넘길 팩터리.
///
/// 기본값: 세션 없음 + 실제 `readLocal` + 선택·활동 없음. 커뮤니티 판정은
/// 실제 store를 읽으므로 SQL 쪽 잔재(auth row·context)는 시험이 직접 만든다.
SharedScopeReader Function(CommunityStore) fakeScopeReader({
  FakeStrictSessionReader? sessions,
  Future<SharedLocalEvidence> Function()? readLocal,
  Future<SharedSelectionEvidence> Function()? readSelection,
  Future<SharedOwnedActivity> Function()? readOwnedActivity,
}) {
  final strict = sessions ?? FakeStrictSessionReader();
  return (CommunityStore store) => SharedScopeReader(
    store: store,
    sessions: strict,
    readLocal: readLocal ?? LocalDbService.readLocalSharedEvidence,
    readSelection:
        readSelection ??
        () async => const SharedSelectionEvidence(
          mayQueryServer: false,
          hadValidConsent: false,
        ),
    readOwnedActivity:
        readOwnedActivity ?? () async => SharedOwnedActivity.none,
  );
}

/// 낡은 세션 JSON에 해당하는 검사값(legacy kind + 소유자 표식).
SharedSessionInspection legacyInspection({
  required String sourceStamp,
  String? ownerId,
  String? loginInstance,
}) => SharedSessionInspection(
  kind: SharedSessionKind.legacy,
  sourceStamp: sourceStamp,
  ownerId: ownerId,
  loginInstance: loginInstance,
);

/// 정상 세션에 해당하는 검사값(usable kind).
SharedSessionInspection usableInspection({
  required String sourceStamp,
  required String ownerId,
  required String loginInstance,
  String? kakaoMemberId,
}) => SharedSessionInspection(
  kind: SharedSessionKind.usable,
  sourceStamp: sourceStamp,
  ownerId: ownerId,
  loginInstance: loginInstance,
  kakaoMemberId: kakaoMemberId,
);
