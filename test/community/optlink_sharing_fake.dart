// OPTLINK-BACKFILL-SCOPE 새 시험용 가짜 공유 판정. 제품 코드가 아니다.
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:sqflite/sqflite.dart';

/// 주입된 SharingStatusService 대역. 판정·원본을 시험이 직접 쥔다.
class FakeBackfillSharing extends SharingStatusService {
  FakeBackfillSharing({
    this.active = false,
    this.mayQuery = false,
    this.origin = const LocalCaptureOrigin.none(),
  });

  bool active;
  bool mayQuery;
  LocalCaptureOrigin origin;

  @override
  Future<bool> isSharingActive() async => active;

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
}) =>
    LocalCaptureOrigin.tryParse({
      'grant_id': grant,
      'owner_id': owner,
      'dataset_key': dataset,
      'local_dataset_id': local,
      'revocation_revision': 0,
      if (contributor != null) 'contributor_fingerprint': contributor,
    })!;
