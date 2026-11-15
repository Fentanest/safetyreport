import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../services/sqlite_connection.dart';
import 'creation_scope_record.dart';

import '../services/file_storage.dart';

/// 원 record 옆의 고정 guard 잠금 파일 (optlink-4.9 §4 freeze).
/// record 파일 자체가 tmp+rename으로 교체되므로 잠금은 교체되지 않는 이
/// 파일에 건다. fd를 release까지 열어 두고, 다른 fd로는 열지 않는다.
/// POSIX record lock은 같은 프로세스가 같은 파일의 어느 fd든 닫으면 풀리므로,
/// record 읽기·쓰기용 fd 개폐와 잠금 fd를 분리하는 것이 exclusion의 핵심이다.
File creationScopeLockFile(File recordFile) =>
    File('${recordFile.path}.lock');

/// OWNER private port (optlink-4.9 §4·§7, CREATION-SCOPE).
///
/// CONTROL Dart (`activateThenFirstBind`, 통합 브랜치
/// `creation_activation.dart` @ecbce26e)가 소비하는 typed 경계다.
/// 이 파일은 OWNER 쪽 복사본이다: 이름·시그니처·전이 규칙을 CONTROL 쪽과
/// 1:1로 맞추고, 통합 때 한쪽(Control 소유)의 선언만 남기고 이쪽은
/// `implements`로 바꾼다. caller bool·문자열로 권한을 만들지 않는다.
///
/// - `acquire`가 원 target/source guard(잠금 파일 flock)를 잡고,
///   `release`까지 동결한다. freeze 뒤 첫 bind 전에 해제하지 않는다.
/// - 모든 전이는 persist(fsync/read-back) 뒤 다시 읽은 observation을 돌린다.
///   확인할 수 없는 전이는 던진다(성공으로 보고하지 않는다).
/// - capability/session/checkId/현재 check는 binding에 절대 기록하지
///   않는다(F4). activation binding = candidate/ledgerEpoch UUID (+recovery용
///   recoveryId·원 sourceCheckId) + creationOperationId + D뿐이다.

/// 네이티브 보유 activation binding (§3 F4). Dart가 합성하지 않는다.
sealed class CreationActivationBinding {
  const CreationActivationBinding();
  String get creationOperationId;
  String get dbUuid;
  Map<String, Object?> toRecordValue();

  @override
  bool operator ==(Object other) =>
      other is CreationActivationBinding &&
      _canonicalJson(toRecordValue()) ==
          _canonicalJson(other.toRecordValue());

  @override
  int get hashCode => _canonicalJson(toRecordValue()).hashCode;
}

String _canonicalJson(Map<String, Object?>? value) {
  if (value == null) return 'null';
  final keys = value.keys.toList()..sort();
  final parts = <String>[];
  for (final k in keys) {
    parts.add('${jsonEncode(k)}:${_canonicalValue(value[k])}');
  }
  return '{${parts.join(',')}}';
}

String _canonicalValue(Object? v) {
  if (v is Map) {
    final keys = v.keys.map((k) => '$k').toList()..sort();
    final parts = <String>[];
    for (final k in keys) {
      parts.add('${jsonEncode(k)}:${_canonicalValue(v[k])}');
    }
    return '{${parts.join(',')}}';
  }
  return jsonEncode(v);
}

/// 건강한 never-bound ledger의 첫 바인딩: 후보 = ledgerEpoch.
final class NeverBoundLedgerBinding extends CreationActivationBinding {
  const NeverBoundLedgerBinding._(
    this.ledgerEpoch,
    this.creationOperationId,
    this.dbUuid,
  );

  /// [status]는 원 native observation. 이미 D를 묶은 ledger는 never-bound가
  /// 아니다(ExistingVerified·recovery이지 첫 activation이 아님).
  factory NeverBoundLedgerBinding.fromNativeStatus(
    Map<String, Object?> status, {
    required String creationOperationId,
    required String dbUuid,
  }) {
    if (status['boundDbUuid'] != null) {
      throw const CreationActivationRefused('native_already_bound');
    }
    final epoch = status['ledgerEpoch'];
    if (epoch is! String || epoch.isEmpty) {
      throw const CreationActivationRefused('native_observation_invalid');
    }
    _requireUuid(creationOperationId);
    _requireUuid(dbUuid);
    return NeverBoundLedgerBinding._(epoch, creationOperationId, dbUuid);
  }

