// 원 생성 write-ahead 기록의 고정 namespace·인코딩 (optlink-4.9 gate 1, OWNER 단독).
//
// 계약 CREATION-SCOPE §3: 앱 no-backup 아래 OWNER 전용 자식 namespace에
// 논리 DB당 1 슬롯. basename·임시·backup family·resolver·정확한 format1
// 인코딩은 여기서 고정한다(코드 감사에 없음 — 이 파일이 정본).
// - 루트(Android): `<getDatabasesPath()의 부모>/no_backup/creation-scope`
//   (제품에서는 `<appDataDir>/no_backup/creation-scope`). caller가 고를 수 없고,
//   재시도마다 새 이름·op별 escape·빈 목록 기본값이 없다.
// - 키: 정식(canonical) target 경로 UTF-8 바이트의 SHA-256 hex. 문자열 매칭이
//   아니라 strict 원 경로 identity가 같은 논리 저장소를 묶는다.
// - family: `<key>.creation-record.json` + `.tmp` + `.bak`. unknown/extra/
//   unsupported/partial 형식은 거절한다.
// - iOS no-backup 루트 매핑은 미확정(계약 gate 5) — 이 resolver는 Android 전용이다.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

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

  /// 고정 루트. caller가 고를 수 없다.
  static Future<Directory> root() async {
    final databases = await getDatabasesPath();
    return Directory(
      p.join(p.dirname(databases), 'no_backup', 'creation-scope'),
    );
  }

  static Future<File> fileFor(String canonicalTarget) async =>
      File(p.join((await root()).path, fileName(keyFor(canonicalTarget))));

  /// format1 인코딩. 정확히 고정된 키만, 순서 고정. 검증은 [decode]가 한다.
  static String encode({
    required String creationOperationId,
    required String logicalStore,
    required String dbUuid,
    required String creator,
    required String operation,
    String? installationId,
    int revision = 1,
    String phase = 'PREPARED',
    String? activation,
  }) =>
      '{"format":1,'
      '"creationOperationId":${_q(creationOperationId)},'
      '"logicalStore":${_q(logicalStore)},'
      '"dbUuid":${_q(dbUuid)},'
      '"creator":${_q(creator)},'
      '"operation":${_q(operation)},'
      '"installationId":${installationId == null ? 'null' : _q(installationId)},'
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
      if (decoded is! Map || decoded['format'] != 1) return null;
      final op = decoded['creationOperationId'];
      final store = decoded['logicalStore'];
      final db = decoded['dbUuid'];
      final creator = decoded['creator'];
      final operation = decoded['operation'];
      final revision = decoded['revision'];
      final phase = decoded['phase'];
      if (op is! String ||
          op.isEmpty ||
          store is! String ||
          store.isEmpty ||
          db is! String ||
          db.isEmpty ||
          creator is! String ||
          creator.isEmpty ||
          operation is! String ||
          operation.isEmpty ||
          revision is! int ||
          phase is! String ||
          phase.isEmpty) {
        return null;
      }
      final installId = decoded['installationId'];
      if (installId != null && installId is! String) return null;
      final activation = decoded['activation'];
      if (activation != null && activation is! String) return null;
      return {
        'creationOperationId': op,
        'logicalStore': store,
        'dbUuid': db,
        'creator': creator,
        'operation': operation,
        'installationId': installId,
        'revision': revision,
        'phase': phase,
        'activation': activation,
      };
    } catch (_) {
      return null;
    }
  }
}
