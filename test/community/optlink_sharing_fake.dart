import 'dart:convert';

import 'package:crypto/crypto.dart';
// OPTLINK-BACKFILL-SCOPE 새 시험용 가짜 공유 판정. 제품 코드가 아니다.
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:sqflite/sqflite.dart';

/// 주입된 SharingStatusService 대역. 판정·원본을 시험이 직접 쥔다.
class FakeBackfillSharing extends SharingStatusService {
  FakeBackfillSharing({
    this.active = false,
    this.mayQuery = false,
    this.origin = const LocalCaptureOrigin.none(),
    this.onSharingActiveCheck,
  });

  bool active;
  bool mayQuery;
  LocalCaptureOrigin origin;

  /// 시험이 «run이 공유 게이트까지 왔다»를 완료 신호로 받기 위한 콜백(제품 동작 없음).
  final void Function()? onSharingActiveCheck;

  @override
  Future<SharingStatus> check() async => SharingStatus(
    mayQueryServer: mayQuery,
    server: active
        ? SharingServerDecision.allowed
        : SharingServerDecision.denied,
  );

  @override
  Future<bool> isSharingActive() async {
    onSharingActiveCheck?.call();
    return active;
  }

  @override
  Future<bool> mayQueryServer() async => mayQuery;

  @override
  Future<LocalCaptureOrigin> readLocalCaptureOrigin({
    String? currentOwnerId,
    String? currentLocalDatasetId,
  }) async => origin;

  @override
  Future<LocalCaptureOrigin> recheckLocalCaptureOrigin(
    LocalCaptureOrigin original, {
    DatabaseExecutor? executor,
  }) async => origin;
}

/// 같은 grant의 관측 근거. owner는 서버 계정 지문 자리, contributor는 폰 context 지문 자리.
LocalCaptureOrigin originFor({
  required String grant,
  required String owner,
  String? contributor,
  required String dataset,
  required String local,
  String? dbIncarnation,
}) =>
    LocalCaptureOrigin.tryParse({
      'grant_id': grant,
      'owner_id': owner,
      'dataset_key': dataset,
      'local_dataset_id': local,
      'revocation_revision': 0,
      'contributor_fingerprint': ?contributor,
      'db_incarnation': dbIncarnation,
      'recorded_at': '2026-10-25T01:00:00.000Z',
    })!;

/// 제품 저장 검증(`UploadScope.validate`)과 같은 규칙의 계정 지문: owner에서 유도한다.
String fingerprintForOwner(String owner) => sha256
    .convert(utf8.encode('sr-community-account|v1|$owner'))
    .toString()
    .substring(0, 32);