  final String ledgerEpoch;
  @override
  final String creationOperationId;
  @override
  final String dbUuid;

  @override
  Map<String, Object?> toRecordValue() => {
    'kind': 'never_bound_ledger',
    'ledgerEpoch': ledgerEpoch,
    'creationOperationId': creationOperationId,
    'dbUuid': dbUuid,
  };
}

void _requireUuid(String value) {
  if (!RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  ).hasMatch(value)) {
    throw const CreationActivationRefused('native_observation_invalid');
  }
}

/// 외부 record phase (§3). SQL 커밋 전 단계는 creation이지 activation이 아니다.
enum CreationRecordPhase {
  prepared,
  sqlPrepared,
  published,
  activating,
  activated,
}

/// SQL meta.creation_receipt phase (activation 관점).
enum CreationSqlPhase { beforeActivated, activated }

/// 특정 시점에 OWNER guard가 실제로 읽은 값. binding은 ACTIVATING 이전에
/// null이다.
final class CreationRecordObservation {
  const CreationRecordObservation({
    required this.phase,
    required this.sqlPhase,
    required this.binding,
    required this.creationOperationId,
    required this.dbUuid,
  });
  final CreationRecordPhase phase;
  final CreationSqlPhase sqlPhase;
  final CreationActivationBinding? binding;
  final String creationOperationId;
  final String dbUuid;
}

/// OWNER port (구현은 OWNER 갈래만). [acquire]는 [logicalStore]의 원
/// target/source guard를 [controlBootstrap] 기록 lease에 묶어 잡는다.
/// 읽을 수 없음·unknown·partial·foreign은 던진다. 없음은 성공이 아니다.
abstract interface class CreationActivationPort {
  Future<OwnerCreationGuard> acquire({
    required String logicalStore,
    required String controlBootstrap,
  });
}

/// 모든 전이는 persist 뒤 다시 읽은 observation을 돌린다. 확인할 수 없는
/// 전이는 던지고 성공으로 보고하지 않는다.
abstract interface class OwnerCreationGuard {
  Future<CreationRecordObservation> observe();
  Future<CreationRecordObservation> pinActivating(
    CreationActivationBinding binding,
  );
  Future<CreationRecordObservation> commitSqlActivated();
  Future<CreationRecordObservation> persistExternalActivated();
  Future<void> release();
}

final class CreationActivationRefused implements Exception {
  const CreationActivationRefused(this.reason);
  final String reason;
  @override
  String toString() => 'CreationActivationRefused($reason)';
}

CreationRecordPhase _parsePhase(String raw) {
  switch (raw) {
    case 'PREPARED':
      return CreationRecordPhase.prepared;
    case 'SQL_PREPARED':
      return CreationRecordPhase.sqlPrepared;
    case 'PUBLISHED':
      return CreationRecordPhase.published;
    case 'ACTIVATING':
      return CreationRecordPhase.activating;
    case 'ACTIVATED':
      return CreationRecordPhase.activated;
    default:
      throw const CreationActivationRefused('creation_malformed');
  }
}

CreationActivationBinding? _parseBinding(Object? raw) {
  if (raw == null) return null;
  // record의 activation은 binding JSON을 담은 문자열이다(불투명 blob).
  Map<String, Object?> map;
  if (raw is String) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        throw const CreationActivationRefused('creation_malformed');
      }
      map = Map<String, Object?>.from(decoded);
    } catch (e) {
      if (e is CreationActivationRefused) rethrow;
      throw const CreationActivationRefused('creation_malformed');
    }
  } else {
    throw const CreationActivationRefused('creation_malformed');
  }
  final kind = map['kind'];
  final op = map['creationOperationId'];
  final db = map['dbUuid'];
  if (op is! String || op.isEmpty || db is! String || db.isEmpty) {
    throw const CreationActivationRefused('creation_malformed');
  }
  if (kind == 'never_bound_ledger') {
    final epoch = map['ledgerEpoch'];
    if (epoch is! String || epoch.isEmpty) {
      throw const CreationActivationRefused('creation_malformed');
    }
    return NeverBoundLedgerBinding._(epoch, op, db);
  }
  throw const CreationActivationRefused('creation_malformed');
}

