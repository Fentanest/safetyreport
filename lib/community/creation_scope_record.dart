// 원 생성 write-ahead 기록의 고정 namespace·인코딩 (optlink-4.9 gate 1, OWNER 단독).
//
// 계약 CREATION-SCOPE §3: 앱 no-backup 아래 OWNER 전용 자식 namespace에
// 논리 DB당 1 슬롯. basename·임시·backup family·resolver·정확한 format1
// 인코딩은 여기서 고정한다(코드 감사에 없음 — 이 파일이 정본).
// - 루트: 플랫폼 확정값만 쓴다. Android는 네이티브 `getNoBackupFilesDir()`
//   (채널 1회). iOS는 매핑 미확정이므로 typed 실패, 조용한 쓰기 0.
//   데스크탑 호스트(단위 시험)는 테스트 전용 폴백을 쓴다 — 제품 경로 아님.
//   caller가 고를 수 없고, 추정 규칙은 없다.
// - 키: 정식(canonical) target 경로 UTF-8 바이트의 SHA-256 hex. 문자열 매칭이
//   아니라 strict 원 경로 identity가 같은 논리 저장소를 묶는다.
// - family: `<key>.creation-record.json` + `.tmp` + `.bak`. unknown/extra/
//   unsupported/partial 형식은 거절한다.
// - iOS no-backup 루트 매핑은 미확정(계약 gate 5) — 이 resolver는 Android 전용이다.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

/// 플랫폼이 확정한 no-backup 루트 (optlink-4.9 P2).
///
/// 추정 규칙은 없다. Android는 네이티브 `getNoBackupFilesDir()` 값을 채널로
/// 한 번 받아 캐시하고, 그 값만 쓴다. iOS는 매핑 미확정이므로 typed 미지원.
/// 데스크탑 호스트(단위 시험)는 테스트 전용 폴백을 쓴다 — 제품 경로가 아니다.
/// 없으면 typed `rootUnavailable`: 조용한 추정·기본값 0.
abstract final class CreationScopeRoots {
  static const _channel =
      MethodChannel('com.fentanest.app_file_storage/files');

  /// 시험 전용 명시 루트. 설정되면 채널·플랫폼을 보지 않는다.
  static String? debugRootOverride;

  static String? _cached;

  /// 테스트 전용 임시 루트 (isolate별 1개). 공유 경로를 건드리지 않는다.
  static Directory? _testRoot;

  /// 확정 no-backup 루트 아래의 creation-scope family 디렉터리.
  /// 없으면 만든다(실패는 typed). 시험은 [debugRootOverride]로 주입한다.
  /// 네이티브 확정 루트를 family 디렉터리로 바꾼다. 채널 조회·mkdir 실패는
  /// 모두 typed로 올린다(조용한 추정·기본값 0). 시험은 [fetch]를 주입한다.
  @visibleForTesting
  static Future<String> resolveWith(Future<String?> Function() fetch) async {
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
    final family = p.join(root, 'creation-scope');
    try {
      await Directory(family).create(recursive: true);
    } catch (e) {
      throw CreationScopeException(CreationScopeFailure.rootUnavailable, e);
    }
    return family;
  }

  static Future<String> resolve() async {
    final debug = debugRootOverride;
    if (debug != null) return debug;
    final hit = _cached;
    if (hit != null) return hit;
    if (Platform.isIOS) {
      throw const CreationScopeException(
        CreationScopeFailure.rootUnavailable,
        'iosNotProvided',
      );
    }
    if (!Platform.isAndroid) {
      // 데스크탑 호스트 전용 테스트 더블 (제품 경로 아님): isolate별 임시
      // 디렉터리. 제품 Android는 항상 위 채널을 탄다. 테스트가 격리가
      // 필요하면 debugRootOverride로 명시 주입한다.
      _testRoot ??= await Directory.systemTemp.createTemp('sr-nobackup-test-');
      return p.join(_testRoot!.path, 'creation-scope');
    }
    final family = await resolveWith(
      () => _channel.invokeMethod<String>('dbNoBackupRoot', {}),
    );
    _cached = family;
    return family;
  }

  /// 시험 전용: 캐시를 비운다.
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
}

final class CreationScopeException implements Exception {
  const CreationScopeException(this.code, [this.detail]);
  final CreationScopeFailure code;
  final Object? detail;
  @override
  String toString() => 'CreationScopeException($code${detail == null ? '' : ', $detail'})';
}

abstract final class CreationScopeRecord {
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
  /// ([CreationScopeRoots.resolve] — 추정 규칙 없음).
  static Future<File> fileFor(String canonicalTarget) async => File(
    p.join(
      await CreationScopeRoots.resolve(),
      fileName(keyFor(canonicalTarget)),
    ),
  );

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

  /// format1 인코딩. 정확히 고정된 키만, 순서 고정. 검증은 [decode]가 한다.
  /// 키 집합(12): format, creationOperationId, logicalStore, stage, dbUuid,
  /// creator, operation, installationId, origin, revision, phase, activation.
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
  }) =>
      '{"format":1,'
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
      '"activation":${activation == null ? 'null' : _q(activation)}}';

  static String _q(String s) => jsonEncode(s);

  /// 엄격 판독: 고정 모양이 아니면 null(호출자는 unreadable/malformed로 보고).
  /// installationId·activation은 null일 수 있다(네이티브 install 포트 미연결 —
  /// "없음"을 성공으로 바꾸지 않는다. 이 필드 단독으로 승인을 만들지 않는다).
  static Map<String, Object?>? decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      if (decoded['format'] != 1) return null;
      if (decoded.keys.length != fixedKeys.length ||
          !decoded.keys.every((k) => fixedKeys.contains('$k'))) {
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
      };
    } catch (_) {
      return null;
    }
  }
}
