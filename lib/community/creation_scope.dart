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

  /// open 경로용 record 확보 port. 자세한 규칙은 위 문서 참조.
  /// [target]은 정식 경로가 아니어도 된다 — 안에서 정규화한다.
  static Future<CreationGenesisBinding?> ensureForOpen(String target) async {
    try {
      final canonicalTarget = await CreationScopeRecord.canonicalize(target);
      final root = CreationScopeRecord.rootFor(canonicalTarget);
      await root.create(recursive: true);
      final file = CreationScopeRecord.fileFor(canonicalTarget);
      if (await file.exists()) {
        final decoded = CreationScopeRecord.decode(await file.readAsString());
        if (decoded == null) return null;
        if (decoded['logicalStore'] != canonicalTarget) return null;
        return CreationGenesisBinding(
          creationOperationId: decoded['creationOperationId'] as String,
          dbUuid: decoded['dbUuid'] as String,
        );
      }
      final binding = CreationGenesisBinding(
        creationOperationId: _newUuidV4(),
        dbUuid: _newUuidV4(),
      );
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(
        CreationScopeRecord.encode(
          creationOperationId: binding.creationOperationId,
          logicalStore: canonicalTarget,
          stage: '$canonicalTarget.publish-stage',
          dbUuid: binding.dbUuid,
          creator: 'community-store',
          operation: 'first-open',
        ),
        flush: true,
      );
      await tmp.rename(file.path);
      return binding;
    } catch (_) {
      return null;
    }
  }
}
