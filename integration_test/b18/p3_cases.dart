import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:safetyreport/community/gate/personal_access.dart';
import 'package:safetyreport/main.dart' as product;
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/app_storage_scope.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/secure_storage_migration.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import 'supplement_fixture.dart';

const _fixture = MethodChannel('com.fentanest.mysafetyreport/b18_fixture');
const _files = MethodChannel('com.fentanest.app_file_storage/files');
const _secure = FlutterSecureStorage(aOptions: appSecureStorageOptions);
const _sharedPrefs = 'community_midnight_offset_seconds_v1';
const _sharedSecret = 'community_consent_history_v1:b18-p3';
const _sharedValue = 'B18 synthetic shared value';
const _normal = 'b18_p3_normal_a';
const _normalValue = 'B18 synthetic personal value';
const b18TransferCases = {'105-T2', '105-MOVE', '105-IO', '105-IO-PERSONAL'};

void _log(String event, [Object? value]) =>
    debugPrint('SR_B18_P3_DART_V1 pid=$pid $event ${jsonEncode(value)}');

Future<void> b18CheckWorkManager() async {
  final scheduled = await Workmanager().isScheduledByUniqueName(
    'SR_B18_P3_NO_SUCH_WORK',
  );
  if (scheduled) throw StateError('B18 probe name unexpectedly has work');
  _log('workmanager_query_ok', scheduled);
}

bool b18UsesProductMain(String? caseId) =>
    caseId == '105-V11' || b18TransferCases.contains(caseId);

Future<void> b18RunProductMain(String caseId) async {
  if (b18TransferCases.contains(caseId)) {
    // The previous PID finished the writer before this read. On a first boot
    // or partial quarantine there is no completed record to check yet.
    final id = await _fixture.invokeMethod<String>(
      'stageThreeCompletedTransfer',
    );
    if (id != null) {
      final prefs = await SharedPreferences.getInstance();
      final kept = TransferIntakeRunner.secureQuarantineKey(id, _sharedSecret);
      if (prefs.containsKey(_sharedPrefs) ||
          await _secure.read(key: _sharedSecret) != null ||
          await _secure.read(key: kept) != _sharedValue ||
          await _secure.read(key: _normal) != _normalValue ||
          prefs.getString('b18_p3_personal_pref') != _normalValue) {
        throw StateError('B18 completed quarantine has unexpected key values');
      }
      _log('completed_transfer_values_ok', id);
    }
  }
  _log('product_main', caseId);
  await product.main();
}

Future<void> seedB18StageThree(String caseId) async {
  final readiness = await SecureStorageMigration.checkReady();
  if (readiness != SecureStorageReadiness.ready) {
    throw StateError('B18 fresh v11 storage not ready: ${readiness.name}');
  }
  final prefs = await SharedPreferences.getInstance();
  if (prefs.getBool(AppPrefsKeys.secureStorageV11Initialized) != true ||
      prefs.getBool(AppPrefsKeys.secureStorageV10Migrated) == true) {
    throw StateError('B18 fresh v11 marker missing');
  }
  await _writeChecked(_normal, _normalValue);
  if (caseId == '105-V11') {
    await _writeChecked('b18_p3_normal_b', 'B18 second kept value');
    await _writeChecked('b18_p3_damaged', 'B18 value for the corruption case');
  }
  if (b18TransferCases.contains(caseId)) {
    if (!await prefs.setInt(_sharedPrefs, 32400) ||
        !await prefs.setString('b18_p3_personal_pref', _normalValue)) {
      throw StateError('B18 transfer seed preferences were not written');
    }
    await _writeChecked(_sharedSecret, _sharedValue);
  }
  try {
    // Use today's local date so the personal report list includes the fixture.
    final report = await saveSupplementFixture(completed: false);
    await LocalDbService.upsertReport(
      report.copyWith(
        date: DateTime.now().toIso8601String().substring(0, 10),
        name: 'B18 합성 개인 신고',
      ),
      'traffic',
      '',
    );
    if (caseId == '105-IO-PERSONAL') await _seedPersonalAccess(prefs);
  } finally {
    await LocalDbService.closeDb();
  }

  final documents = await getApplicationDocumentsDirectory();
  final attachments = await PrivateFiles.ensureDirectory(
    Directory(p.join(documents.path, 'attachments', 'b18-p3')),
  );
  await PrivateFiles.writeText(
    File(p.join(attachments.path, 'synthetic.txt')),
    'B18 synthetic saved attachment\n',
  );
}

Future<void> _seedPersonalAccess(SharedPreferences prefs) async {
  const account = 'b18-offline-fixture';
  const member = '910001';
  const epoch = 'b18-p3-fixture';
  const session = OfficialSession(
    token: 'b18-synthetic',
    username: account,
    epoch: epoch,
    cookies: {},
  );
  if (!await prefs.setString(AppPrefsKeys.appMode, 'standalone') ||
      !await prefs.setString(AppPrefsKeys.standaloneUsername, account) ||
      !await prefs.setString(AppPrefsKeys.officialSessionEpoch, epoch) ||
      !await prefs.setString(DirectKakaoOwner.prefsMemberIdKey, member)) {
    throw StateError('B18 personal-access seed preferences were not written');
  }
  await _writeChecked(
    StandaloneAuthService.sessionStorageKey,
    session.encode(),
  );
  await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, member);
  final personal = await checkPersonalAccess(
    officialAccountId: () async => account,
  );
  if (!personal.allowed) {
    throw StateError('B18 personal access preflight: ${personal.status.name}');
  }
  _log('personal_access_preflight', personal.status.name);
}

Future<void> _writeChecked(String key, String value) async {
  await _secure.write(key: key, value: value);
  if (await _secure.read(key: key) != value) {
    throw StateError('B18 v11 round-trip failed');
  }
}

Future<void> b18CheckTransferSeed() async {
  final keys = await TransferIntakeRunner.readSharedPrefsEvidence(
    await SharedPreferences.getInstance(),
  );
  final wire = await _files.invokeMethod<Object?>(
    TransferChannel.evidence,
    TransferChannel.arguments(TransferChannel.evidence, {
      'sharedFiles': transferSharedFiles,
    }),
  );
  final evidence = TransferEvidence.fromWire(
    wire,
    expectedSharedFiles: transferSharedFiles,
    sharedPrefsKeys: keys,
  );
  if (evidence == null) throw StateError('B18 transfer evidence is invalid');
  final decisive = {
    'nativeControlFamily': evidence.nativeControlFamily.name,
    'ownerCreationRecord': evidence.ownerCreationRecord.name,
    'attestationSequence': evidence.attestationSequence.name,
    'nativeWorkState': evidence.nativeWorkState.name,
  };
  final decision = decideTransfer(evidence);
  _log('transfer_preflight', {
    'decisive': decisive,
    'sharedDb': evidence.sharedFiles['databases/community.db']?.name,
    'route': decision is TransferredIn
        ? decision.route.name
        : decision.runtimeType.toString(),
  });
  if (evidence.sharedFiles['databases/community.db'] != TransferRead.present ||
      decisive.values.any((read) => read != TransferRead.absent.name) ||
      decision is! TransferredIn ||
      decision.route != TransferRoute.decisiveAbsent ||
      decision.content != TransferContent.sharedFiles) {
    throw StateError(
      'B18 transfer seed did not meet decisiveAbsent/sharedFiles',
    );
  }
}
