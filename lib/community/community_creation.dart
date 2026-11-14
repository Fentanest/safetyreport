// 공유 저장소의 최초 생성 기록(creation receipt).
//
// 계약 optlink-4 R1: 모든 실제 생성 경로(연동 선택 전의 main·runPersonal 포함)는
// 하나의 공통 creator 경계를 지나 "이 저장소를 누가·어느 작업으로 처음 만들었는가"의
// 원 기록을 남긴다. 이 파일은 CommunityStore의 part이며 OWNER만 고친다.
//
// 규칙(원인 수리 원칙 — 우회·덮기 금지):
// - receipt는 파일이 실제로 처음 만들어질 때, 같은 단계 SQL 트랜잭션 안에서만
//   기록한다. 이미 있던 파일을 열거나 마이그레이션하면서 사후에 붙이지 않는다.
// - 먼저 기록된 receipt는 절대 덮어쓰지 않는다. 두 실행이 동시에 처음 만들기를
//   시도하면 먼저 커밋된 쪽이 남는다.
// - receipt 없음(absent)은 "이번 creator 버전 이전 파일"의 증거 후보이지,
//   손상·읽기 실패(unreadable)와 같은 값이 아니다. 읽지 못한 것을 없음으로
//   치환하지 않는다(D225).
part of 'community_store.dart';

/// 저장소를 처음 만드는 주체·작업의 기술자.
///
/// 호출자(FLOW의 main·개인 동기화 진입·백그라운드 등)가 실제 값을 넘긴다.
/// 넘기지 않으면 [CommunityCreation.unspecified] — 그래도 "creator 버전의
/// 코드가 처음 만들었다"는 사실은 남는다. 어휘(어떤 문자열이 오는지)의 검증은
/// CONTROL의 private encoder 몫이며, 여기서는 모양만 고정한다.
final class CommunityCreation {
  const CommunityCreation({required this.creator, required this.operation});

  /// 호출자가 아직 creator를 배선하지 않았을 때의 기본값.
  /// "모름"이지 "없음"이 아니다 — receipt 자체는 현재 세대 생성을 증명한다.
  const CommunityCreation.unspecified()
    : creator = 'unspecified',
      operation = 'unspecified';

  /// 이 저장소를 처음 만든 주체(예: 진입 경로 이름). 빈 문자열 금지.
  final String creator;

  /// 처음 만들기를 일으킨 작업(예: 연동 선택 전 개인 부팅). 빈 문자열 금지.
  final String operation;

  Map<String, String> toMap() => {'creator': creator, 'operation': operation};
}

/// `meta.creation_receipt`에 남는 원 기록 1행의 JSON 모양.
final class CommunityCreationReceipt {
  const CommunityCreationReceipt({
    required this.creator,
    required this.operation,
    required this.createdAt,
  });

  final String creator;
  final String operation;

  /// 이 receipt를 기록한 시각(isoUtc). 순서 판정이 아니라 lineage용이다.
  final String createdAt;

  /// 저장된 JSON을 읽는다. 파손·형식 위반이면 null(호출자는 unreadable로 보고).
  static CommunityCreationReceipt? parse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final creator = decoded['v'] == 1 ? decoded['creator'] : null;
      final operation = decoded['v'] == 1 ? decoded['operation'] : null;
      final createdAt = decoded['v'] == 1 ? decoded['created_at'] : null;
      if (creator is! String ||
          creator.isEmpty ||
          operation is! String ||
          operation.isEmpty ||
          createdAt is! String ||
          createdAt.isEmpty) {
        return null;
      }
      return CommunityCreationReceipt(
        creator: creator,
        operation: operation,
        createdAt: createdAt,
      );
    } catch (_) {
      return null;
    }
  }

  Map<String, Object?> toValues() => {
    'creator': creator,
    'operation': operation,
    'created_at': createdAt,
  };
}

/// genesis 트랜잭션 안에서 호출한다. 이미 receipt가 있으면 손대지 않는다.
Future<void> writeCreationReceiptOnce(
  Transaction tx,
  CommunityCreation creation,
) async {
  final existing = await tx.query(
    'meta',
    columns: ['value'],
    where: 'key = ?',
    whereArgs: ['creation_receipt'],
  );
  if (existing.isNotEmpty) return;
  if (creation.creator.isEmpty || creation.operation.isEmpty) return;
  await tx.insert('meta', {
    'key': 'creation_receipt',
    'value': jsonEncode({
      'v': 1,
      'creator': creation.creator,
      'operation': creation.operation,
      'created_at': isoUtc(DateTime.now()),
    }),
  }, conflictAlgorithm: ConflictAlgorithm.ignore);
}
