import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:safetyreport/community/gate/gate_state.dart'
    show datasetKeyForOfficialId;
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/server_error_message.dart';
import 'package:safetyreport/services/standalone_auto_sync_service.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'dart:io';
import 'dart:convert';
import 'package:safetyreport/community/capture/community_capture.dart'
    as capture;
import '../community/upload_control_test.dart' as fixture;
import 'dart:async';
import '../support/kakao_owner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  late Directory dir;
  late CommunityStore store;
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_inventory_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.projectNamespaceForTest = fixture.kNs;
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => 0;
    StandaloneApiService.detailForTest = (_) async =>
        throw const SocketException('synthetic offline');
    final db = await LocalDbService.db;
    await stampOwner(db);
    await db.insert('reports', {
      'ID': '001',
      '신고번호': 'SPP-synthetic',
      'category': 'traffic',
    });
    await db.insert('report_raw', {
      'ID': '001',
      'raw_content': '합성\n원문',
      'raw_type': 'json',
      'saved_at': 1,
    });
    await db.insert('report_override', {
      'ID': '001',
      'column_name': '신고명',
      'value': '',
      'updated_at': 1,
    });
  });
  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  final failures = <String, Object Function()>{
    for (final code in ['interrupted', 'tls', 'locked', 'future_unknown_code'])
      'T($code)': () => OfficialIosTransportException(code),
    'P': () => OfficialIosIdentityPending(),
  };
  for (final stage in ['total', 'page', 'detail']) {
    for (final entry in failures.entries) {
      test('iPhone ${entry.key} at $stage stops the run with its own notice', () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        var listCalls = 0, detailCalls = 0;
        StandaloneApiService.listForTest = (_, _) async {
          listCalls++;
          if (stage == 'total' || (stage == 'page' && listCalls > 1)) {
            throw entry.value();
          }
          return {
            'totalCnt': 2,
            'result': [
              {'C_NO': '002'},
              {'C_NO': '003'},
            ],
          };
        };
        StandaloneApiService.detailForTest = (_) async {
          detailCalls++;
          throw entry.value();
        };
        final result = await SyncEngine.start(backgroundWorker: true);
        final notice = (entry.value() as UserFacingError).userMessage;
        expect(result.failed, isTrue);
        expect(result.errorMessage, contains(notice));
        // 다음 쪽·다음 신고로 넘어가거나 같은 요청을 다시 보내지 않는다.
        expect(detailCalls, stage == 'detail' ? 1 : 0);
        expect(listCalls, stage == 'total' ? 1 : 2);
      });
    }
  }
}
