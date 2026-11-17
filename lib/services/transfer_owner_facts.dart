// optlink-4.9.1 F6 T2(b) C 행 — Dart가 계산한다(D274 O3, 설계 §8, 총괄 결정 C-2). native는 incarnation과 같은
// 사본·같은 연결에서 읽은 `meta.creation_receipt` 원시 값만 evidence v2 `communityRows.creationReceipt`로 준다.
// 판단은 여기 하나: 기존 판독기(CommunityCreationReceipt·InstallationIdentityPort·CreationScopeRecord)와 F1 규칙
// (`control_bootstrap_inspection.dart:889-935`), 그리고 검토 판정 "F6 cRowMismatch 정의"(RV-D274…opus.md):
// - present: v2 receipt이고 installationId가 UUID인데 (a) 현재 설치 ID가 Present이고 다름, 또는 (b) 현재 설치 ID가
//   strict Absent이고 같은 저장소의 OWNER 생성 기록 family도 strict Absent(v2 receipt는 ID·기록이 있을 때만 써지고
//   둘 다 noBackup이라 기기 이전이 옮기지 않는다 — CREATION-SCOPE.md:51-56, :484-486).
// - absent: receipt 없음(D244 경계 :547-549), 또는 같은 ID(기록 유무와 무관 — 기록 없는 쪽은 생성 판정 A행이 막는다).
// - unreadable: 필요한 판독 하나라도 실패·형식 위반, receipt가 여러 행, v1 receipt(정의 밖 — 총괄 질문 중).
import 'dart:io';

import '../community/community_store.dart' show CommunityCreationReceipt;
import '../community/creation_scope_record.dart';
import '../community/installation_identity_port.dart';
import 'transfer_intake.dart';

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// T2(b) C 행. [installation]·[creationRecord]는 필요할 때만 부른다(receipt가 v2이고 그 판독이 필요할 때).
Future<TransferRead> cRowMismatchFrom(
  TransferCommunityRows rows, {
  required Future<InstallationIdentityRead> Function() installation,
  required Future<TransferRead> Function() creationRecord,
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
    // v1 receipt: 설치 ID가 없어 양성 증명도, 같은 설치 증명도 할 수 없다(정의 밖). 판정이 정해질 때까지 unreadable.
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
      final record = await creationRecord();
      return switch (record) {
        TransferRead.absent => TransferRead.present,
        // ID는 없는데 기록만 있다: 이 설치의 것이라고도 남의 것이라고도 증명되지 않는다.
        TransferRead.present => TransferRead.unreadable,
        TransferRead.unreadable => TransferRead.unreadable,
      };
    case InstallationIdentityUnreadable() || InstallationIdentityUnavailable():
      return TransferRead.unreadable;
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
