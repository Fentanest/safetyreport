import 'dart:io';
import 'dart:math';

import 'creation_scope_record.dart';

/// 원 생성 genesis binding(op+D).
///
/// record에서 재사용하거나(중단된 genesis·crash resume) 새로 민팅한 값이다.
/// UUID D와 receipt는 같은 genesis 트랜잭션에서 커밋한다(계약 §3).
final class CreationGenesisBinding {
  const CreationGenesisBinding({
    required this.creationOperationId,
    required this.dbUuid,
  });

  final String creationOperationId;
  final String dbUuid;
}

/// Opus open 경로가 부르는 유일한 port (F8).
///
/// open이 첫 managed 파일을 만들기 전에 이 port로 record 슬롯을 확보한다.
/// 동작:
/// - record가 있고 파싱되면: op/D를 재사용한다(덮어쓰지 않는다 — 새 op로
///   무시하고 진행하는 길은 없다).
/// - record가 없으면: 새 op/D를 민팅하고 PREPARED record+디렉터리를
///   persist/fsync한다.
/// - record가 읽히지 않거나(unknown) 파손됐으면(foreign/unsupported):
///   null을 돌린다. 호출자는 fail-closed로 진행하지 않는다 — "없음"을
///   성공으로 바꾸지 않는다.
/// logicalStore 일치는 호출자가 아니라 record 내용으로 검증한다
/// ([CreationScopeRecord.decode] + reader의 binding 대조).
abstract final class CreationScope {
  static String _newUuidV4() {
    final r = Random.secure();
    final b = List<int>.generate(16, (_) => r.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }

  /// SQL_PREPARED로 전진시킨다. v2를 민팅한 열기에서만 부른다.
  ///
  /// - record 부재: 방금 확보한 record가 사라진 이상 사태 → typed 실패.
  /// - 파손·다른 저장소: typed 실패.
  /// - phase: PREPARED면 전진, SQL_PREPARED면 이미 끝남(멱등 반환).
  ///   그 밖(예상 밖 값)은 조용히 넘기지 않고 typed 실패 — 순서가 깨진 채
  ///   성공으로 보이지 않게 한다.
  /// - 쓰기 실패: 그대로 던진다(열기가 실패하고 다음 open에서 재시도).
  static Future<void> advanceRecordToSqlPrepared(
    String target, {
    String? scopeRoot,
  }) async {
    final canonical = await CreationScopeRecord.canonicalize(target);
    final file = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
    final bool exists;
    try {
      exists = await file.exists();
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.recordUnreadable, e);
    }
    if (!exists) {
      throw CreationScopeException(
        CreationScopeFailure.recordUnreadable,
        'SQL_PREPARED로 올릴 record가 없어요: $canonical',
      );
    }
    final Map<String, Object?>? decoded;
    try {
      decoded = CreationScopeRecord.decode(await file.readAsString());
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.recordUnreadable, e);
    }
    if (decoded == null) {
      throw CreationScopeException(CreationScopeFailure.recordMalformed);
    }
    if (decoded['logicalStore'] != canonical) {
      throw CreationScopeException(CreationScopeFailure.recordForeign);
    }
    final phase = decoded['phase'];
    if (phase == 'SQL_PREPARED') return;
    if (phase != 'PREPARED') {
      throw CreationScopeException(CreationScopeFailure.recordMalformed);
    }
    final tmp = File('${file.path}.tmp');
    try {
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
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.writeFailed, e);
    }
  }

  /// SQL_PREPARED → PUBLISHED로 확정한다. 게시(activation)의 전제 단계다.
  ///
  /// SQL 영수증 커밋이 끝난 뒤에 부른다: 영수증 커밋은 `synchronous=FULL`
  /// (open의 onConfigure)로 내구되고, record 쓰기는 flush+rename으로
  /// 내구된다 — 별도 fsync API 없이 둘의 순서로 게시 원자성을 대신한다.
  /// 현재 phase가 SQL_PREPARED가 아니면 typed 실패(조용한 통과 0).
  /// 쓰기 실패는 그대로 던진다(열기가 실패하고 다음 open에서 재시도).
  static Future<void> markRecordPublished(
    String target, {
    String? scopeRoot,
  }) async {
    final canonical = await CreationScopeRecord.canonicalize(target);
    final file = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
    final bool exists;
    try {
      exists = await file.exists();
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.recordUnreadable, e);
    }
    if (!exists) {
      throw CreationScopeException(
        CreationScopeFailure.recordUnreadable,
        '게시할 record가 없어요: $canonical',
      );
    }
    final Map<String, Object?>? decoded;
    try {
      decoded = CreationScopeRecord.decode(await file.readAsString());
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.recordUnreadable, e);
    }
    if (decoded == null) {
      throw CreationScopeException(CreationScopeFailure.recordMalformed);
    }
    if (decoded['logicalStore'] != canonical) {
      throw CreationScopeException(CreationScopeFailure.recordForeign);
    }
    if (decoded['phase'] != 'SQL_PREPARED') {
      throw CreationScopeException(CreationScopeFailure.recordMalformed);
    }
    final tmp = File('${file.path}.tmp');
    try {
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
          phase: 'PUBLISHED',
          activation: decoded['activation'] as String?,
        ),
        flush: true,
      );
      await tmp.rename(file.path);
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.writeFailed, e);
    }
  }

  /// 게시를 끝까지 이어간다. 매 open에서 부른다(CS02와 같은 구간 규칙).
  ///
  /// - record 없음 → legacy·unknown: 조용히 둔다(사후 부착 금지).
  ///   단 [minted] 열기(방금 record를 확보·전진시킨 경우)면 이상 사태이므로
  ///   typed 실패.
  /// - 파손·다른 저장소·예상 밖 phase → [minted]면 typed 실패, 아니면
  ///   조용히 둔다(활성화 gate가 거절한다 — 열기를 막지 않는다).
  /// - SQL_PREPARED + 바인딩 검증됨 → PUBLISHED로 확정한다.
  /// - PREPARED + 바인딩 검증됨 → SQL_PREPARED를 거쳐 PUBLISHED까지
  ///   이어간다(advance와 게시 사이 절단의 재개).
  /// - 바인딩 미검증 → 조용히 둔다([minted]면 불변식 위반이므로 typed 실패).
  ///   fail-closed: 위조·불일치는 게시하지 않는다.
  static Future<void> completeRecordPublication(
    String target, {
    String? scopeRoot,
    required bool bindingVerified,
    required bool minted,
  }) async {
    Never fail(String message, CreationScopeFailure code) =>
        throw CreationScopeException(code, message);
    final canonical = await CreationScopeRecord.canonicalize(target);
    final file = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
    final bool exists;
    try {
      exists = await file.exists();
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.recordUnreadable, e);
    }
    if (!exists) {
      if (minted) {
        fail(
          '게시할 record가 없어요: $canonical',
          CreationScopeFailure.recordUnreadable,
        );
      }
      return;
    }
    final Map<String, Object?>? decoded;
    try {
      decoded = CreationScopeRecord.decode(await file.readAsString());
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.recordUnreadable, e);
    }
    if (decoded == null) {
      if (minted) fail('게시할 record가 깨졌어요', CreationScopeFailure.recordMalformed);
      return;
    }
    if (decoded['logicalStore'] != canonical) {
      if (minted) {
        fail('다른 저장소의 record는 게시하지 않아요', CreationScopeFailure.recordForeign);
      }
      return;
    }
    final phase = decoded['phase'];
    if (phase == 'PUBLISHED' ||
        phase == 'ACTIVATING' ||
        phase == 'ACTIVATED') {
      return;
    }
    if (phase != 'PREPARED' && phase != 'SQL_PREPARED') {
      if (minted) {
        fail('예상 밖 phase는 게시하지 않아요', CreationScopeFailure.recordMalformed);
      }
      return;
    }
    if (!bindingVerified) {
      if (minted) {
        fail(
          '바인딩 없이 게시하지 않아요',
          CreationScopeFailure.recordMalformed,
        );
      }
      return;
    }
    if (phase == 'PREPARED') {
      await advanceRecordToSqlPrepared(target, scopeRoot: scopeRoot);
    }
    await markRecordPublished(target, scopeRoot: scopeRoot);
  }

  /// open 경로용 record 확보 port. 자세한 규칙은 위 문서 참조.
  /// [target]은 정식 경로가 아니어도 된다 — 안에서 정규화한다(부모 부재는
  /// typed 거절, 추정 키 0). 실패는 모두 typed로 던진다(null 합침 0).
  /// 시험은 [scopeRoot]로 명시 주입한다(인자·생성자로만 주입한다).
  static Future<CreationGenesisBinding> ensureForOpen(
    String target, {
    String? scopeRoot,
  }) async {
    final canonical = await CreationScopeRecord.canonicalize(target);
    final root = Directory(scopeRoot ?? await CreationScopeRoots.resolve());
    try {
      await root.create(recursive: true);
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.rootUnavailable, e);
    }
    final file = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
    final bool exists;
    try {
      exists = await file.exists();
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.recordUnreadable, e);
    }
    if (exists) {
      final Map<String, Object?>? decoded;
      try {
        decoded = CreationScopeRecord.decode(await file.readAsString());
      } catch (e) {
        throw CreationScopeException(CreationScopeFailure.recordUnreadable, e);
      }
      if (decoded == null) {
        throw CreationScopeException(CreationScopeFailure.recordMalformed);
      }
      if (decoded['logicalStore'] != canonical) {
        throw CreationScopeException(CreationScopeFailure.recordForeign);
      }
      final op = decoded['creationOperationId'];
      final db = decoded['dbUuid'];
      if (op is! String || op.isEmpty || db is! String || db.isEmpty) {
        throw CreationScopeException(CreationScopeFailure.recordMalformed);
      }
      return CreationGenesisBinding(creationOperationId: op, dbUuid: db);
    }
    final binding = CreationGenesisBinding(
      creationOperationId: _newUuidV4(),
      dbUuid: _newUuidV4(),
    );
    try {
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(
        CreationScopeRecord.encode(
          creationOperationId: binding.creationOperationId,
          logicalStore: canonical,
          stage: '$canonical.publish-stage',
          dbUuid: binding.dbUuid,
          creator: 'community-store',
          operation: 'first-open',
        ),
        flush: true,
      );
      await tmp.rename(file.path);
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.writeFailed, e);
    }
    return binding;
  }
}
