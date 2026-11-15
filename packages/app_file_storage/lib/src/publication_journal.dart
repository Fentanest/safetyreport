import 'dart:convert';
import 'dart:io';

/// Durable phase of one journaled no-clobber publication.
enum PublicationPhase { planned, targetDurable, published }

/// One journal record. All fields are identity: a re-entry with any changed
/// field is refused by the owner primitive.
final class PublicationRecord {
  const PublicationRecord({
    required this.format,
    required this.op,
    required this.stage,
    required this.target,
    required this.dev,
    required this.ino,
    required this.hash,
    required this.epoch,
    required this.strategy,
    required this.phase,
    this.programRef,
  });

  /// Journal format that wrote this record (1 = legacy, 2 = scope-era).
  final int format;
  final String op;
  final String stage;
  final String target;
  final int dev;
  final int ino;
  final String hash;
  final int epoch;
  final String strategy;
  final PublicationPhase phase;

  /// Original publication authorization (format2, optlink-4.5 Q-a).
  /// Null in format1 journals and personal format2 journals.
  final Map<String, Object?>? programRef;
}

/// The journal file itself is unreadable (missing bytes, broken JSON, wrong
/// shape). Never confused with "no journal".
class PublicationJournalCorrupt implements Exception {
  const PublicationJournalCorrupt([this.detail]);
  final Object? detail;
  @override
  String toString() => '발행 기록을 읽지 못했어요.';
}

/// Read-only inspection of `<target>.publish-journal`.
///
/// Returns null only when no journal file exists. Any present-but-unreadable
/// journal throws [PublicationJournalCorrupt] — the caller fails closed and
/// never treats it as absence.
abstract final class PublicationJournal {
  static Future<PublicationRecord?> read(String journalPath) async {
    final file = File(journalPath);
    if (!await file.exists()) return null;
    String raw;
    try {
      raw = await file.readAsString();
    } catch (e) {
      throw PublicationJournalCorrupt(e);
    }
    return parse(raw);
  }

  /// 원 raw를 파싱한다. 형식 위반은 [PublicationJournalCorrupt].
  /// 읽기 실패(없음/읽기 오류) 구분은 호출자가 한다.
  static PublicationRecord parse(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) throw const FormatException('not an object');
      final keys = decoded.keys.map((k) => '$k').toSet();
      const base = {
        'format',
        'op',
        'stage',
        'target',
        'dev',
        'ino',
        'hash',
        'epoch',
        'strategy',
        'phase',
      };
      final format = decoded['format'];
      if (format != 1 && format != 2) throw const FormatException('format');
      final expectedKeys = format == 1
          ? base
          : {...base, 'programRef'};
      if (keys.length != expectedKeys.length ||
          !keys.containsAll(expectedKeys)) {
        throw const FormatException('keys');
      }
      Map<String, Object?>? programRef;
      if (format == 2) {
        final ref = decoded['programRef'];
        if (ref != null) {
          if (ref is! Map) throw const FormatException('programRef');
          final recoveryId = ref['recoveryId'];
          final sourceCheckId = ref['sourceCheckId'];
          final candidateEpoch = ref['candidateEpoch'];
          if (recoveryId is! String ||
              recoveryId.isEmpty ||
              sourceCheckId is! String ||
              sourceCheckId.isEmpty ||
              candidateEpoch is! String ||
              candidateEpoch.isEmpty) {
            throw const FormatException('programRef');
          }
          programRef = {
            'recoveryId': recoveryId,
            'sourceCheckId': sourceCheckId,
            'candidateEpoch': candidateEpoch,
          };
        }
      }
      final op = decoded['op'];
      final stage = decoded['stage'];
      final target = decoded['target'];
      final hash = decoded['hash'];
      final strategy = decoded['strategy'];
      final dev = decoded['dev'];
      final ino = decoded['ino'];
      final epoch = decoded['epoch'];
      if (op is! String ||
          op.isEmpty ||
          stage is! String ||
          stage.isEmpty ||
          target is! String ||
          target.isEmpty ||
          hash is! String ||
          hash.isEmpty ||
          strategy is! String ||
          strategy.isEmpty ||
          dev is! int ||
          ino is! int ||
          epoch is! int) {
        throw const FormatException('shape');
      }
      final phase = switch (decoded['phase']) {
        'PLANNED' => PublicationPhase.planned,
        'TARGET_DURABLE' => PublicationPhase.targetDurable,
        'PUBLISHED' => PublicationPhase.published,
        _ => throw const FormatException('phase'),
      };
      return PublicationRecord(
        format: format,
        op: op,
        stage: stage,
        target: target,
        dev: dev,
        ino: ino,
        hash: hash,
        epoch: epoch,
        strategy: strategy,
        phase: phase,
        programRef: programRef,
      );
    } catch (e) {
      if (e is PublicationJournalCorrupt) rethrow;
      throw PublicationJournalCorrupt(e);
    }
  }
}
