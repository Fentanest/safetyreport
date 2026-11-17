// optlink-4.9.1 F6 T2(b) C 행 — Dart가 계산한다(D274 O3, 설계 §8, 총괄 결정 C-2). native는 incarnation과 같은
// 사본·같은 연결에서 읽은 `meta.creation_receipt` 원시 값만 evidence v2 `communityRows.creationReceipt`로 준다.
// 판단은 여기 하나: 기존 판독기(CommunityCreationReceipt·InstallationIdentityPort·CreationScopeRecord)와 F1 규칙
// (`control_bootstrap_inspection.dart:889-935`), 그리고 검토 판정 "F6 cRowMismatch 정의"(RV-D274…opus.md):
// - present: v2 receipt이고 installationId가 UUID인데 (a) 현재 설치 ID가 Present이고 다름, 또는 (b) 현재 설치 ID가
//   strict Absent이고 같은 저장소의 OWNER 생성 기록 family도 strict Absent(v2 receipt는 ID·기록이 있을 때만 써지고
//   둘 다 noBackup이라 기기 이전이 옮기지 않는다 — CREATION-SCOPE.md:51-56, :484-486).
// - absent: receipt 없음(D244 경계 :547-549), 또는 같은 ID(기록 유무와 무관 — 기록 없는 쪽은 생성 판정 A행이 막는다).
// - unreadable: 필요한 판독 하나라도 실패·형식 위반, receipt가 여러 행, v1 receipt(계약 E9-3: v1 = unreadable; 출고 v2.0.0~v2.7.5에는 receipt 코드가 없어 v1을 쓴 출고 판 0).
import 'dart:io';

import '../community/community_store.dart' show CommunityCreationReceipt;
import '../community/creation_scope_record.dart';
import '../community/installation_identity_port.dart';
import 'transfer_intake.dart';

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// 같은 저장소의 OWNER 생성 기록을 엄격히 읽은 결과(`CreationScopeRecord.decode`, 사본 판독기 0).
sealed class CreationRecordRead {
  const CreationRecordRead();
}

/// family(`.creation-record.json`·`.tmp`·`.bak`)가 하나도 없다.
final class CreationRecordAbsent extends CreationRecordRead {
  const CreationRecordAbsent();
}

/// 본 기록을 엄격 판독했다(고정 키 13개·형식 정상).
final class CreationRecordPresent extends CreationRecordRead {
  const CreationRecordPresent(this.record);
  final Map<String, Object?> record;
}

/// 읽지 못했거나 형식 위반, 또는 본 기록 없이 `.tmp`·`.bak`만 있다(엄격 판독이 아니다).
final class CreationRecordUnreadable extends CreationRecordRead {
  const CreationRecordUnreadable();
}

/// T2(b) C 행. [installation]·[creationRecord]는 필요할 때만 부른다(receipt가 v2이고 그 판독이 필요할 때).
Future<TransferRead> cRowMismatchFrom(
  TransferCommunityRows rows, {
  required Future<InstallationIdentityRead> Function() installation,
  required Future<CreationRecordRead> Function() creationRecord,
}) async {
  switch (rows.state) {
    case TransferRead.absent:
      return TransferRead.absent; // community.db 없음: 옮겨 온 공유 DB가 없다.
    case TransferRead.unreadable:
      return TransferRead.unreadable;
    case TransferRead.present:
  }
  final receipts = rows.creationReceipt!;
  if (receipts.isEmpty) return TransferRead.absent;
  if (receipts.length != 1) return TransferRead.unreadable;
  final raw = receipts.single;
  if (raw is! String || raw.isEmpty) return TransferRead.unreadable;
  final receipt = CommunityCreationReceipt.parse(raw);
  if (receipt == null) return TransferRead.unreadable;
  final receiptId = receipt.installationId;
  if (receipt.creationOperationId == null) {
    // v1 receipt: 설치 ID가 없어 양성 증명도, 같은 설치 증명도 할 수 없다. 계약 E9-3에 따라 unreadable.
    return TransferRead.unreadable;
  }
  if (receiptId == null || !_uuid.hasMatch(receiptId)) {
    return TransferRead.unreadable;
  }
  final InstallationIdentityRead current;
  try {
    current = await installation();
  } catch (_) {
    return TransferRead.unreadable;
  }
  switch (current) {
    case InstallationIdentityPresent(:final installId):
      return installId == receiptId
          ? TransferRead.absent
          : TransferRead.present;
    case InstallationIdentityAbsent():
      final CreationRecordRead record;
      try {
        record = await creationRecord();
      } catch (_) {
        return TransferRead.unreadable;
      }
      return switch (record) {
        CreationRecordAbsent() => TransferRead.present,
        CreationRecordUnreadable() => TransferRead.unreadable,
        CreationRecordPresent(record: final r) => _pairFromIdentity(receipt, r),
      };
    case InstallationIdentityUnreadable() || InstallationIdentityUnavailable():
      return TransferRead.unreadable;
  }
}

