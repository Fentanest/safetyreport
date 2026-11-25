import 'dart:io';
import 'dart:math';

import 'creation_scope_record.dart';
import 'installation_identity_port.dart';
import '../services/file_storage.dart';

/// 원 생성 genesis binding(op+D+설치 ID).
///
/// record에서 재사용하거나(중단된 genesis·crash resume) 새로 민팅한 값이다.
/// UUID D와 receipt는 같은 genesis 트랜잭션에서 커밋한다(계약 §3).
/// [installationId]는 genesis가 할당·재사용해 record에 쓴 값이다(CREATION-SCOPE B행·F1). receipt는
/// 이 값만 쓴다 — 설치 ID 포트를 다시 읽지 않는다(값의 원천은 record 하나).
final class CreationGenesisBinding {
  const CreationGenesisBinding({
    required this.creationOperationId,
    required this.dbUuid,
    required this.installationId,
  });

  final String creationOperationId;
  final String dbUuid;
  final String installationId;
}

/// 게시 완료 판정. 열기를 막지 않는다 — 미완은 다음 open이 이어 간다.
///
/// - [PublicationCompleted]: record가 PUBLISHED다(이미 그랬거나 확정함).
/// - [PublicationDeferred]: 일시 실패(루트 미해결·읽기 실패)로 미룸.
///   [cause]는 typed이며 다음 open이 다시 시도한다(삼킴 0).
/// - [PublicationSkipped]: 할 일 없음(legacy 무record·이미 게시·검증 실패
///   fail-closed 유지·예상 밖 phase 방치 — 활성화 gate가 거절한다).
sealed class PublicationCompletion {
  const PublicationCompletion();
}

/// 게시 확정 완료.
final class PublicationCompleted extends PublicationCompletion {
  const PublicationCompleted();
}

/// 일시 실패로 미룸. [cause]는 typed이며 다음 open이 다시 시도한다.
final class PublicationDeferred extends PublicationCompletion {
  const PublicationDeferred(this.cause);
  final CreationScopeException cause;
}

/// 할 일 없음(legacy·이미 게시·fail-closed 유지).
final class PublicationSkipped extends PublicationCompletion {
  const PublicationSkipped();
}

/// 영수증 바인딩 대조 결과 (P2-1/P3).
///
/// - [ReceiptBindingVerified]: v2 영수증이 record와 짝 → 게시 가능.
/// - [ReceiptBindingMismatched]: 없음·불일치·legacy → 게시 안 함(fail-closed),
///   재시도해도 달라지지 않는다.
/// - [ReceiptBindingTransient]: 읽기 실패(잠김·IO·루트 미해결) → 미루고
///   다음 open이 재시도한다. [cause]는 typed로 보존한다.
sealed class ReceiptBindingCheck {
  const ReceiptBindingCheck();
}

/// v2 영수증이 record와 짝 → 게시 가능.
final class ReceiptBindingVerified extends ReceiptBindingCheck {
  const ReceiptBindingVerified();
}

/// 없음·불일치·legacy → 게시 안 함(fail-closed).
/// [code]는 민팅 열기의 불변식 위반 시 던지는 typed 코드다.
final class ReceiptBindingMismatched extends ReceiptBindingCheck {
  const ReceiptBindingMismatched(this.code);
  final CreationScopeFailure code;
}

