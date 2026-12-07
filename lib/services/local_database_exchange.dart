import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'file_storage.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show getDatabasesPath;
import '../community/community_store.dart';
import '../community/sharing/sharing_assembly.dart';
import 'control_bootstrap_inspection.dart' show hasCommunityStoreSharedHistory;

/// 개인 DB 전용 교환이 공유 파일(`community.db`)을 만나 거절할 때 던진다.
class PersonalOnlyPublishRefused implements Exception {
  const PersonalOnlyPublishRefused(this.code);
  final String code;
  @override
  String toString() => 'PersonalOnlyPublishRefused($code)';
}

/// Connects the personal-file publication and community dataset rotation.
/// This private journal is not part of the server/mobile exchange schema.
class LocalDatabaseExchange {
  static Future<String> _hash(String path) async => Platform.isIOS
      ? DatabaseFiles.hash(File(path))
      : (await sha256.bind(File(path).openRead()).first).toString();

  /// 공유 저장소 파일(`community.db`)의 실제 경로. 파일이 없어도 해석한다.
  static Future<String> communityDbPath() async =>
      (await DatabaseStorage.resolve(
        p.join(await getDatabasesPath(), communityStoreFileName),
      )).path;

  static Future<void> _write(File file, Map<String, Object?> data) async {
    await DatabaseFiles.writeJournal(file, data);
  }

  static Future<void> publish({
    required String destination,
    required String prepared,
    required String reason,
    required CommunityStore store,
    required Future<void> Function() commit,
  }) => DatabaseStorage.withExchange(
    destination,
    () => _publish(
      destination: destination,
      prepared: prepared,
      reason: reason,
      store: store,
      commit: commit,
    ),
  );

  static Future<void> _publish({
    required String destination,
    required String prepared,
    required String reason,
    required CommunityStore store,
    required Future<void> Function() commit,
  }) async {
    await recover(destination, store: store);
    await DatabaseFiles.requireCheckpointedClosed(destination);
    await DatabaseFiles.requireStandaloneFile(prepared);
    final journal = File('$destination.exchange.json');
    final previous = File(destination);
    final operation = newUuidV4();
    final backup = '$destination.exchange-good-$operation.db';
    final hadPrevious = await previous.exists();
    if (hadPrevious) {
      await DatabaseFiles.copy(File(destination), File(backup), replace: false);
    }
    final record = <String, Object?>{
      'format_version': 1,
      'operation_id': operation,
      'stage': 'prepared',
      'previous_good': hadPrevious ? backup : null,
      'previous_sha256': hadPrevious ? await _hash(backup) : null,
      'previous_target_sha256': hadPrevious ? await _hash(destination) : null,
      'prepared_sha256': await _hash(prepared),
      'previous_dataset': await store.localDatasetId(),
      'previous_history': await store.meta('dataset_history') ?? '[]',
      'next_dataset': newUuidV4(),
    };
    await _write(journal, record);
    try {
      await store.deactivateContext('database_exchange', preserveUnshared: true);
      record['stage'] = 'publishing';
      await _write(journal, record);
      await store.rotateDataset(
        reason,
        newDatasetId: record['next_dataset'] as String,
        // 개인 DB 교체로 dataset 이 바뀌면 저장된 공유 관측 근거도 같은 tx 안에서
        // 새 dataset 으로 옮긴다(수동 전체 동기화의 회전과 같은 규칙).
        // 행 없음·철회 툼스톤이면 옮길 것이 없고, 어긋나거나 깨진 행이면 추정으로
        // 옮기지 않고 둔다 — 이후 수집이 fail-closed 로 막히고(beforeFetch)
        // 다시 동의하면 새 근거가 기록된다.
        onRotate: (tx, from, to) async {
          await moveLocalCaptureDataset(db: tx, from: from ?? '', to: to);
        },
      );
      await commit();
      if (await _hash(destination) != record['prepared_sha256']) {
        throw const FormatException('새 DB 파일을 확인하지 못했어요.');
      }
      record['stage'] = 'published';
      await _write(journal, record);
      if (hadPrevious) await DatabaseFiles.remove(File(backup));
      await DatabaseFiles.remove(journal);
    } catch (_) {
      // If rename succeeded, hash decides which complete file won. If it did
      // not, restore the previous good file and its dataset together.
      await recover(destination, store: store);
      rethrow;
    }
  }