/// 파일 기반 OWNER guard 구현. 잠금 파일 flock을 acquire부터 release까지
/// 쥐고, 전이마다 fsync/read-back 뒤 다시 읽어 확인한다. record 읽기는 잠금
/// 파일과 다른 fd로 하므로 잠금이 풀리지 않고, record 교체(tmp+rename)도
/// 잠금 inode에 영향을 주지 않는다.
final class FileCreationActivationPort implements CreationActivationPort {
  const FileCreationActivationPort({this.scopeRoot});

  /// 시험용 명시 루트(인자·생성자 주입). 없으면 플랫폼 확정 루트를 쓴다.
  final String? scopeRoot;

  @override
  Future<OwnerCreationGuard> acquire({
    required String logicalStore,
    required String controlBootstrap,
  }) async {
    final canonical = await CreationScopeRecord.canonicalize(logicalStore);
    final file = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
    if (!await file.exists()) {
      throw const CreationActivationRefused('creation_absent');
    }
    // 잠금은 교체되지 않는 별도 파일에 건다. record 파일 자체에 걸면
    // observe의 읽기(open+close)가 같은 프로세스 잠금을 풀어 버리고,
    // tmp+rename 교체 뒤에는 옛 inode의 잠금이 된다(P1-1).
    final lockFile = creationScopeLockFile(file);
    final handle = await lockFile.open(mode: FileMode.append);
    try {
      await handle.lock();
    } catch (_) {
      await handle.close();
      rethrow;
    }
    final guard = _FileOwnerCreationGuard(
      canonical: canonical,
      recordFile: file,
      handle: handle,
      controlBootstrap: controlBootstrap,
      lockFile: lockFile,
    );
    try {
      // acquire 시점에 슬롯 identity를 고정한다(foreign 기록은 여기서 거른다).
      await guard.observe();
    } catch (_) {
      await guard.release();
      rethrow;
    }
    return guard;
  }
}

final class _FileOwnerCreationGuard implements OwnerCreationGuard {
  _FileOwnerCreationGuard({
    required this.canonical,
    required this.recordFile,
    required this.handle,
    required this.controlBootstrap,
    required File lockFile,
  }) : _lockPath = lockFile.path,
       _lockSnapshot = _snapshot(lockFile);

  /// 잠금 파일 identity 스냅샷 (P1-1의 fd 잠금 + P3 삭제 감지).
  /// Dart에는 dev/ino가 없어 type·size·mode·mtime으로 대조한다.
  /// 잠금 파일은 acquire 뒤 절대 바뀌지 않으므로(쓰기 0), 다르면 누군가
  /// 삭제·교체한 것이다. 정밀한 dev/ino 대조는 네이티브 몫으로 남긴다.
  static FileStat _snapshot(File file) => FileStat.statSync(file.path);

  final String canonical;
  final File recordFile;
  final RandomAccessFile handle;
  final String controlBootstrap;
  final String _lockPath;
  final FileStat _lockSnapshot;
  bool _open = true;

  /// 작업 전 잠금 파일 identity 재확인. 다르면 typed 실패 (P3).
  void _verifyLock() {
    final now = FileStat.statSync(_lockPath);
    if (now.type != _lockSnapshot.type ||
        now.size != _lockSnapshot.size ||
        now.mode != _lockSnapshot.mode ||
        now.modified != _lockSnapshot.modified) {
      throw const CreationActivationRefused('creation_lock_changed');
    }
  }

