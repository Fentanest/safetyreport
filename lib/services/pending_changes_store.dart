import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'app_prefs_keys.dart';
import 'prefs_inbox.dart';

class PendingChangesClaim {
  const PendingChangesClaim(this.items, this.keys, this.legacy);
  final List<Map<String, dynamic>> items;
  final List<String> keys;
  final String? legacy;
}

/// 대기 중인 변경(카드 시트용)의 read/append/clear 를 한 곳으로 모은다.
/// SyncEngine.emitChanges 와 Kotlin WsService 가 쌓아 두고 main.dart 가 읽어 카드 시트로 뿌린다.
/// 저장은 [PrefsInbox.pending] 수신함 키. Android의 예전 `pending_crawl_changes`는
/// native 저장소에서 소유권 미확인 자료로 격리하며 현재 계정의 변경에 합치지 않는다.
class PendingChangesStore {
  PendingChangesStore._();

  /// 누적된 changes 를 읽고 비운다. main.dart 의 소비 흐름에서 사용.
  /// 소유권이 확인된 수신함을 합치고 읽은 키만 지운다.
  static Future<List<Map<String, dynamic>>> readAndClear() async {
    final claim = await readPending();
    await acknowledge(claim);
    return claim.items;
  }

  /// Reading is non-destructive. The receiver acknowledges after a durable
  /// handoff; gate closure, disposal and decoding failure keep the obligations.
  static Future<PendingChangesClaim> readPending() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    await PrefsInbox.synchronize(prefs, PrefsInbox.pending);
    final result = <Map<String, dynamic>>[];
    final legacy = PrefsInbox.readLegacyScalar(
      prefs,
      AppPrefsKeys.pendingCrawlChanges,
    );
    if (legacy != null) {
      final decoded = jsonDecode(legacy);
      if (decoded is! List || decoded.any((e) => e is! Map)) {
        throw const FormatException('대기 변경 자료 형식 오류');
      }
      result.addAll(decoded.map((e) => Map<String, dynamic>.from(e as Map)));
    }
    final inbox = PrefsInbox.read(prefs, PrefsInbox.pending);
    for (final entry in inbox) {
      result.addAll(entry.items);
    }
    return PendingChangesClaim(
      result,
      inbox.map((e) => e.key).toList(),
      legacy,
    );
  }

  static Future<void> acknowledge(PendingChangesClaim claim) async {
    final prefs = await SharedPreferences.getInstance();
    await PrefsInbox.remove(prefs, claim.keys);
    await prefs.reload();
    if (claim.legacy != null &&
        prefs.getString(AppPrefsKeys.pendingCrawlChanges) == claim.legacy) {
      if (!await prefs.remove(AppPrefsKeys.pendingCrawlChanges)) {
        throw StateError('legacy pending ACK failed');
      }
    }
  }

  /// 신규 changes 를 쌓는다. SyncEngine.emitChanges 에서 사용. 공유 키를 고쳐 쓰지 않고 새 키에 넣는다.
  static Future<void> append(List<Map<String, dynamic>> changes) async {
    if (changes.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await PrefsInbox.put(prefs, PrefsInbox.pending, changes);
  }
}

/// `foreground_event` 키 wrapper. WsService 가 백그라운드에서 적은 이벤트를
/// main.dart 가 foreground 복귀 시 한 번 읽고 비운다.
class ForegroundEventStore {
  ForegroundEventStore._();

  static Future<Map<String, dynamic>?> readAndClear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final raw = prefs.getString(AppPrefsKeys.foregroundEvent);
    if (raw == null) return null;
    await prefs.remove(AppPrefsKeys.foregroundEvent);
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }
}