/// 읽기 실패(잠김·IO·루트 미해결) → 미루고 다음 open이 재시도한다.
final class ReceiptBindingTransient extends ReceiptBindingCheck {
  const ReceiptBindingTransient(this.cause);
  final Object cause;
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
    // 파일 쓰기 경계: 원자적 쓰기(flush+rename+잠금+잔재 정리)는
    // app_file_storage가 맡는다. 별도 .tmp 이름·직접 rename 금지.
    try {
      await PrivateFiles.writeText(
        file,
        CreationScopeRecord.encode(
          creationOperationId: decoded['creationOperationId'] as String,
          logicalStore: decoded['logicalStore'] as String,
          stage: decoded['stage'] as String,
          dbUuid: decoded['dbUuid'] as String,
          creator: decoded['creator'] as String,
          operation: decoded['operation'] as String,
          installationId: decoded['installationId'] as String?,
          intakeDigest: decoded['intakeDigest'] as String?,
          intakeEvidence: decoded['intakeEvidence'] as String?,
          origin: decoded['origin'] as String,
          // 단조 record revision (계약 §3 ¶104): 전이마다 1씩 올린다.
          revision: (decoded['revision'] as int) + 1,
          phase: 'SQL_PREPARED',
          activation: decoded['activation'] as String?,
        ),
      );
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
    // 파일 쓰기 경계: 원자적 쓰기는 app_file_storage가 맡는다.
    try {
      await PrivateFiles.writeText(
        file,
        CreationScopeRecord.encode(
          creationOperationId: decoded['creationOperationId'] as String,
          logicalStore: decoded['logicalStore'] as String,
          stage: decoded['stage'] as String,
          dbUuid: decoded['dbUuid'] as String,
          creator: decoded['creator'] as String,
          operation: decoded['operation'] as String,
          installationId: decoded['installationId'] as String?,
          intakeDigest: decoded['intakeDigest'] as String?,
          intakeEvidence: decoded['intakeEvidence'] as String?,
          origin: decoded['origin'] as String,
          // 단조 record revision (계약 §3 ¶104): 전이마다 1씩 올린다.
          revision: (decoded['revision'] as int) + 1,
          phase: 'PUBLISHED',
          activation: decoded['activation'] as String?,
        ),
      );
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.writeFailed, e);
    }
  }

  /// 게시를 끝까지 이어간다. 매 open에서 부른다(CS02와 같은 구간 규칙).
  /// 열기를 막지 않는다 — 미완·실패는 결과로 돌려주고 다음 open이 이어 간다.
  ///
  /// - record 없음 → legacy·unknown: [PublicationSkipped](사후 부착 금지).
  ///   단 [minted] 열기(방금 record를 확보·전진시킨 경우)면 이상 사태이므로
  ///   typed 실패.
  /// - 파손·다른 저장소·예상 밖 phase → [minted]면 typed 실패, 아니면
  ///   [PublicationSkipped](활성화 gate가 거절한다 — 열기를 막지 않는다).
  /// - SQL_PREPARED + [ReceiptBindingVerified] → PUBLISHED로 확정한다.
  /// - PREPARED + [ReceiptBindingVerified] → SQL_PREPARED를 거쳐
  ///   PUBLISHED까지 이어간다(advance와 게시 사이 절단의 재개).
  /// - [ReceiptBindingMismatched] → [PublicationSkipped]([minted]면 불변식
  ///   위반이므로 typed 실패). fail-closed: 위조·불일치는 게시하지 않는다.
  /// - [ReceiptBindingTransient]·루트 미해결·읽기 실패 → [minted]면 typed
  ///   실패(원인 보존), 아니면 [PublicationDeferred](다음 open이 재시도).
  static Future<PublicationCompletion> completeRecordPublication(
    String target, {
    String? scopeRoot,
    required ReceiptBindingCheck binding,
    required bool minted,
  }) async {
    Never fail(CreationScopeFailure code, [Object? detail]) =>
        throw CreationScopeException(code, detail);
    PublicationDeferred defer(Object cause) => PublicationDeferred(
          cause is CreationScopeException
              ? cause
              : CreationScopeException(
                  CreationScopeFailure.recordUnreadable,
                  cause,
                ),
        );
    // 판정은 verify가 내린다. complete는 가독성을 다시 판정하지 않는다 —
    // 읽기 실패는 verify의 Transient 하나로 모인다(중복 판정 금지).
    switch (binding) {
      case ReceiptBindingVerified():
        break;
      case ReceiptBindingMismatched(:final code):
        if (minted) fail(code);
        return const PublicationSkipped();
      case ReceiptBindingTransient(:final cause):
        if (minted) {
          if (cause is CreationScopeException) throw cause;
          throw CreationScopeException(
            CreationScopeFailure.recordUnreadable,
            cause,
          );
        }
        return defer(cause);
    }
    // 여기부터는 Verified 경로다. 파일 읽기가 실패하면 일시 실패다.
    final String canonical;
    final File file;
    try {
      canonical = await CreationScopeRecord.canonicalize(target);
      file = await CreationScopeRecord.fileFor(
        canonical,
        scopeRoot: scopeRoot,
      );
    } catch (e) {
      if (minted) rethrow;
      return defer(e);
    }
    final bool exists;
    try {
      exists = await CreationScopeRecord.slotExists(file);
    } catch (e) {
      if (minted) rethrow;
      return defer(e);
    }
    if (!exists) {
      // 검증은 됐는데 슬롯이 없다 — 경합 소실. 민팅이면 불변식 위반.
      if (minted) {
        fail(
          CreationScopeFailure.recordUnreadable,
          '게시할 record가 없어요: $canonical',
        );
      }
      return const PublicationSkipped();
    }
    final Map<String, Object?>? decoded;
    try {
      decoded = CreationScopeRecord.decode(await file.readAsString());
    } catch (e) {
      if (minted) {
        throw CreationScopeException(CreationScopeFailure.recordUnreadable, e);
      }
      return defer(e);
    }
    if (decoded == null) {
      if (minted) fail(CreationScopeFailure.recordMalformed);
      return const PublicationSkipped();
    }
    if (decoded['logicalStore'] != canonical) {
      if (minted) fail(CreationScopeFailure.recordForeign);
      return const PublicationSkipped();
    }
    final phase = decoded['phase'];
    if (phase == 'PUBLISHED' ||
        phase == 'ACTIVATING' ||
        phase == 'ACTIVATED') {
      return const PublicationCompleted();
    }
    if (phase != 'PREPARED' && phase != 'SQL_PREPARED') {
      if (minted) fail(CreationScopeFailure.recordMalformed);
      return const PublicationSkipped();
    }
    if (CreationScopeRecord.legacyOwnerDigest(decoded) != null) {
      return const PublicationSkipped();
    }
    try {
      if (phase == 'PREPARED') {
        await advanceRecordToSqlPrepared(target, scopeRoot: scopeRoot);
      }
      await markRecordPublished(target, scopeRoot: scopeRoot);
    } catch (e) {
      if (minted) rethrow;
      return defer(e);
    }
    return const PublicationCompleted();
  }

  /// open 경로용 record 확보 port. 자세한 규칙은 위 문서 참조.
  /// [target]은 정식 경로가 아니어도 된다 — 안에서 정규화한다(부모 부재는
  /// typed 거절, 추정 키 0). 실패는 모두 typed로 던진다(null 합침 0).
  /// 시험은 [scopeRoot]로 명시 주입한다(인자·생성자로만 주입한다).
  ///
  /// 설치 ID(CREATION-SCOPE B행·F1): 새 record는 [installPort](기본
  /// [InstallationIdentityPort.ensureForGenesis] — 없으면 할당, 있으면 재사용)로 확보한 Present ID를 담는다.
  /// Present가 아니면 record·디렉터리·DB 파일 어느 것도 만들기 전에
  /// [CreationScopeFailure.installationUnavailable]로 던진다 — null ID로 genesis를 시작하지 않는다. 다음 open이
  /// 다시 시도한다. 이미 있는 record(끊긴 genesis)는 그 안의 ID를 그대로 쓰고 포트를 다시 부르지 않는다.
  /// ID가 없는 record는 출시본이 만든 적 없는 형식이므로 이어 쓰지 않고 [CreationScopeFailure.recordMalformed]로
  /// 거절한다(대체 경로 0).
  static Future<CreationGenesisBinding> ensureForOpen(
    String target, {
    String? scopeRoot,
    Future<InstallationIdentityRead> Function()? installPort,
  }) async {
    final canonical = await CreationScopeRecord.canonicalize(target);
    final root = Directory(scopeRoot ?? await CreationScopeRoots.resolve());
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
      return genesisBindingOf(decoded);
    }
    // 새 genesis: 설치 ID를 먼저 확보한다. 실패면 아무것도 쓰지 않고 typed로 던진다.
    final install = await (installPort ?? InstallationIdentityPort.ensureForGenesis)();
    if (install is! InstallationIdentityPresent) {
      throw CreationScopeException(
        CreationScopeFailure.installationUnavailable,
        install.runtimeType.toString(),
      );
    }
    try {
      // 파일 쓰기 경계: 디렉터리 생성도 app_file_storage를 거친다.
      await PrivateFiles.ensureDirectory(root);
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.rootUnavailable, e);
    }
    final binding = CreationGenesisBinding(
      creationOperationId: _newUuidV4(),
      dbUuid: _newUuidV4(),
      installationId: install.installId,
    );
    // 파일 쓰기 경계: 원자적 쓰기는 app_file_storage가 맡는다.
    try {
      await PrivateFiles.writeText(
        file,
        CreationScopeRecord.encode(
          creationOperationId: binding.creationOperationId,
          logicalStore: canonical,
          stage: '$canonical.publish-stage',
          dbUuid: binding.dbUuid,
          creator: 'community-store',
          operation: 'first-open',
          installationId: binding.installationId,
        ),
      );
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.writeFailed, e);
    }
    return binding;
  }

  /// 디코드된 record에서 genesis binding을 꺼낸다(ensureForOpen의 재사용과 genesis 트랜잭션이 같은 규칙을 쓴다).
  /// op·D·설치 ID 가운데 하나라도 비면 [CreationScopeFailure.recordMalformed] — 설치 ID 없는 genesis record는
  /// 출시본이 쓴 적 없는 형식이라 이어 쓰지 않는다.
  static CreationGenesisBinding genesisBindingOf(Map<String, Object?> decoded) {
    final op = decoded['creationOperationId'];
    final db = decoded['dbUuid'];
    final install = decoded['installationId'];
    if (op is! String || op.isEmpty || db is! String || db.isEmpty) {
      throw CreationScopeException(CreationScopeFailure.recordMalformed);
    }
    if (install is! String || install.isEmpty) {
      throw const CreationScopeException(
        CreationScopeFailure.recordMalformed,
        'genesisRecordWithoutInstallationId',
      );
    }
    return CreationGenesisBinding(
      creationOperationId: op,
      dbUuid: db,
      installationId: install,
    );
  }
}