  /// 첫 설치 빈 DB 복원: `community.db` 를 절대 열지도 만들지도 않고 개인 DB
  /// 하나만 원자 교환한다(발주서 T5). 공유 파일이 이미 있으면 거절한다.
  static Future<void> publishPersonalOnly({
    required String destination,
    required String prepared,
  }) => DatabaseStorage.withExchange(
    destination,
    () => _publishPersonalOnly(destination: destination, prepared: prepared),
  );

  static Future<void> _publishPersonalOnly({
    required String destination,
    required String prepared,
  }) async {
    final community = await communityDbPath();
    if (await hasCommunityStoreSharedHistory(community)) {
      throw const PersonalOnlyPublishRefused('shared_store_present');
    }
    await recover(destination);
    await DatabaseFiles.requireCheckpointedClosed(destination);
    await DatabaseFiles.requireStandaloneFile(prepared);
    final journal = File('$destination.exchange.json');
    final previous = File(destination);
    final operation = newUuidV4();
    final backup = '$destination.exchange-good-$operation.db';
    final hadPrevious = await previous.exists();
    if (hadPrevious) {
      await DatabaseFiles.copy(File(destination), File(backup), replace: false);
    }
    final record = <String, Object?>{
      'format_version': 2,
      'personal_only': true,
      'operation_id': operation,
      'stage': 'prepared',
      'previous_good': hadPrevious ? backup : null,
      'previous_sha256': hadPrevious ? await _hash(backup) : null,
      'previous_target_sha256': hadPrevious ? await _hash(destination) : null,
      'prepared_sha256': await _hash(prepared),
    };
    await _write(journal, record);
    try {
      record['stage'] = 'publishing';
      await _write(journal, record);
      if (await hasCommunityStoreSharedHistory(community)) {
        throw const PersonalOnlyPublishRefused('shared_store_present');
      }
      await DatabaseFiles.atomicPublish(File(prepared), File(destination));
      if (await _hash(destination) != record['prepared_sha256']) {
        throw const FormatException('새 DB 파일을 확인하지 못했어요.');
      }
      record['stage'] = 'published';
      await _write(journal, record);
      if (hadPrevious) await DatabaseFiles.remove(File(backup));
      await DatabaseFiles.remove(journal);
    } catch (_) {
      await recover(destination);
      rethrow;
    }
  }


  /// Called before opening the personal DB, after a crash or failed publication.
  /// Unknown formats, damaged backups and unexpected paths fail closed.
  static Future<void> recover(String destination, {CommunityStore? store}) =>
      DatabaseStorage.withExchange(
        destination,
        () => _recover(destination, store: store),
      );

