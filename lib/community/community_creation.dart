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
///
/// v1(legacy, 읽기 전용 history): creator/operation/created_at.
/// v2(원 생성 write-ahead 짝, 계약 CREATION-SCOPE §3): descriptive 필드를
/// 유지하고 creationOperationId·installationId·dbUuid·logicalStore·phase·
/// revision·activation을 더한다. v2는 고정 키 집합만(unknown/extra 거절).
final class CommunityCreationReceipt {
  const CommunityCreationReceipt({
    required this.creator,
    required this.operation,
    required this.createdAt,
    this.creationOperationId,
    this.installationId,
    this.dbUuid,
    this.logicalStore,
    this.phase,
    this.revision,
    this.activation,
  });

  final String creator;
  final String operation;

  /// 이 receipt를 기록한 시각(isoUtc). 순서 판정이 아니라 lineage용이다.
  final String createdAt;

  /// v2 전용(없으면 v1 기록이다).
  final String? creationOperationId;
  final String? installationId;
  final String? dbUuid;
  final String? logicalStore;
  final String? phase;
  final int? revision;
  final String? activation;

  /// 저장된 JSON을 읽는다. 파손·형식 위반이면 null(호출자는 unreadable로 보고).
  static CommunityCreationReceipt? parse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      if (decoded['v'] == 2) return _parseV2(decoded);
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

  /// v2 고정 키 집합(11). 하나라도 어긋나면 null.
  static const _v2Keys = {
    'v',
    'creator',
    'operation',
    'created_at',
    'creationOperationId',
    'installationId',
    'dbUuid',
    'logicalStore',
    'phase',
    'revision',
    'activation',
  };

  static CommunityCreationReceipt? _parseV2(Map decoded) {
    if (decoded.keys.length != _v2Keys.length ||
        !decoded.keys.every((k) => _v2Keys.contains('$k'))) {
      return null;
    }
    final creator = decoded['creator'];
    final operation = decoded['operation'];
    final createdAt = decoded['created_at'];
    final op = decoded['creationOperationId'];
    final installId = decoded['installationId'];
    final db = decoded['dbUuid'];
    final store = decoded['logicalStore'];
    final phase = decoded['phase'];
    final revision = decoded['revision'];
    final activation = decoded['activation'];
    if (creator is! String ||
        creator.isEmpty ||
        operation is! String ||
        operation.isEmpty ||
        createdAt is! String ||
        createdAt.isEmpty ||
        op is! String ||
        op.isEmpty ||
        db is! String ||
        db.isEmpty ||
        store is! String ||
        store.isEmpty ||
        phase is! String ||
        phase.isEmpty ||
        revision is! int) {
      return null;
    }
    if (installId != null && (installId is! String || installId.isEmpty)) {
      return null;
    }
    if (activation != null && (activation is! String || activation.isEmpty)) {
      return null;
    }
    return CommunityCreationReceipt(
      creator: creator,
      operation: operation,
      createdAt: createdAt,
      creationOperationId: op,
      installationId: installId as String?,
      dbUuid: db,
      logicalStore: store,
      phase: phase,
      revision: revision,
      activation: activation as String?,
    );
  }

  Map<String, Object?> toValues() => {
    'creator': creator,
    'operation': operation,
    'created_at': createdAt,
    if (creationOperationId != null) 'creationOperationId': creationOperationId,
    if (installationId != null) 'installationId': installationId,
    if (dbUuid != null) 'dbUuid': dbUuid,
    if (logicalStore != null) 'logicalStore': logicalStore,
    if (phase != null) 'phase': phase,
    if (revision != null) 'revision': revision,
    if (activation != null) 'activation': activation,
  };
}

/// genesis 트랜잭션 안에서 호출한다. 이미 receipt가 있으면 손대지 않는다.
///
/// v2만 민팅한다(v1은 history로만 읽는다). record가 있어야 민팅한다:
/// 없던 파일의 첫 genesis면 Opus open 경로의 ensureForOpen이 record를 먼저
/// 두었고, 있던 파일의 중단된 genesis면 record를 재사용한다. record가
/// 없으면(legacy·unknown) 민팅하지 않는다 — 사후 부착 금지.
/// genesis receipt v2를 민팅한다. 실제로 기록했을 때만 true.
/// (이미 있으면 손대지 않음, creator 비어 있음, binding 없음 → false.)
Future<bool> writeCreationReceiptOnce(
  Transaction tx,
  CommunityCreation creation, {
  required String logicalStore,
  required CreationGenesisBinding? binding,
}) async {
  final existing = await tx.query(
    'meta',
    columns: ['value'],
    where: 'key = ?',
    whereArgs: ['creation_receipt'],
  );
  if (existing.isNotEmpty) return false;
  if (creation.creator.isEmpty || creation.operation.isEmpty) return false;
  if (binding == null) return false;
  await _insertV2(tx, creation, binding, logicalStore);
  return true;
}