  Future<Map<String, Object?>> _readRecord() async {
    Map<String, Object?> decoded;
    try {
      decoded = CreationScopeRecord.decode(await recordFile.readAsString()) ??
          (throw const CreationActivationRefused('creation_malformed'));
    } on CreationActivationRefused {
      rethrow;
    } on PathNotFoundException {
      throw const CreationActivationRefused('creation_absent');
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    }
    if (decoded['logicalStore'] != canonical) {
      throw const CreationActivationRefused('creation_foreign');
    }
    return decoded;
  }

  Future<Map<String, Object?>?> _readReceipt() async {
    // DB 파일 자체가 아직 없으면 receipt 단계 이전이다(열기 실패가 아니다).
    if (!await File(canonical).exists()) return null;
    Database? db;
    try {
      db = await openAppDatabase(
        canonical,
        readOnly: true,
        singleInstance: false,
      );
      final rows = await db.query(
        'meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['creation_receipt'],
      );
      if (rows.isEmpty) return null;
      final raw = rows.single['value'];
      if (raw is! String) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?> && decoded is! Map) return null;
      return Map<String, Object?>.from(decoded as Map);
    } catch (_) {
      throw const CreationActivationRefused('creation_unreadable');
    } finally {
      await db?.close();
    }
  }

  @override
  Future<CreationRecordObservation> observe() async {
    _requireOpen();
    _verifyLock();
    final record = await _readRecord();
    final phase = _parsePhase(record['phase'] as String);
    final binding = _parseBinding(record['activation']);
    if ((phase == CreationRecordPhase.activating ||
            phase == CreationRecordPhase.activated) &&
        binding == null) {
      throw const CreationActivationRefused('creation_malformed');
    }
    final receipt = await _readReceipt();
    final active =
        receipt != null &&
        receipt['v'] == 2 &&
        receipt['phase'] == 'activated';
    return CreationRecordObservation(
      phase: phase,
      sqlPhase: active
          ? CreationSqlPhase.activated
          : CreationSqlPhase.beforeActivated,
      binding: binding,
      creationOperationId: record['creationOperationId'] as String,
      dbUuid: record['dbUuid'] as String,
    );
  }

  @override
  Future<CreationRecordObservation> pinActivating(
    CreationActivationBinding binding,
  ) async {
    _requireOpen();
    final seen = await observe();
    if (seen.phase != CreationRecordPhase.published) {
      throw const CreationActivationRefused('creation_not_published');
    }
    if (seen.binding != null ||
        seen.sqlPhase == CreationSqlPhase.activated) {
      throw const CreationActivationRefused('activation_order_unknown');
    }
    _sameOperation(seen, binding);
    await _writeRecord('ACTIVATING', binding.toRecordValue());
    final after = await observe();
    if (after.phase != CreationRecordPhase.activating ||
        after.binding != binding) {
      throw const CreationActivationRefused('activation_unconfirmed');
    }
    return after;
  }

  @override
  Future<CreationRecordObservation> commitSqlActivated() async {
    _requireOpen();
    final seen = await observe();
    if (seen.phase != CreationRecordPhase.activating) {
      throw const CreationActivationRefused('activation_order_unknown');
    }
    if (seen.binding == null) {
      throw const CreationActivationRefused('creation_malformed');
    }
    await _activateReceipt(seen);
    final after = await observe();
    if (after.phase != CreationRecordPhase.activating ||
        after.sqlPhase != CreationSqlPhase.activated ||
        after.binding != seen.binding) {
      throw const CreationActivationRefused('sql_activation_unconfirmed');
    }
    return after;
  }

  @override
  Future<CreationRecordObservation> persistExternalActivated() async {
    _requireOpen();
    final seen = await observe();
    if (seen.phase != CreationRecordPhase.activating) {
      throw const CreationActivationRefused('activation_order_unknown');
    }
    if (seen.sqlPhase != CreationSqlPhase.activated) {
      throw const CreationActivationRefused('activation_order_unknown');
    }
    if (seen.binding == null) {
      throw const CreationActivationRefused('creation_malformed');
    }
    await _writeRecord('ACTIVATED', seen.binding!.toRecordValue());
    final after = await observe();
    if (after.phase != CreationRecordPhase.activated ||
        after.sqlPhase != CreationSqlPhase.activated ||
        after.binding != seen.binding) {
      throw const CreationActivationRefused('activation_unconfirmed');
    }
    return after;
  }

  Future<void> _writeRecord(
    String phase,
    Map<String, Object?> activation,
  ) async {
    final current = await _readRecord();
    final raw = CreationScopeRecord.encode(
      creationOperationId: current['creationOperationId'] as String,
      logicalStore: current['logicalStore'] as String,
      stage: current['stage'] as String,
      dbUuid: current['dbUuid'] as String,
      creator: current['creator'] as String,
      operation: current['operation'] as String,
      installationId: current['installationId'] as String?,
      origin: current['origin'] as String,
      // 단조 record revision (계약 §3 ¶104): 전이마다 1씩 올린다.
      revision: (current['revision'] as int) + 1,
      phase: phase,
      activation: jsonEncode(activation),
    );
    // 파일 쓰기 경계: 원자적 쓰기는 app_file_storage가 맡는다.
    // (guard 잠금 fd는 별도 파일에 유지 — 쓰기 잠금과 무관, P1-1.)
    await PrivateFiles.writeText(recordFile, raw);
    // read-back: 방금 쓴 값이 그대로 읽혀야 전진이 확정된다.
    final back = CreationScopeRecord.decode(
      await recordFile.readAsString(),
    );
    Map<String, Object?>? backActivation;
    final backRaw = back?['activation'];
    if (backRaw is String) {
      final d = jsonDecode(backRaw);
      if (d is Map) backActivation = Map<String, Object?>.from(d);
    }
    if (back == null ||
        back['phase'] != phase ||
        _canonicalJson(backActivation) != _canonicalJson(activation)) {
      throw const CreationActivationRefused('activation_unconfirmed');
    }
  }

  Future<void> _activateReceipt(CreationRecordObservation seen) async {
    Database? db;
    try {
      db = await openAppDatabase(canonical, singleInstance: false);
      final rows = await db.query(
        'meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['creation_receipt'],
      );
      if (rows.isEmpty) {
        throw const CreationActivationRefused('creation_malformed');
      }
      final raw = rows.single['value'];
      if (raw is! String) {
        throw const CreationActivationRefused('creation_malformed');
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map ||
          decoded['v'] != 2 ||
          decoded['creationOperationId'] != seen.creationOperationId ||
          decoded['dbUuid'] != seen.dbUuid) {
        throw const CreationActivationRefused('creation_operation_changed');
      }
      final updated = Map<String, Object?>.from(decoded)
        ..['phase'] = 'activated';
      await db.update(
        'meta',
        {'value': jsonEncode(updated)},
        where: 'key = ?',
        whereArgs: ['creation_receipt'],
      );
      final check = await db.query(
        'meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['creation_receipt'],
      );
      final back = (check.single['value'] as String?) ?? '';
      final reparsed = jsonDecode(back);
      if (reparsed is! Map || reparsed['phase'] != 'activated') {
        throw const CreationActivationRefused('sql_activation_unconfirmed');
      }
    } catch (e) {
      if (e is CreationActivationRefused) rethrow;
      throw const CreationActivationRefused('creation_unreadable');
    } finally {
      await db?.close();
    }
  }

  @override
  Future<void> release() async {
    if (!_open) return;
    _open = false;
    try {
      await handle.unlock();
    } catch (_) {}
    try {
      await handle.close();
    } catch (_) {}
  }

  void _requireOpen() {
    if (!_open) throw const CreationActivationRefused('creation_released');
  }

  void _sameOperation(
    CreationRecordObservation seen,
    CreationActivationBinding binding,
  ) {
    if (seen.creationOperationId != binding.creationOperationId ||
        seen.dbUuid != binding.dbUuid) {
      throw const CreationActivationRefused('creation_operation_changed');
    }
  }
}
