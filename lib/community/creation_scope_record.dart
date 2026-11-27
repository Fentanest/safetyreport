// 원 생성 write-ahead 기록의 고정 namespace·인코딩 (optlink-4.9 gate 1, OWNER 단독).
//
// 계약 CREATION-SCOPE §3: 앱 no-backup 아래 OWNER 전용 자식 namespace에
// 논리 DB당 1 슬롯. basename·임시·backup family·resolver·정확한 format1
// 인코딩은 여기서 고정한다(코드 감사에 없음 — 이 파일이 정본).
// - 루트: 플랫폼 확정값만 쓴다. Android는 네이티브 `getNoBackupFilesDir()`
//   (채널 1회). iOS·그 밖(데스크탑 포함)은 typed 거절 — 조용한 쓰기·
//   테스트 전용 폴백 0. 시험은 생성자·명시 인자 `scopeRoot`로 주입한다.
//   caller가 고를 수 없고, 추정 규칙은 없다.
// - 키: 정식(canonical) target 경로 UTF-8 바이트의 SHA-256 hex. 문자열 매칭이
//   아니라 strict 원 경로 identity가 같은 논리 저장소를 묶는다.
// - family: `<key>.creation-record.json` + `.tmp` + `.bak`. unknown/extra/
//   unsupported/partial 형식은 거절한다.
// - iOS no-backup 루트 매핑은 미확정(계약 gate 5) — 이 resolver는 Android 전용이다.
import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart'
    show DatabaseFiles, DatabaseStorage;
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'campaign/control/d370_alias_evidence.dart';

/// 플랫폼이 확정한 no-backup 루트 (optlink-4.9 P2).
///
/// 추정 규칙은 없다. Android는 네이티브 `getNoBackupFilesDir()` 값을 채널로
/// 한 번 받아 캐시하고, 그 값만 쓴다. iOS·그 밖(데스크탑 포함)은 typed
/// `rootUnavailable` — 조용한 추정·기본값·테스트 전용 폴백 0. 시험은
/// `scopeRoot` 명시 인자(또는 생성자 주입)로 루트를 넘긴다.
/// `resolve()`/`fileFor()`는 읽기에 안전하다(디렉터리를 만들지 않는다 —
/// 쓰기 경로인 `ensureForOpen`이 family를 만든다).
abstract final class CreationScopeRoots {
  static const _channel =
      MethodChannel('com.fentanest.app_file_storage/files');

  static String? _cached;

  /// 확정 no-backup 루트 아래의 creation-scope family 디렉터리.
  ///
  /// 채널 조회 실패·빈 값은 모두 typed로 올린다(조용한 추정·기본값 0).
  /// 디렉터리를 만들지 않는다(읽기 안전). 시험은 [fetch]와 플랫폼 판정을
  /// 주입한다 — 호스트에서 `Platform.isIOS`를 만들 수 없으므로 제품 기본값
  /// (실제 Platform)과 분리했다.
  @visibleForTesting
  static Future<String> resolveWith({
    required Future<String?> Function() fetch,
    required bool isAndroid,
    required bool isIOS,
  }) async {
    if (isIOS) {
      throw const CreationScopeException(
        CreationScopeFailure.rootUnavailable,
        'iosNotProvided',
      );
    }
    if (!isAndroid) {
      throw const CreationScopeException(
        CreationScopeFailure.rootUnavailable,
        'unsupportedHost',
      );
    }
    String? root;
    try {
      root = await fetch();
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.rootUnavailable, e);
    }
    if (root == null || root.isEmpty) {
      throw const CreationScopeException(
        CreationScopeFailure.rootUnavailable,
        'emptyNativeRoot',
      );
    }
    return p.join(root, 'creation-scope');
  }

  static Future<String> resolve() async {
    final hit = _cached;
    if (hit != null) return hit;
    final family = await resolveWith(
      fetch: () => _channel.invokeMethod<String>('dbNoBackupRoot', {}),
      isAndroid: DatabaseStorage.platform.coordinated,
      isIOS: Platform.isIOS,
    );
    _cached = family;
    return family;
  }

  /// 시험 전용: 캐시를 비운다.
  @visibleForTesting
  static void debugReset() {
    _cached = null;
  }
}

/// record 확보·검증 실패의 닫힌 typed 집합 (null 합침 0 — P1).
/// 호출자(open·FLOW 회복)는 코드로 분기한다. `main.dart`는 손대지 않는다
/// (부트스트랩 실패 값으로 흡수되되, 예외 객체에 코드가 남는다).
enum CreationScopeFailure {
  /// record 루트를 확정·생성하지 못함.
  rootUnavailable,
  /// 정식 경로의 부모가 없어 identity를 확정하지 못함.
  parentMissing,
  /// record를 읽지 못함.
  recordUnreadable,
  /// record 파손·형식 위반.
  recordMalformed,
  /// 다른 저장소의 record.
  recordForeign,
  /// record 쓰기 실패.
  writeFailed,
  /// genesis가 설치 ID를 확보하지 못함(native 판독 실패·채널 없음 — CREATION-SCOPE B행·F1).
  installationUnavailable,
}

