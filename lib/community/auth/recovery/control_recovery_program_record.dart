// D221 (K1 회신 2, RECOVERY-QA :59 "Source must actually durably store it first", :61-67 "A new OS process
// validates the actual retained original … and expected current transition"): the source's durable record of
// the RecoveryProgram it is about to notify. It is written BEFORE sourceVerified, so a new OS process — whose
// observe reports awaiting_source again while native's journal already holds the applied program — continues
// with the SAME program after checking that the current auth records are that program or its expected
// completion. Native refuses a different program with fault/pending_inconsistent.
//
// One slot per community store under the creation-scope no-backup root (the D228 record's root), named by the
// same canonical-store key. Written through the OWNER private-file module (atomic replace). The record is the
// program's description only; it grants nothing. Unreadable/malformed is a typed failure, never absence.
import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart' show PrivateFiles;
import 'package:path/path.dart' as p;

import '../../campaign/control/control_recovery_types.dart';
import '../../campaign/control/control_v2_codec.dart';
import '../../creation_scope_record.dart';

/// The retained record as read for one recovery.
sealed class RetainedRecoveryProgram {
  const RetainedRecoveryProgram();
}

/// No record slot: this store has not notified a control-only program yet.
final class RetainedProgramAbsent extends RetainedRecoveryProgram {
  const RetainedProgramAbsent();
}

/// The record of THIS recovery (same recoveryId and candidateEpoch).
final class RetainedProgramPresent extends RetainedRecoveryProgram {
  const RetainedProgramPresent(this.program);
  final RecoveryProgram program;
}

/// A record of another (earlier) recovery operation of this store. Native's recoveryId is authoritative: a new
/// operation starts its own record.
final class RetainedProgramOther extends RetainedRecoveryProgram {
  const RetainedProgramOther();
}

/// The slot exists but cannot be read, or its content is not a valid record. Never treated as absent.
final class RetainedProgramFailed extends RetainedRecoveryProgram {
  const RetainedProgramFailed(this.reason);

  /// `recovery_record_unreadable` | `recovery_record_malformed`.
  final String reason;
}

final class ControlRecoveryProgramRecord {
  ControlRecoveryProgramRecord({
    required String communityPath,
    String? scopeRoot,
  }) : _communityPath = communityPath,
       _scopeRoot = scopeRoot;

  static const suffix = '.control-recovery-program.json';
  final String _communityPath;
  final String? _scopeRoot;

  Future<File> _file() async {
    final canonical = await CreationScopeRecord.canonicalize(_communityPath);
    final root = _scopeRoot ?? await CreationScopeRoots.resolve();
    return File(
      p.join(root, '${CreationScopeRecord.keyFor(canonical)}$suffix'),
    );
  }

  Future<RetainedRecoveryProgram> read({
    required String recoveryId,
    required String candidateEpoch,
  }) async {
    final File file;
    try {
      file = await _file();
      if (!await CreationScopeRecord.slotExists(file)) {
        return const RetainedProgramAbsent();
      }
    } catch (_) {
      return const RetainedProgramFailed('recovery_record_unreadable');
    }
    final String raw;
    try {
      raw = await file.readAsString();
    } catch (_) {
      return const RetainedProgramFailed('recovery_record_unreadable');
    }
    try {
      final record = jsonDecode(raw);
      if (record is! Map ||
          record.length != 4 ||
          record['formatVersion'] != 1 ||
          record['recoveryId'] is! String ||
          record['candidateEpoch'] is! String) {
        return const RetainedProgramFailed('recovery_record_malformed');
      }
      final program = RecoveryProgram.fromWire(record['program']);
      if (record['recoveryId'] != recoveryId ||
          record['candidateEpoch'] != candidateEpoch) {
        return const RetainedProgramOther();
      }
      return RetainedProgramPresent(program);
    } on FormatException {
      return const RetainedProgramFailed('recovery_record_malformed');
    } on ControlV2ProtocolError {
      return const RetainedProgramFailed('recovery_record_malformed');
    }
  }

  /// Durably records [program] for this recovery (atomic replace of the slot). Throws on failure: the caller
  /// must not notify a program it could not record.
  Future<void> write({
    required String recoveryId,
    required String candidateEpoch,
    required RecoveryProgram program,
  }) async {
    final file = await _file();
    await PrivateFiles.writeText(
      file,
      controlV2Canonical({
        'formatVersion': 1,
        'recoveryId': recoveryId,
        'candidateEpoch': candidateEpoch,
        'program': program.toWire(),
      }),
    );
  }
}
