import 'dart:io';
import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../services/sqlite_connection.dart';
import 'auth/bootstrap_first_bind.dart';
import 'community_store.dart';
import 'campaign/control/creation_activation.dart';
import 'creation_scope_record.dart';
import 'installation_identity_port.dart';

/// OWNER implementation of [CreationIdentityReader]: strict read of the
/// CURRENT no-backup creation record + SQL receipt v2 (optlink-4.9).
/// Never allocates, repairs, quarantines or defaults.
/// - record 없음 → Absent (legacy 판정과 섞지 않는다: Absent는 record 부재
///   사실만 말한다).
/// - 읽기 실패 → Unreadable(cause). `exists()`는 권한 실패를 없음으로 뭉개므로
///   namespace·DB 부모 목록화로 가독성을 먼저 증명한다.
/// - 파손·다른 저장소·키 불일치·영수증 문제(v1·파손·부재·불일치) →
///   Malformed(reason). 판독기는 계약의 4결과만 값으로 돌려준다 — 던지지
///   않는다(호출자가 값으로만 처리해도 v1 파일에서 예외가 새지 않는다).
/// - 일치하는 record + v2 receipt → Present.
/// - DB 파일 없이 record만 있는 genesis 중간 상태(record 단독)는
///   Malformed('creation_receipt_absent')다: Absent는 record 부재 사실만
///   말하므로 쓸 수 없고, 판독 자체는 성공했으므로 Unreadable이 아니며,
///   v2 단독이 malformed인 것과 대칭으로 바인딩 미완은 malformed다.
/// v2 판정은 정본 파서(`CommunityCreationReceipt.parse`)를 쓴다(중복 규칙 0).
final class FileCreationIdentityReader implements CreationIdentityReader {
  const FileCreationIdentityReader({required this.logicalStore, this.scopeRoot});

  /// The community DB path this reader inspects.
  final String logicalStore;

  /// 시험용 명시 루트(인자·생성자 주입). 없으면 플랫폼 확정 루트를 쓴다.
  final String? scopeRoot;

  @override
  Future<CreationIdentityRead> readCurrent() => _readIdentity();

  /// The legacy-login producer alone needs adoption provenance and activation.
  Future<CreationIdentityPresent?> readActivatedLegacy(
    String expectedDb,
  ) async {
    final read = await _readIdentity(legacyDb: expectedDb);
    return read is CreationIdentityPresent ? read : null;
  }

  Future<CreationIdentityRead> _readIdentity({String? legacyDb}) async {
    final String canonical;
    try {
      canonical = await CreationScopeRecord.canonicalize(logicalStore);
    } catch (e) {
      return CreationIdentityUnreadable(e);
    }
    final File recordFile;
    try {
      recordFile = await CreationScopeRecord.fileFor(
        canonical,
        scopeRoot: scopeRoot,
      );
    } catch (e) {
      return CreationIdentityUnreadable(e);
    }
    try {
      await recordFile.parent.list().toList();
    } on PathNotFoundException {
      return const CreationIdentityAbsent();
    } catch (e) {
      return CreationIdentityUnreadable(e);
    }
    final bool exists;
    try {
      exists = await recordFile.exists();
    } catch (e) {
      return CreationIdentityUnreadable(e);
    }
    if (!exists) return const CreationIdentityAbsent();
    final Map<String, Object?> decoded;
    try {
      final raw = await recordFile.readAsString();
      final parsed = CreationScopeRecord.decode(raw);
      if (parsed == null) {
        return const CreationIdentityMalformed('creation_malformed');
      }
      decoded = parsed;
    } catch (e) {
      return CreationIdentityUnreadable(e);
    }
    if (decoded['logicalStore'] != canonical) {
      return const CreationIdentityMalformed('creation_foreign');
    }
    final op = decoded['creationOperationId'];
    final db = decoded['dbUuid'];
    if (op is! String || op.isEmpty || db is! String || db.isEmpty) {
      return const CreationIdentityMalformed('creation_malformed');
    }
    // SQL receipt v2 cross-check (same genesis binding). 영수증 문제는
    // 값으로 돌려준다 — 던지지 않는다(P1).
    final CommunityCreationReceipt? receipt;
    try {
      receipt = await _readReceiptV2(canonical);
    } on CreationIdentityRead catch (r) {
      return r;
    }
    if (receipt == null) {
      return const CreationIdentityMalformed('creation_receipt_absent');
    }
    if (receipt.creationOperationId != op ||
        receipt.dbUuid != db ||
        receipt.logicalStore != canonical) {
      return const CreationIdentityMalformed('creation_binding_mismatch');
    }
    if (legacyDb != null) {
      final origin = decoded['origin'];
      final currentInstall = await InstallationIdentityPort.inspectExisting();
      if (db != legacyDb ||
          !RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
          ).hasMatch(op) ||
          decoded['creator'] != 'legacy-adoption' ||
          receipt.creator != 'legacy-adoption' ||
          !const {
            'legacy_empty_exception',
            'legacy_never_bound_row_D244',
            'legacy_never_bound_incarnation_D246',
          }.contains(origin) ||
          receipt.operation != origin ||
          decoded['phase'] != 'ACTIVATED' ||
          receipt.phase != 'activated' ||
          receipt.installationId != decoded['installationId'] ||
          currentInstall is! InstallationIdentityPresent ||
          currentInstall.installId != receipt.installationId) {
        return const CreationIdentityMalformed('creation_binding_mismatch');
      }
      try {
        final activation = NeverBoundLedgerBinding.fromRecordValue(
          jsonDecode(decoded['activation'] as String),
        );
        if (activation.creationOperationId != op || activation.dbUuid != db) {
          return const CreationIdentityMalformed('creation_binding_mismatch');
        }
      } catch (_) {
        return const CreationIdentityMalformed('creation_malformed');
      }
    }
    return CreationIdentityPresent(
      logicalStore: canonical,
      creationOperationId: op,
      dbUuid: db,
    );
  }

  /// SQL receipt v2를 엄격 판독한다. 없으면 null, v1·파손이면 Malformed를
  /// 던지고(호출자 `readCurrent`가 값으로 변환한다), 읽기 실패는
  /// Unreadable를 던진다. DB 존재 확인은 `exists()`가 아니라 부모
  /// 목록화로 한다(`exists()`는 접근 거부를 없음으로 뭉갠다).
  Future<CommunityCreationReceipt?> _readReceiptV2(String canonical) async {
    try {
      final names = await File(canonical).parent.list().toList();
      if (!names.any((e) => p.basename(e.path) == p.basename(canonical))) {
        return null;
      }
    } on PathNotFoundException {
      return null;
    } catch (e) {
      throw CreationIdentityUnreadable(e);
    }
    Database? db;
    try {
      db = await openAppDatabase(
        canonical,
        readOnly: true,
        singleInstance: false,
      );
    } catch (e) {
      throw CreationIdentityUnreadable(e);
    }
    try {
      final rows = await db.query(
        'meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['creation_receipt'],
      );
      if (rows.isEmpty) return null;
      final raw = rows.single['value'];
      if (raw is! String) {
        throw const CreationIdentityMalformed('creation_receipt_malformed');
      }
      final receipt = CommunityCreationReceipt.parse(raw);
      if (receipt == null) {
        throw const CreationIdentityMalformed('creation_receipt_malformed');
      }
      if (receipt.creationOperationId == null) {
        throw const CreationIdentityMalformed('creation_receipt_legacy');
      }
      return receipt;
    } on CreationIdentityRead {
      rethrow;
    } catch (e) {
      throw CreationIdentityUnreadable(e);
    } finally {
      await db.close();
    }
  }
}
