import 'dart:io';

import 'package:sqflite/sqflite.dart';

import 'auth/bootstrap_first_bind.dart';
import 'community_store.dart';
import 'creation_scope_record.dart';

/// OWNER implementation of [CreationIdentityReader]: strict read of the
/// CURRENT no-backup creation record + SQL receipt v2 (optlink-4.9).
/// Never allocates, repairs, quarantines or defaults.
/// - record 없음 → Absent (legacy 판정과 섞지 않는다: Absent는 record 부재
///   사실만 말한다).
/// - 읽기 실패 → Unreadable(cause). `exists()`는 권한 실패를 없음으로 뭉개므로
///   namespace 목록화로 가독성을 먼저 증명한다.
/// - 파손·다른 저장소·키 불일치·영수증 불일치 → Malformed(reason).
/// - 일치하는 record + v2 receipt → Present.
/// v2 판정은 정본 파서(`CommunityCreationReceipt.parse`)를 쓴다(중복 규칙 0).
final class FileCreationIdentityReader implements CreationIdentityReader {
  const FileCreationIdentityReader({required this.logicalStore});

  /// The community DB path this reader inspects.
  final String logicalStore;

  @override
  Future<CreationIdentityRead> readCurrent() async {
    final String canonical;
    try {
      canonical = await CreationScopeRecord.canonicalize(logicalStore);
    } catch (e) {
      return CreationIdentityUnreadable(e);
    }
    final recordFile = await CreationScopeRecord.fileFor(canonical);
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
        return const CreationIdentityMalformed('creation_record_malformed');
      }
      decoded = parsed;
    } catch (e) {
      return CreationIdentityUnreadable(e);
    }
    if (decoded['logicalStore'] != canonical) {
      return const CreationIdentityMalformed('creation_record_foreign');
    }
    final op = decoded['creationOperationId'];
    final db = decoded['dbUuid'];
    if (op is! String || op.isEmpty || db is! String || db.isEmpty) {
      return const CreationIdentityMalformed('creation_record_malformed');
    }
    // SQL receipt v2 cross-check (same genesis binding).
    final receipt = await _readReceiptV2(canonical);
    if (receipt == null) {
      return const CreationIdentityMalformed('creation_receipt_absent');
    }
    if (receipt.creationOperationId != op ||
        receipt.dbUuid != db ||
        receipt.logicalStore != canonical) {
      return const CreationIdentityMalformed('creation_binding_mismatch');
    }
    return CreationIdentityPresent(
      logicalStore: canonical,
      creationOperationId: op,
      dbUuid: db,
    );
  }

  /// SQL receipt v2를 엄격 판독한다. 없으면 null, v1·파손이면 Malformed를
  /// 던진다(호출자가 그대로 올린다), 읽기 실패는 Unreadable를 던진다.
  Future<CommunityCreationReceipt?> _readReceiptV2(String canonical) async {
    if (!await File(canonical).exists()) return null;
    Database? db;
    try {
      db = await openDatabase(canonical, readOnly: true, singleInstance: false);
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
