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
  final canonical = await CreationScopeRecord.canonicalize(logicalStore);
  // D is the bound DB UUID, meta.db_incarnation (CREATION-SCOPE :203), committed with the receipt in this
  // same genesis transaction (:125). The bootstrap's ensureDbIncarnation then returns it instead of minting
  // another UUID. Genesis runs only for a new file with its creation record, so an existing incarnation here
  // is never overwritten: the same D is accepted, a different one refuses the genesis.
  final incarnation = await tx.query(
    'meta',
    columns: ['value'],
    where: 'key = ?',
    whereArgs: ['db_incarnation'],
  );
  if (incarnation.isEmpty) {
    await tx.insert('meta', {'key': 'db_incarnation', 'value': binding.dbUuid});
  } else if (incarnation.single['value'] != binding.dbUuid) {
    throw StateError('genesis_db_incarnation_conflict');
  }
  await tx.insert('meta', {
    'key': 'creation_receipt',
    'value': jsonEncode({
      'v': 2,
      'creator': creation.creator,
      'operation': creation.operation,
      'created_at': isoUtc(DateTime.now()),
      'creationOperationId': binding.creationOperationId,
      // record에 쓴 설치 ID 그대로(원천 하나 — 포트를 다시 읽지 않는다, CREATION-SCOPE B행·F1).
      'installationId': binding.installationId,
      'dbUuid': binding.dbUuid,
      'logicalStore': canonical,
      'phase': 'PREPARED',
      'revision': 1,
      'activation': null,
    }),
  }, conflictAlgorithm: ConflictAlgorithm.ignore);
}


/// genesis 트랜잭션이 쓸 binding을 record에서 읽는다. 슬롯 없음·읽기 실패·파손·다른 저장소면 null(legacy·unknown
/// — receipt를 붙이지 않는다). record가 읽혔는데 op·D·설치 ID가 비면 [CreationScope.genesisBindingOf]가
/// typed로 던진다: 설치 ID 없는 record로 receipt 없는 genesis를 조용히 진행하지 않는다.
Future<CreationGenesisBinding?> _readScopeRecord(
  String logicalStore, {
  String? scopeRoot,
}) async {
  final String canonical;
  final Map<String, Object?>? decoded;
  try {
    canonical = await CreationScopeRecord.canonicalize(logicalStore);
    final file = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
    if (!await file.exists()) return null;
    decoded = CreationScopeRecord.decode(await file.readAsString());
  } catch (_) {
    return null;
  }
  if (decoded == null) return null;
  if (decoded['logicalStore'] != canonical) return null;
  return CreationScope.genesisBindingOf(decoded);
}