  static Future<void> _recover(
    String destination, {
    CommunityStore? store,
  }) async {
    final journal = File('$destination.exchange.json');
    final temporary = File('$destination.exchange.json.tmp');
    final uncommitted = !await journal.exists();
    if (uncommitted && !await temporary.exists()) return;
    await DatabaseStorage.requireClosedExchange(destination);
    final dynamic record;
    try {
      record = jsonDecode(
        Platform.isIOS
            ? utf8.decode(
                await DatabaseFiles.readBytes(
                  uncommitted ? temporary : journal,
                ),
              )
            : await (uncommitted ? temporary : journal).readAsString(),
      );
    } on FormatException {
      if (!uncommitted) rethrow;
      // The first record was never completely written (the engine ended while writing it; S20 B2 기기 보완).
      // Publication waits for that record before it changes anything — dataset or file — so nothing was
      // published: drop the incomplete record. A complete record of an unknown format still fails closed.
      await DatabaseFiles.remove(temporary);
      return;
    }
    if (record is! Map ||
        !const [1, 2].contains(record['format_version']) ||
        !['prepared', 'publishing', 'published'].contains(record['stage'])) {
      throw const FormatException('DB 복구 기록 형식을 알 수 없어요.');
    }
    final personalOnly = record['format_version'] == 2;
    if (personalOnly && record['personal_only'] != true) {
      throw const FormatException('DB 복구 기록 형식을 알 수 없어요.');
    }
    for (final key in [
      'operation_id',
      if (!personalOnly) 'previous_dataset',
      if (!personalOnly) 'next_dataset',
    ]) {
      if (record[key] is! String || (record[key] as String).isEmpty) {
        throw const FormatException('DB 복구 기록에 식별 정보가 없어요.');
      }
    }
    for (final key in [
      'prepared_sha256',
      'previous_sha256',
      'previous_target_sha256',
    ]) {
      if (record[key] == null && key != 'prepared_sha256') continue;
      if (record[key] is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(record[key] as String)) {
        throw const FormatException('DB 복구 기록이 올바르지 않아요.');
      }
    }
    if (record['previous_history'] is! String ||
        jsonDecode(record['previous_history'] as String) is! List) {
      if (!personalOnly) {
        throw const FormatException('DB 복구 기록 형식이 올바르지 않아요.');
      }
    }
    final backup = record['previous_good'];
    if (backup != null &&
        (backup is! String ||
            p.dirname(backup) != p.dirname(destination) ||
            !backup.startsWith('$destination.exchange-good-') ||
            !backup.endsWith('.db'))) {
      throw const FormatException('DB 복구 기록의 파일 위치가 올바르지 않아요.');
    }
    if (personalOnly) {
      // 첫 설치 빈 DB 복원은 공유 파일을 만들지 않는다. 그 사이 공유 파일이
      // 생겼다면(다른 경로가 공유를 시작했다면) 이 기록을 적용하지 않고 보존한다.
      if (await hasCommunityStoreSharedHistory(await communityDbPath())) {
        throw const FormatException('공유 자료가 있어 DB 복구 기록을 적용하지 않았어요.');
      }
    }
    final s = personalOnly ? null : (store ?? await CommunityStore.open());
    final target = File(destination);
    final exists = await target.exists();
    if (exists) await DatabaseFiles.sync(target);
    final targetHash = exists ? await _hash(destination) : null;
    if (uncommitted) {
      if (record['stage'] != 'prepared' ||
          (exists
              ? targetHash != record['previous_target_sha256']
              : backup != null)) {
        throw const FormatException('DB 복구 기록을 확인하지 못했어요. 파일은 보존했어요.');
      }
      if (backup != null &&
          (!await File(backup as String).exists() ||
              await _hash(backup) != record['previous_sha256'])) {
        throw const FormatException('DB 복구 사본을 확인하지 못했어요.');
      }
      await DatabaseFiles.sync(temporary);
      await DatabaseFiles.rename(temporary, journal);
    }
    // A durable published marker survives later legitimate writes. Never restore
    // an older file merely because those writes changed its hash.
    if (record['stage'] == 'published' && !exists) {
      throw const FormatException('가져온 DB 파일을 찾지 못했어요.');
    }
    final published =
        record['stage'] == 'published' ||
        (exists && targetHash == record['prepared_sha256']);
    if (!published &&
        exists &&
        targetHash != record['previous_target_sha256']) {
      throw const FormatException('DB를 가져온 뒤 내용이 바뀌어 있어서 덮어쓰지 않았어요.');
    }
    if (published) {
      if (s != null) {
        await s.setMeta('local_dataset_id', record['next_dataset'] as String);
      }
    } else {
      if (backup != null) {
        if (!await File(backup as String).exists() ||
            await _hash(backup) != record['previous_sha256']) {
          throw const FormatException('복구할 정상 DB 사본을 찾지 못했어요.');
        }
        final recovery = '$destination.exchange-recovery';
        await DatabaseFiles.copy(File(backup), File(recovery));
        for (final suffix in ['-wal', '-shm', '-journal']) {
          final side = File('$destination$suffix');
          if (await side.exists()) await DatabaseFiles.remove(side);
        }
        await DatabaseFiles.rename(File(recovery), File(destination));
      } else if (await target.exists()) {
        throw const FormatException('알 수 없는 DB 파일이라 덮어쓰지 않았어요.');
      }
      final recoveryStore = s;
      if (recoveryStore != null) {
        await recoveryStore.transaction((tx) async {
          await recoveryStore.setMeta(
            'local_dataset_id',
            record['previous_dataset'] as String,
            tx,
          );
          await recoveryStore.setMeta(
            'dataset_history',
            record['previous_history'] as String,
            tx,
          );
        });
      }
    }
    if (s != null) {
      await s.deactivateContext(
        'database_exchange_recovery',
        preserveUnshared: true,
      );
    }
    // A process kill skips the kernel's finally. Only after this journal and
    // the winning complete DB are proven can its owned partial copies be lost.
    for (final partial in [
      '$destination.file-storage-part',
      '$destination.exchange-recovery.file-storage-part',
    ]) {
      if (await File(partial).exists()) {
        await DatabaseFiles.remove(File(partial));
      }
    }
    if (backup != null && await File(backup as String).exists()) {
      await DatabaseFiles.remove(File(backup));
    }
    if (await temporary.exists()) await DatabaseFiles.remove(temporary);
    await DatabaseFiles.remove(journal);
  }
}