final class CreationScopeException implements Exception {
  const CreationScopeException(this.code, [this.detail]);
  final CreationScopeFailure code;
  final Object? detail;
  @override
  String toString() => 'CreationScopeException($code${detail == null ? '' : ', $detail'})';
}

abstract final class CreationScopeRecord {
  /// Present only for Android legacy adoption guarded by persisted owner evidence.
  /// Decode has already validated the optional envelope and the enclosing digest.
  static String? legacyOwnerDigest(Map<String, Object?> record) =>
      legacyOwnerMarker(record)?['digest'] as String?;

  static Map<String, Object?>? legacyOwnerMarker(Map<String, Object?> record) {
    final raw = record['intakeEvidence'];
    if (raw is! String) return null;
    final evidence = jsonDecode(raw);
    if (evidence is! Map || evidence['androidOwnerEvidence'] is! Map) {
      return null;
    }
    return Map<String, Object?>.from(evidence['androidOwnerEvidence'] as Map);
  }

  static const recordSuffix = '.creation-record.json';
  static const tmpSuffix = '.creation-record.json.tmp';
  static const bakSuffix = '.creation-record.json.bak';

  /// 정식 target 경로 → 고정 슬롯 키 (SHA-256 hex).
  static String keyFor(String canonicalTarget) =>
      sha256.convert(utf8.encode(canonicalTarget)).toString();

  static String fileName(String key) => '$key$recordSuffix';
  static String tmpName(String key) => '$key$tmpSuffix';
  static String bakName(String key) => '$key$bakSuffix';

  /// 고정 루트 아래의 슬롯 파일. 루트는 플랫폼 확정 값만 쓴다
  /// ([CreationScopeRoots.resolve] — 추정 규칙 없음, 디렉터리 생성 없음).
  /// 시험은 [scopeRoot]로 명시 주입한다(인자·생성자로만 주입한다).
  static Future<File> fileFor(
    String canonicalTarget, {
    String? scopeRoot,
  }) async =>
      File(
        p.join(
          scopeRoot ?? await CreationScopeRoots.resolve(),
          fileName(keyFor(canonicalTarget)),
        ),
      );