/// 현재 설치 ID는 strict Absent인데 생성 기록이 있다(총괄 결정 `[D274-R2-CROW]`, 검토 `[RV-CROW-CHOICE1]`).
/// 정체(op·D·logicalStore·설치 ID)만 견준다 — 단계·revision·activation은 견주지 않는다(기록 ACTIVATING + receipt
/// PREPARED는 정상 끊김 창). 기록에 설치 ID가 없으면 견줄 수 없어 unreadable.
TransferRead _pairFromIdentity(
  CommunityCreationReceipt receipt,
  Map<String, Object?> record,
) {
  final recordId = record['installationId'];
  if (recordId is! String || recordId.isEmpty) return TransferRead.unreadable;
  final same =
      record['creationOperationId'] == receipt.creationOperationId &&
      record['dbUuid'] == receipt.dbUuid &&
      record['logicalStore'] == receipt.logicalStore &&
      recordId == receipt.installationId;
  return same ? TransferRead.absent : TransferRead.present;
}

/// 같은 저장소의 OWNER 생성 기록을 엄격히 읽는다(기존 판독기 `CreationScopeRecord.decode`).
Future<CreationRecordRead> creationRecordRead(
  String communityPath, {
  String? scopeRoot,
}) async {
  try {
    final canonical = await CreationScopeRecord.canonicalize(communityPath);
    final file = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
    if (await CreationScopeRecord.slotExists(file)) {
      final decoded = CreationScopeRecord.decode(await file.readAsString());
      return decoded == null
          ? const CreationRecordUnreadable()
          : CreationRecordPresent(decoded);
    }
    return switch (await creationRecordFamilyRead(
      communityPath,
      scopeRoot: scopeRoot,
    )) {
      TransferRead.absent => const CreationRecordAbsent(),
      // 본 기록 없이 .tmp·.bak만: 엄격 판독된 기록이 아니다.
      TransferRead.present ||
      TransferRead.unreadable => const CreationRecordUnreadable(),
    };
  } catch (_) {
    return const CreationRecordUnreadable();
  }
}

/// 같은 저장소의 OWNER 생성 기록 family(`<key>.creation-record.json`·`.tmp`·`.bak`)가 있는가. 목록으로 증명한다
/// (CreationScopeRecord와 같은 규칙). 하나라도 있으면 present, 판독 실패는 unreadable.
Future<TransferRead> creationRecordFamilyRead(
  String communityPath, {
  String? scopeRoot,
}) async {
  try {
    final canonical = await CreationScopeRecord.canonicalize(communityPath);
    final file = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot,
    );
    final key = CreationScopeRecord.keyFor(canonical);
    for (final name in [
      CreationScopeRecord.fileName(key),
      CreationScopeRecord.tmpName(key),
      CreationScopeRecord.bakName(key),
    ]) {
      if (await CreationScopeRecord.slotExists(
        File('${file.parent.path}/$name'),
      )) {
        return TransferRead.present;
      }
    }
    return TransferRead.absent;
  } catch (_) {
    return TransferRead.unreadable;
  }
}