/// record에서 읽은 genesis binding(op+D)으로 v2를 민팅한다.
/// UUID D와 receipt는 같은 트랜잭션에서 커밋한다(계약 §3).
Future<void> _insertV2(
  Transaction tx,
  CommunityCreation creation,
  CreationGenesisBinding binding,
  String logicalStore,
) async {
  final install = await InstallationIdentityPort.inspectExisting();
  final canonical = await CreationScopeRecord.canonicalize(logicalStore);
  await tx.insert('meta', {
    'key': 'creation_receipt',
    'value': jsonEncode({
      'v': 2,
      'creator': creation.creator,
      'operation': creation.operation,
      'created_at': isoUtc(DateTime.now()),
      'creationOperationId': binding.creationOperationId,
      'installationId': install is InstallationIdentityPresent
          ? install.installId
          : null,
      'dbUuid': binding.dbUuid,
      'logicalStore': canonical,
      'phase': 'PREPARED',
      'revision': 1,
      'activation': null,
    }),
  }, conflictAlgorithm: ConflictAlgorithm.ignore);
}


/// genesis 커밋 뒤 record를 SQL_PREPARED로 전진한다. 같은 op·PREPARED일 때만.
/// 실패하면 그대로 던진다(열기가 실패하고 다음 open에서 재시도한다 — 조용히
/// 넘기면 순서가 깨진 채 성공으로 보인다, P2-3).
Future<void> _advanceRecordToSqlPrepared(String logicalStore) async {
  final canonical = await CreationScopeRecord.canonicalize(logicalStore);
  final file = CreationScopeRecord.fileFor(canonical);
  // 호출자(_migrate)는 v2를 민팅했을 때만 부른다. 그 순간 record가 없다는
  // 것은 방금 만든 record가 사라진 이상 사태다 — legacy 중립이 아니므로
  // 조용히 넘기지 않고 typed로 올린다 (P2-3).
  if (!await file.exists()) {
    throw CreationScopeException(
      CreationScopeFailure.recordUnreadable,
      'SQL_PREPARED로 올릴 record가 없어요: $canonical',
    );
  }
  final decoded = CreationScopeRecord.decode(await file.readAsString());
  if (decoded == null) {
    throw StateError('원 생성 기록을 읽지 못해 SQL_PREPARED로 올리지 않았어요.');
  }
  if (decoded['logicalStore'] != canonical) {
    throw StateError('다른 저장소의 기록으로 SQL_PREPARED로 올리지 않았어요.');
  }
  if (decoded['phase'] != 'PREPARED') return;
  final tmp = File('${file.path}.tmp');
  await tmp.writeAsString(
    CreationScopeRecord.encode(
      creationOperationId: decoded['creationOperationId'] as String,
      logicalStore: decoded['logicalStore'] as String,
      stage: decoded['stage'] as String,
      dbUuid: decoded['dbUuid'] as String,
      creator: decoded['creator'] as String,
      operation: decoded['operation'] as String,
      installationId: decoded['installationId'] as String?,
      origin: decoded['origin'] as String,
      revision: decoded['revision'] as int,
      phase: 'SQL_PREPARED',
      activation: decoded['activation'] as String?,
    ),
    flush: true,
  );
  await tmp.rename(file.path);
}

Future<CreationGenesisBinding?> _readScopeRecord(String logicalStore) async {  try {
    final canonical = await CreationScopeRecord.canonicalize(logicalStore);
    final file = CreationScopeRecord.fileFor(canonical);
    if (!await file.exists()) return null;
    final decoded = CreationScopeRecord.decode(await file.readAsString());
    if (decoded == null) return null;
    if (decoded['logicalStore'] != canonical) return null;
    return CreationGenesisBinding(
      creationOperationId: decoded['creationOperationId'] as String,
      dbUuid: decoded['dbUuid'] as String,
    );
  } catch (_) {
    return null;
  }
}