  /// 슬롯 존재 확인. 없으면 false, 읽을 수 없으면 typed 실패.
  ///
  /// `exists()`는 권한 실패를 없음으로 뭉개므로 부모 목록화로 증명한다
  /// (reader와 같은 규칙). 목록에 이름이 보여도 stat·read가 실패하면
  /// 그건 "없음"이 아니라 "읽기 실패"다(P2-1/P3).
  static Future<bool> slotExists(File file) async {
    final String base = p.basename(file.path);
    final List<FileSystemEntity> names;
    try {
      names = await file.parent.list().toList();
    } on PathNotFoundException {
      return false;
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.recordUnreadable, e);
    }
    return names.any((e) => p.basename(e.path) == base);
  }

  /// Verify the Android owner role and file identity before resolving the
  /// lexical spelling of its parent.
  static Future<String> canonicalizeOwnerDb(String target) async {
    if (!Platform.isAndroid) return canonicalize(target);
    final original = await DatabaseFiles.identity(File(target));
    final canonical = await canonicalize(target);
    if (await DatabaseFiles.identity(File(canonical)) != original) {
      throw const CreationScopeException(CreationScopeFailure.recordForeign);
    }
    return canonical;
  }

  /// 정식 경로 정규화: 존재하는 부모 디렉터리를 풀고 basename을 붙인다.
  /// 파일 유무와 무관하게 같은 키가 나온다(leaf 자체를 풀면 생성 전후로
  /// 달라진다 — P1-2). Kotlin도 같은 규칙이다.
  /// 부모가 없으면 폴백하지 않고 명시 거절한다(추정 키 0).
  static Future<String> canonicalize(String target) async {
    final abs = File(target).absolute.path;
    final parent = p.dirname(abs);
    final base = p.basename(abs);
    try {
      final resolvedParent = await Directory(parent).resolveSymbolicLinks();
      return p.normalize(p.join(resolvedParent, base));
    } catch (_) {
      throw CreationScopeException(
        CreationScopeFailure.parentMissing,
        '부모 폴더 없이 정식 경로를 확정하지 않겠어요: $target',
      );
    }
  }

  /// Exact keys in format 1 and in the D370 format 2 adoption record.
  /// 키 집합(13): format, creationOperationId, logicalStore, stage, dbUuid,
  /// creator, operation, installationId, origin, revision, phase, activation,
  /// intakeDigest.
  /// intakeDigest: 입양 record가 묶인 intake의 digest(없으면 null — genesis는
  /// pre-open inventory에 묶이므로 digest가 없다). 입양 재개는 같은 값을 대조
  /// 한다(§5 "bound to the intake digest instead of preOpenInventory").
  /// extra/unknown 키가 있으면 거절한다(계약 §3 — 버전은 format으로만 올린다).
  static const Set<String> fixedKeys = {
    'format',
    'creationOperationId',
    'logicalStore',
    'stage',
    'dbUuid',
    'creator',
    'operation',
    'installationId',
    'origin',
    'revision',
    'phase',
    'activation',
    'intakeDigest',
  };

  static String encode({
    required String creationOperationId,
    required String logicalStore,
    required String stage,
    required String dbUuid,
    required String creator,
    required String operation,
    String? installationId,
    String origin = 'original_creation',
    int revision = 1,
    String phase = 'PREPARED',
    String? activation,
    String? intakeDigest,
    String? intakeEvidence,
  }) =>
      '{"format":${intakeEvidence == null ? 1 : 2},'
      '"creationOperationId":${_q(creationOperationId)},'
      '"logicalStore":${_q(logicalStore)},'
      '"stage":${_q(stage)},'
      '"dbUuid":${_q(dbUuid)},'
      '"creator":${_q(creator)},'
      '"operation":${_q(operation)},'
      '"installationId":${installationId == null ? 'null' : _q(installationId)},'
      '"origin":${_q(origin)},'
      '"revision":$revision,'
      '"phase":${_q(phase)},'
      '"activation":${activation == null ? 'null' : _q(activation)},'
      '"intakeDigest":${intakeDigest == null ? 'null' : _q(intakeDigest)}'
      '${intakeEvidence == null ? '' : ',"intakeEvidence":${_q(intakeEvidence)}'}}';

  static String _q(String s) => jsonEncode(s);

  /// 엄격 판독: 고정 모양이 아니면 null(호출자는 unreadable/malformed로 보고).
  /// installationId·activation·intakeDigest는 null일 수 있다(네이티브 install
  /// 포트 미연결·genesis — "없음"을 성공으로 바꾸지 않는다. 이 필드 단독으로
  /// 승인을 만들지 않는다).
  static Map<String, Object?>? decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final format = decoded['format'];
      if (format != 1 && format != 2) return null;
      final keys = format == 2 ? {...fixedKeys, 'intakeEvidence'} : fixedKeys;
      if (decoded.keys.length != keys.length ||
          !decoded.keys.every((k) => keys.contains('$k'))) {
        return null;
      }
      final op = decoded['creationOperationId'];
      final store = decoded['logicalStore'];
      final stage = decoded['stage'];
      final db = decoded['dbUuid'];
      final creator = decoded['creator'];
      final operation = decoded['operation'];
      final origin = decoded['origin'];
      final revision = decoded['revision'];
      final phase = decoded['phase'];
      if (op is! String ||
          op.isEmpty ||
          store is! String ||
          store.isEmpty ||
          stage is! String ||
          stage.isEmpty ||
          db is! String ||
          db.isEmpty ||
          creator is! String ||
          creator.isEmpty ||
          operation is! String ||
          operation.isEmpty ||
          origin is! String ||
          origin.isEmpty ||
          revision is! int ||
          phase is! String ||
          phase.isEmpty) {
        return null;
      }
      final installId = decoded['installationId'];
      if (installId != null && (installId is! String || installId.isEmpty)) {
        return null;
      }
      final activation = decoded['activation'];
      if (activation != null && (activation is! String || activation.isEmpty)) {
        return null;
      }
      final digest = decoded['intakeDigest'];
      if (digest != null && (digest is! String || digest.isEmpty)) {
        return null;
      }
      final evidence = decoded['intakeEvidence'];
      if (format == 2 &&
          (!const {
            'legacy_empty_exception',
            'legacy_never_bound_row_D244',
            'legacy_never_bound_incarnation_D246',
          }.contains(origin) ||
              evidence is! String ||
              sha256.convert(utf8.encode(evidence)).toString() != digest)) {
        return null;
      }
      if (evidence is String) {
        // Older format 2 records predate this optional field.
        final values = jsonDecode(evidence);
        if (values is Map && values['format'] == d370AliasIntakeFormat) {
          final alias = decodeD370OwnerEnvelope(values);
          if (alias['operationId'] != op ||
              alias['dbUuid'] != db ||
              creator != 'legacy-adoption' ||
              installId == null) {
            return null;
          }
        }
        if (values is Map && values.containsKey('androidOwnerEvidence')) {
          final marker = values['androidOwnerEvidence'];
          if (marker is! Map ||
              marker.length != 2 ||
              marker['version'] is! int ||
              !const {1, 2}.contains(marker['version']) ||
              marker['digest'] is! String ||
              !RegExp(r'^[0-9a-f]{64}$').hasMatch(marker['digest'] as String)) {
            return null;
          }
        }
      }
      return {
        'creationOperationId': op,
        'logicalStore': store,
        'stage': stage,
        'dbUuid': db,
        'creator': creator,
        'operation': operation,
        'installationId': installId,
        'origin': origin,
        'revision': revision,
        'phase': phase,
        'activation': activation,
        'intakeDigest': digest,
        if (format == 2) 'intakeEvidence': evidence,
      };
    } catch (_) {
      return null;
    }
  }
}
