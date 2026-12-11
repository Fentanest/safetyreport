import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart'
    show
        DatabaseFiles,
        DatabaseStorage,
        PrivateFileHold,
        PrivateFileHoldBusy,
        PrivateFiles;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/auth/same_account_resolution.dart';
import 'package:safetyreport/community/auth/official_account_change_completion.dart';
import 'package:safetyreport/community/gate/account_change_contract.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption.dart';
import 'package:safetyreport/community/campaign/control/legacy_producer_inventory.dart';
import 'package:safetyreport/community/client_notice.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_assembly.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/sharing/first_share_confirmation.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/ownership/admission.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/upload/community_ingest_client.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride, debugPrint;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/main.dart' show MainNavigationScreen, SafetyReportApp, StartupLoadingApp, StartupLoadingScreen;
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/widgets/report_detail_sheet.dart';
import 'package:safetyreport/widgets/report_list_card.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/reconfirmation/official_account_reconfirmation.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/community/reconfirmation/cloud_writer_recovery.dart' show readOfficialSaveCandidate, recoverRetainedCloudWriter;
import 'package:safetyreport/community/v3/normal_capture_bridge.dart';
import 'package:safetyreport/community/v3/normal_writer.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/reconfirmation/post_bind_reapproval.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/widgets/writer_reconnect_notice.dart';
import 'package:safetyreport/widgets/device_sharing_status.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_execution.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/d370_alias_evidence.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_gateway.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_store.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_activation_port.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report_map.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/report_map_screen.dart';
import 'package:safetyreport/screens/sharing_reconfirmation_view.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/official_account_change_display.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:safetyreport/services/support_links.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/app_version.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
// ignore: depend_on_referenced_packages, implementation_imports
import 'package:sqflite_common/src/mixin/factory.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:safetyreport/community/gate/status_verification.dart';

import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import '../../fake_account.dart' show fakeTakeoverProof, takeoverFixtureTarget;
import '../../ownership/common_status_test.dart' as ownwire;
import '../../sharing_fixture.dart';
import '../../../support/control_v2_native_process.dart';
import '../../../support/d422_host_fixture.dart';
import '../../../support/kakao_owner.dart';

const _d = '37c8c2a0-2c09-47a2-8fcb-c6206ff02ed8';
const _member = '12345';
const _files = MethodChannel('com.fentanest.app_file_storage/files');

class _ResumeLocation extends ReportMapLocationGateway {
  bool granted = false;

  @override
  Future<bool> isPermissionGranted() async => granted;

  @override
  Future<bool> isServiceEnabled() async => true;

  @override
  Future<Position?> getLastKnownPosition() async => null;

  @override
  Future<Position> getCurrentPosition() async => Position(
    latitude: 37.5,
    longitude: 127.03,
    timestamp: DateTime.now(),
    accuracy: 5,
    altitude: 0,
    altitudeAccuracy: 0,
    heading: 0,
    headingAccuracy: 0,
    speed: 0,
    speedAccuracy: 0,
  );
}

class _BlankTileProvider extends TileProvider {
  @override
  ImageProvider getImage(
    TileCoordinates coordinates,
    TileLayer options,
  ) => MemoryImage(
    base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
    ),
  );
}

class _D422ReportProvider extends ReportProvider {
  _D422ReportProvider({this.username = D422HostFixture.user});
  final String username;

  @override
  AppMode get appMode => AppMode.standalone;

  @override
  String get standaloneUsername => username;
}

class _D422FixturePaths extends PathProviderPlatform {
  _D422FixturePaths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationDocumentsPath() async => '$root/docs';
}

class _OfficialPortalLoginClient implements HttpClient {
  @override
  set connectionTimeout(Duration? value) {}

  @override
  Future<HttpClientRequest> getUrl(Uri uri) async {
    expect(uri.path, '/api/v1/common/rsa/getPublicKey');
    return _OfficialPortalLoginRequest(
      jsonEncode({
        'RSAModulus': List.filled(128, 'c7').join(),
        'RSAExponent': '10001',
      }),
    );
  }

  @override
  Future<HttpClientRequest> postUrl(Uri uri) async {
    expect(uri.path, '/oauth/token');
    return _OfficialPortalLoginRequest(
      '{"access_token":"synthetic","expires_in":3600}',
    );
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _OfficialPortalLoginHeaders implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _OfficialPortalLoginRequest implements HttpClientRequest {
  _OfficialPortalLoginRequest(this.body);
  final String body;

  @override
  final HttpHeaders headers = _OfficialPortalLoginHeaders();

  @override
  final List<Cookie> cookies = [];

  @override
  void write(Object? value) {}

  @override
  Future<HttpClientResponse> close() async =>
      _OfficialPortalLoginResponse(body);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _OfficialPortalLoginResponse extends StreamView<List<int>>
    implements HttpClientResponse {
  _OfficialPortalLoginResponse(String body)
    : super(Stream.value(utf8.encode(body)));

  @override
  int get statusCode => 200;

  @override
  List<Cookie> get cookies => [Cookie('JSESSIONID', 'synthetic')];

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _CutReapprovalPrefs extends InMemorySharedPreferencesStore {
  _CutReapprovalPrefs(super.data, {required this.afterWrite}) : super.withData();

  final bool afterWrite;
  bool armed = true;
  void Function()? afterPublication;

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (armed && key == 'flutter.$processingIdentityKey') {
      armed = false;
      if (afterWrite) await super.setValue(type, key, value);
      throw StateError('fixture interrupted during access publication');
    }
    final saved = await super.setValue(type, key, value);
    if (saved && key == 'flutter.$processingIdentityKey') {
      afterPublication?.call();
    }
    return saved;
  }
}

class _D422TestUploader implements CommunityUploader {
  const _D422TestUploader(this.upload, {this.result});
  final Future<void> Function() upload;
  final UploadRunResult Function()? result;

  @override
  Future<UploadRunResult> requestCommunityUpload(String trigger) async {
    expect(trigger, result == null ? 'recovery' : anyOf('recovery', 'realtime'));
    await upload();
    return result?.call() ?? const UploadRunResult(runId: 'd422-fixture', result: 'sent');
  }

  @override
  Future<DateTime?> nextDueAt() async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Transferred implements LegacyTransferEvidenceSource {
  @override
  Future<LegacyTransferEvidence> read(String store) async =>
      const LegacyTransferEvidence(
        judgment: LegacyTransferJudgment.transferred,
        quarantine: NoQuarantineManifest(),
      );
}

class _GuardedBind implements BootstrapFirstBind {
  const _GuardedBind(
    this.owner,
    this.identity,
    this.scope,
    this.path,
    this.host,
    this.alias,
    this.onPhase,
  );
  final OwnerLegacyIntakeReader owner;
  final CreationIdentityReader identity;
  final String scope, path;
  final ControlV2NativeProcess host;
  final bool alias;
  final void Function(_ActivationCut)? onPhase;
  @override
  Future<T> bind<T>({
    required String capability,
    required String dbUuid,
    required Future<Map<String, Object?>> Function() nativeStatus,
    required Future<T> Function() verify,
  }) async {
    final evidence = (await owner.read(path)).ownerEvidence!;
    return evidence.protect(() async {
      await evidence.verify();
      return ActivationFirstBind(
        owner: _CheckpointActivation(
          FileCreationActivationPort(scopeRoot: scope),
          onPhase,
        ),
        identity: identity,
      ).bind(
        capability: capability,
        dbUuid: dbUuid,
        nativeStatus: nativeStatus,
        verify: () async {
          if (alias) {
            final wrong = await host.command({
              'op': 'd370_first_bind_check',
              'dbUuid': 'edb8922d-d6fd-43aa-a507-c3aeb7cc6907',
            });
            expect(wrong['code'], 'CompletionMismatch');
          }
          return verify();
        },
      );
    });
  }
}

enum _ActivationCut { activating, sqlActivated, activated }

enum _NoticeCut { sourceVerified, pendingResolved }

class _CheckpointActivation implements CreationActivationPort {
  const _CheckpointActivation(this.inner, this.onPhase);
  final CreationActivationPort inner;
  final void Function(_ActivationCut)? onPhase;

  @override
  Future<OwnerCreationGuard> acquire({
    required String logicalStore,
    required String controlBootstrap,
  }) async => _CheckpointGuard(
    await inner.acquire(
      logicalStore: logicalStore,
      controlBootstrap: controlBootstrap,
    ),
    onPhase,
  );
}

class _CheckpointGuard implements OwnerCreationGuard {
  const _CheckpointGuard(this.inner, this.onPhase);
  final OwnerCreationGuard inner;
  final void Function(_ActivationCut)? onPhase;
  @override
  Future<CreationRecordObservation> observe() => inner.observe();

  @override
  Future<CreationRecordObservation> pinActivating(
    CreationActivationBinding binding,
  ) async {
    final value = await inner.pinActivating(binding);
    onPhase?.call(_ActivationCut.activating);
    return value;
  }

  @override
  Future<CreationRecordObservation> commitSqlActivated() async {
    final value = await inner.commitSqlActivated();
    onPhase?.call(_ActivationCut.sqlActivated);
    return value;
  }

  @override
  Future<CreationRecordObservation> persistExternalActivated() async {
    final value = await inner.persistExternalActivated();
    onPhase?.call(_ActivationCut.activated);
    return value;
  }

  @override
  Future<void> release() => inner.release();
}

Future<void> _seedWork(String path) async {
  final db = await databaseFactoryFfi.openDatabase(path);
  try {
    await db.execute('PRAGMA user_version=24');
    for (final name in [
      'Dependency',
      'WorkProgress',
      'Preference',
      'SystemIdInfo',
    ]) {
      await db.execute('CREATE TABLE $name (x TEXT)');
    }
    await db.execute(
      'CREATE TABLE WorkSpec(id TEXT PRIMARY KEY, worker_class_name TEXT)',
    );
    await db.execute('CREATE TABLE WorkTag(tag TEXT, work_spec_id TEXT)');
    await db.execute(
      'CREATE TABLE WorkName(name TEXT PRIMARY KEY, work_spec_id TEXT)',
    );
    await db.execute(
      'CREATE TABLE room_master_table(id INTEGER PRIMARY KEY, identity_hash TEXT)',
    );
    await db.execute(
      "INSERT INTO room_master_table VALUES(42,'08b926448d86528e697981ddd30459f7')",
    );
    await db.execute(
      "INSERT INTO WorkSpec VALUES('fixture','dev.fluttercommunity.workmanager.BackgroundWorker')",
    );
    await db.execute(
      "INSERT INTO WorkName VALUES('community-upload-periodic','fixture')",
    );
  } finally {
    await db.close();
  }
}

List<int> _v1Pin() {
  final coverage =
      (ControlV2Contract.instance.schema['x-sourceEvidenceRules']
              as Map)['coverage']
          as Map;
  final groups =
      (coverage['nativeReplyAggregation'] as Map)['byReadKey'] as Map;
  return utf8.encode(
    jsonEncode({
      'format': 1,
      'legacyRow': null,
      'audit': {
        'coverageRevision': coverage['coverageRevision'],
        'catalogSha256':
            'b7d9a21b1ea3cdadcf7b67fbc8285a71ce80bd2df98c5e1b8d07be9c222126ee',
        'sources': {
          for (final key in groups.values.expand((values) => values as List))
            key: {'native.shared_work', 'native.shared_worklogs'}.contains(key)
                ? 'malformed'
                : 'absent',
        },
      },
    }),
  );
}

enum _RecheckTamper {
  personalFile,
  sharedFile,
  otherOwner,
  revocation,
  installation,
  reset,
  corruptWorkLogs,
}

Future<void> _replace(String path) async {
  final copy = await File(path).copy('$path.fixture-replacement');
  await copy.rename(path);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  for (final (flow, held, loseSeal, fresh, cut, tamper, notice, activation) in [
    ('D422 actual change rejects current journal mixed into old local', false, false, false, null, null, null, null),
    ('D422 actual change rejects an unrecognized stored connection', false, false, false, null, null, null, null),
    ('D422 actual change inquiry after missing fence', false, false, false, null, null, null, null),
    ('D422 actual change rejects journal from an unproven connection', false, false, false, null, null, null, null),
    ('D422 K20 same account next change excludes closed scopes', false, false, false, null, null, null, null),
    ('D422 K20 same account next change retains pending scopes', false, false, false, null, null, null, null),
    ('D422 actual change inquiry with original', false, false, false, null, null, null, null),
    ('D422 actual change inquiry with unreadable range', false, false, false, null, null, null, null),
    ('D422 actual change local commit interrupted', false, false, false, null, null, null, null),
    ('D422 actual change explicitly confirmed', false, false, false, null, null, null, null),
    ('D422 actual change lost finish response', false, false, false, null, null, null, null),
    ('D422 actual change already completed', false, false, false, null, null, null, null),
    ('D422 K20 same account three observations', false, false, false, null, null, null, null),
    ('D422 K20 same account two observations', false, false, false, null, null, null, null),
    ('D422 S20 retained writer takeover', false, false, false, null, null, null, null),
    ('D422 S20 reclaim round trip', false, false, false, null, null, null, null),
    ('D422 S20 preserved headless denial', false, false, false, null, null, null, null),
    ('D422 S20 R-c manual save', false, false, false, null, null, null, null),
    ('D422 S20 R-c process cut', false, false, false, null, null, null, null),
    ('D422 S20 R-c reclaimed writer', false, false, false, null, null, null, null),
    ('D422 S20 R-c repeated takeover', false, false, false, null, null, null, null),
    ('D422 S20 cloud recovery after one takeover', false, false, false, null, null, null, null),
    ('D422 S20 cloud recovery after repeated takeover', false, false, false, null, null, null, null),
    ('D422 S20 R-c legacy stalled', false, false, false, null, null, null, null),
    ('D422 S20 live context', false, false, false, null, null, null, null),
    ('D422 S20 live context with promoted capture origin', false, false, false, null, null, null, null),
    ('D422 S20 maintenance after 271 overwrite', false, false, false, null, null, null, null),
    ('D422 S20 maintenance screen-off after 271 overwrite', false, false, false, null, null, null, null),
    ('D422 S20 maintenance without prior reapproval', false, false, false, null, null, null, null),
    (
      'D422 S20 open stores through continuation',
      false,
      false,
      false,
      null,
      null,
      null,
      null,
    ),
    (
      'D422 S20 competing creation hold through continuation',
      false,
      false,
      false,
      null,
      null,
      null,
      null,
    ),
    ('D422 L28', true, false, false, null, null, null, null),
    ('D422 L28 interrupted login', true, false, false, null, null, null, null),
    ('get-first live', false, false, false, null, null, null, null),
    ('observe-first held', true, false, false, null, null, null, null),
    (
      'lost seal reply and process death',
      false,
      true,
      false,
      null,
      null,
      null,
      null,
    ),
    ('new producer pin', false, false, true, null, null, null, null),
    for (final phase in D370AliasCheckpoint.values)
      (
        'process death at ${phase.name}',
        false,
        false,
        false,
        phase,
        null,
        null,
        null,
      ),
    for (final fault in _RecheckTamper.values)
      (
        'refuses restart after ${fault.name}',
        false,
        true,
        false,
        null,
        fault,
        null,
        null,
      ),
    for (final step in _NoticeCut.values)
      (
        'process death after ${step.name}',
        true,
        false,
        false,
        null,
        null,
        step,
        null,
      ),
    for (final step in _ActivationCut.values)
      (
        'process death at activation ${step.name}',
        false,
        false,
        false,
        null,
        null,
        null,
        step,
      ),
  ]) {
    final actualChange = flow.startsWith('D422 actual change');
    final liveContext = flow.startsWith('D422 S20');
    final officialSave = flow.startsWith('D422 S20 R-c');
    final maintenance = flow.startsWith('D422 S20 maintenance');
    final after271 = flow.endsWith('271 overwrite');
    final screenOff = flow.contains('maintenance screen-off');
    final retainedTakeover = flow == 'D422 S20 retained writer takeover';
    final repeatedSave = flow.endsWith('R-c repeated takeover');
    final cloudRecovery = flow.startsWith('D422 S20 cloud recovery');
    final repeatedRecovery = cloudRecovery && flow.endsWith('repeated takeover');
    final repeatedTakeover = repeatedSave || repeatedRecovery;
    final savedAfterReclaim = flow.endsWith('R-c reclaimed writer') || repeatedSave;
    final roundTrip = flow == 'D422 S20 reclaim round trip' || savedAfterReclaim || cloudRecovery;
    final preservedHeadless = flow == 'D422 S20 preserved headless denial';
    final reportedS20 = flow.startsWith('D422 S20 live context') || maintenance ||
        retainedTakeover || roundTrip || preservedHeadless || officialSave;
    final promotedCaptureOrigin = flow.endsWith('with promoted capture origin');
    final continueInPlace = flow.endsWith('through continuation');
    final competingCreation = flow.contains('competing creation hold');
    Future<void> run([WidgetTester? tester]) async {
      final previousCloud = CloudAvailability.shared;
      addTearDown(() {
        final installed = CloudAvailability.shared;
        if (!identical(installed, previousCloud)) installed?.dispose();
        CloudAvailability.shared = previousCloud;
      });
      final d422 = flow.startsWith('D422')
          ? D422HostFixture(
              immediateDenial: flow.endsWith('interrupted login'),
              initialEpoch: repeatedTakeover ? 1 : 5,
            )
          : null;
      final interruptLogin =
          (liveContext && !continueInPlace) ||
          flow.endsWith('interrupted login');
      final executable = Platform.environment['SR_CONTROL_RECOVERY_HOST']!;
      var host = await ControlV2NativeProcess.start(executable);
      addTearDown(() async {
        DatabaseStorage.debugNativeBridge = false;
        debugDefaultTargetPlatformOverride = null;
        messenger.setMockMethodCallHandler(_files, null);
        messenger.setMockMethodCallHandler(
          AuthSessionWriterLatch.channel,
          null,
        );
        MainProcessTransferEvidence.resetForTest();
        await host.close();
      });
      final layout = await host.command({'op': 'd370_alias_layout'});
      final noBackup = layout['noBackup'] as String;
      final dir = layout['databases'] as String;
      await databaseFactory.setDatabasesPath(dir);
      final path = '$dir/community.db',
          personalPath = '$dir/standalone_reports.db';
      final scope = '$noBackup/creation-scope';
      const oldInstall = 'a038b300-7dbb-4e58-9966-2c15cb8e29bb';
      await File('$noBackup/community_install.id').writeAsString(oldInstall);
      expect(await host.command({'op': 'd370_installation'}), {
        'status': 'present',
        'installId': oldInstall,
      });
      const attestation = MethodChannel(
        'com.fentanest.mysafetyreport/attestation',
      );
      messenger.setMockMethodCallHandler(
        attestation,
        (_) => host.command({'op': 'd370_installation'}),
      );
      addTearDown(() => messenger.setMockMethodCallHandler(attestation, null));
      if (d422 != null && !d422.immediateDenial) {
        SharedPreferences.setMockInitialValues({});
        final provider = _D422ReportProvider();
        try {
          final fresh = OfficialAccountReconfirmation.forAndroidHost(
            provider: provider,
            reader: OwnerLegacyIntakeReader(personalDbPath: personalPath),
            directOwner: DirectKakaoOwner.instance,
            scopeRoot: scope,
          );
          expect(await fresh.candidate(), isNull);
          expect(await File(path).exists(), isFalse);
          expect(d422.requests, isEmpty);
        } finally {
          provider.dispose();
        }
      }
      await CommunityStore.open(path: path, scopeRoot: scope);
      await CommunityStore.closeForTest(path);
      final slotFile = await CreationScopeRecord.fileFor(
        path,
        scopeRoot: scope,
      );
      await slotFile.delete();
      final shared = await databaseFactoryFfi.openDatabase(path);
      await shared.delete(
        'meta',
        where: "key IN ('creation_receipt','db_incarnation')",
      );
      if (!reportedS20 && !actualChange && !flow.startsWith('D422 K20')) {
        await shared.insert('meta', {'key': 'db_incarnation', 'value': _d});
      }
      await shared.insert('meta', {
        'key': 'raw_backfill_unstick',
        'value': '2026-10-22.1',
      });
      await shared.close();
      if (d422 != null || fresh) SharedPreferences.setMockInitialValues({});
      final personal = d422 == null && !fresh
          ? await databaseFactoryFfi.openDatabase(personalPath)
          : await LocalDbService.db;
      if (d422 == null && !fresh) {
        await personal.execute(
          'CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT)',
        );
      }
      await personal.insert('sync_meta', {
        'key': LocalDbService.kakaoMemberMetaKey,
        'value': _member,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      if (d422 == null && !fresh) {
        await personal.close();
      } else {
        await LocalDbService.closeDb();
        final currentMember = LocalDbService.currentKakaoId;
        LocalDbService.currentKakaoId = () async => _member;
        addTearDown(() async {
          LocalDbService.currentKakaoId = currentMember;
          await LocalDbService.closeDb();
        });
      }
      await Directory('$noBackup/work_logs').create();
      await File('$noBackup/work_logs/state.json').writeAsString(
        jsonEncode({
          'format_version': 2,
          'install_id': oldInstall,
          'store_generation': controlV2NewNonce(),
          'execution_high_water': 0,
          'active': {},
          'current': {},
          'streams': {
            controlV2NewNonce(): {
              'owner': 'unbound',
              'ack_seq': 0,
              'last_seq': 2,
              'gaps': [
                {'from_seq': 1, 'to_seq': 2, 'reason': 'retention'},
              ],
            },
          },
        }),
      );
      await _seedWork('$noBackup/androidx.work.workdb');
      final pin = File('$noBackup/native_origin_audit_v1.json');
      var original = _v1Pin();
      if (!fresh) await pin.writeAsBytes(original);
      if (held) await File('$noBackup/campaign_control_v1.db').writeAsBytes([]);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.standaloneUsername: 'fixture_user',
        DirectKakaoOwner.prefsMemberIdKey: _member,
      });
      FlutterSecureStorage.setMockInitialValues({});
      await host.command({'op': 'storage_attach'});
      FutureOr<void> Function()? afterCreationRelease;
      var lockAttempts = 0;
      var exchangeRefusals = 0;
      var firstHoldRefusal = Completer<void>();
      var holdRefusals = 0;
      Future<Object?> Function(MethodCall)? foregroundFence;
      String? foregroundStorage;
      var foregroundSharedChecks = 0;
      String? changedInstallation;
      messenger.setMockMethodCallHandler(_files, (call) async {
        if (const {'transferFenceCommunity', 'transferAwaitCommunityFence'}.contains(call.method) &&
            foregroundFence != null) {
          return foregroundFence!(call);
        }
        if (call.method == 'holdExclusiveLock') lockAttempts++;
        if (foregroundStorage != null && call.method == 'transferCommunityOpenAllowed') {
          foregroundSharedChecks++;
        }
        final r = await host.command({
          'op': 'storage_call',
          'method': call.method,
          'args': call.arguments ?? <String, Object?>{},
          'sessionId': ?foregroundStorage,
        });
        if (r['storageError'] case final String code) {
          if (call.method == 'dbExchange' && code == 'DATABASE_BUSY') {
            exchangeRefusals++;
          }
          if (call.method == 'holdExclusiveLock' && code == 'HOLD_BUSY') {
            holdRefusals++;
            if (!firstHoldRefusal.isCompleted) firstHoldRefusal.complete();
          }
          throw PlatformException(code: code, details: r['details']);
        }
        if (call.method == 'verifyExclusiveLock' ||
            call.method == 'releaseExclusiveLock') {
          expect(r, {'value': null});
        }
        if (call.method == 'releaseExclusiveLock') {
          await afterCreationRelease?.call();
        }
        return r.containsKey('value') ? r['value'] : r;
      });
      var sequence = 0;
      final reservations = <String>[];
      Future<void> Function()? afterSessionRead;
      messenger.setMockMethodCallHandler(AuthSessionWriterLatch.channel, (
        call,
      ) async {
        if (screenOff && call.method == 'scheduleWork') {
          final args = call.arguments as Map;
          reservations.add(args['unique'] as String);
          return {'registered': true};
        }
        if (d422 != null) {
          if (call.method == 'nextSequence') return ++sequence;
          if (call.method == 'sign') {
            return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
          }
          if (call.method == 'readReconfirmationOriginPin') {
            return sha256.convert(await pin.readAsBytes()).toString();
          }
          if (call.method == 'sealOfficialAccountReconfirmation') {
            return d422.mac(call.arguments['digest'] as String);
          }
          if (call.method == 'verifyOfficialAccountReconfirmation') {
            return d422.mac(call.arguments['digest'] as String) ==
                call.arguments['mac'];
          }
        }
        if (call.method == 'inspectExistingInstallation' ||
            call.method == 'ensureInstallationForAdoption') {
          final original = await host.command({'op': 'd370_installation'});
          return {
            ...original,
            'installId': ?changedInstallation,
          };
        }
        final r = await host.command({
          'op': call.method == 'authLockSessionAcquire'
              ? 'd370_auth_acquire'
              : 'd370_auth_release',
          'lease': (call.arguments as Map)['lease_id'],
        });
        if (call.method == 'authLockSessionRelease') await afterSessionRead?.call();
        return r['value'];
      });
      DatabaseStorage.debugNativeBridge = true;
      Future<TransferIntakeOutcome> readStartupF6() => TransferIntakeRunner(
          android: true,
          restartRequests: SharingRestartRequestStore(noBackupRoot: noBackup),
        ).run();
      Future<void> startupF6() async {
        final f6 = await readStartupF6();
        expect(f6.failure, isNull);
        expect(f6.decision, isA<NotTransferred>());
        MainProcessTransferEvidence.record(f6);
      }

      await startupF6();
      final base = host.directory.path;
      if (continueInPlace || actualChange || officialSave || flow.startsWith('D422 K20')) {
        final previous = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _D422FixturePaths(base);
        addTearDown(() => PathProviderPlatform.instance = previous);
      }
      final owner = OwnerLegacyIntakeReader(
        personalDbPath: personalPath,
        documentsDir: (await Directory('$base/docs').create()).path,
        accountRecoveryRoot: await Directory('$base/exchange').create(),
        authConfig: CommunityAuthConfig.validate(
          url: 'https://fixture.example',
          key: 'fixture',
        ),
      );
      var store = await CommunityStore.open(path: path, scopeRoot: scope);
      addTearDown(() => CommunityStore.closeForTest(path));
      final identity = FileCreationIdentityReader(
        logicalStore: path,
        scopeRoot: scope,
      );
      OwnershipBroker.resetEngineForTest();
      var lose = loseSeal;
      var loseNotice = notice;
      var activationOnce = activation;
      var competingEngine = flow == 'get-first live';
      CampaignControlClient newClient() =>
          CampaignControlClient((method, args) async {
            if (competingEngine && args['action'] == 'd370AliasSeal') {
              competingEngine = false;
              final snapshot = await host.command({'op': 'snapshot'});
              final session = (snapshot['currentSession'] as Map)['sessionId'];
              await host.command({'op': 'new_session', 'kind': 'engine'});
              final lock = await host.command({
                'op': 'd370_auth_acquire',
                'lease': controlV2NewNonce(),
              });
              expect(lock['value'], isFalse);
              final foreign = await host.invoke(method, args);
              expect(foreign!['code'], 'CompletionMismatch');
              expect(
                await File(
                  '$noBackup/native_d370_alias_transition_v1.json',
                ).exists(),
                isFalse,
              );
              await host.command({'op': 'use_session', 'sessionId': session});
            }
            if (lose && args['action'] == 'd370AliasSeal') {
              lose = false;
              host.dropReply = method;
            }
            if (loseNotice != null && args['action'] == loseNotice!.name) {
              loseNotice = null;
              host.dropReply = method;
            }
            return host.invoke(method, args);
          }, newRequestId: controlV2NewNonce);
      var client = newClient();
      ObservedNativeLegacyIntake native() =>
          ObservedNativeLegacyIntake(client.transport);
      var cutOnce = cut;
      final recorder = FileLegacyAdoptionRecorder(
        scopeRoot: scope,
        aliasCheckpointForTest: (phase) {
          if (phase == cutOnce) {
            cutOnce = null;
            host.process.kill(ProcessSignal.sigkill);
            throw StateError('host killed during alias publication');
          }
        },
      );
      const transfer = MainProcessTransferEvidence();
      Future<void> restart() async {
        final root = host.directory;
        host.process.kill(ProcessSignal.sigkill);
        await host.process.exitCode;
        OwnershipBroker.resetEngineForTest();
        host = await ControlV2NativeProcess.resume(executable, root);
        await host.command({'op': 'd370_alias_layout'});
        client = newClient();
      }

      if (d422 != null) {
        await d422.seed(store);
        if ((maintenance && !after271) || roundTrip || preservedHeadless) {
          // The device already had both halves of its denial revision pair
          // before its first D422 approval.
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(accessRevisionKey, '10');
        }
        await d422.seedPersonalSource(store);
        if (reportedS20) await d422.seedS20MetaBeforeApproval(store);
        if (promotedCaptureOrigin) {
          await store.setMeta('sharing_capture_origin_v1', jsonEncode(
            d422.s20CaptureOrigin(null, await store.localDatasetId()),
          ));
        }
        SharedScopeReader reader() => SharedScopeReader(
          store: store,
          sessions: d422.auth,
          readLocal: () async => SharedLocalEvidence(
            memberId: _member,
            ownerRevision: 'fixture-revision',
            databasePath: personalPath,
            databaseIdentity: await DatabaseFiles.identity(File(personalPath)),
            configurationRevision: 2,
            personalChangeState: PersonalChangeState.none,
          ),
          readSelection: () async => const SharedSelectionEvidence(
            mayQueryServer: true,
            hadValidConsent: true,
          ),
          readOwnedActivity: () async => SharedOwnedActivity.none,
        );
        final target = sha256
            .convert(utf8.encode(D422HostFixture.user))
            .toString();
        expect(
          (await reader().assess(
            preserveOfficialTarget: target,
          )).canPreserveOfficialScope,
          isFalse,
        );
        final rawFence = await store.meta(reconfirmationFenceKey);
        await store.db.delete('meta', where: 'key=?', whereArgs: ['access_explicit_denial_v1']);
        expect(await SharingWorkAdmission.read(store), isNull);
        await store.setMeta('access_explicit_denial_v1', d422.denialReason);
        final rawReceipt = await store.meta(D422HostFixture.receiptKey);
        final pre = await owner.read(path);
        expect(pre.reads['personalAccountChangePending']!.name, 'present');
        expect(pre.ownerEvidence, isNull);
        expect(await store.meta(reconfirmationKey), isNull);
        expect(d422.requests, isEmpty);
        final provider = _D422ReportProvider(
          username: actualChange ? 'new_fixture' : D422HostFixture.user,
        );
        addTearDown(provider.dispose);
        final portalRequests = <http.Request>[];
        StandaloneApiService.httpClientFactoryForTest = () =>
            MockClient((request) async {
              portalRequests.add(request);
              expect(request.url.host, 'www.safetyreport.go.kr');
              expect(request.method, 'GET');
              return http.Response('{"totalCnt":0,"result":[]}', 200);
            });
        StandaloneApiService.resetPacingForTest();
        addTearDown(() {
          StandaloneApiService.httpClientFactoryForTest = null;
          StandaloneApiService.resetPacingForTest();
        });
        String? traceOverride;
        var simulateBound = false;
        String? preBootstrapChallenge;
        var sealChecked = false;
        Future<void> Function()? duringAliasProposal;
        final control = OwnershipBroker.engine.controlTransport(
          invoke: (method, args) async {
            final action = args['action'];
            if (action == 'd370AliasPropose') {
              await duringAliasProposal?.call();
            }
            if (liveContext && action == 'd370AliasSeal' && !sealChecked) {
              final challenge = preBootstrapChallenge;
              expect(challenge, isNotNull);
              final replay = await host.invoke(method, {
                ...args,
                'challenge': challenge,
              });
              expect(replay?['code'], 'CompletionMismatch');
              expect(
                await File('$noBackup/native_d370_alias_transition_v1.json').exists(),
                isFalse,
              );
              sealChecked = true;
            }
            final reply = await host.invoke(method, args);
            if (reply == null) return null;
            if (liveContext && action == 'd370AliasPropose') {
              preBootstrapChallenge ??= reply['challenge'] as String?;
            }
            if (method == 'status' && simulateBound) {
              expect(reply['boundDbUuid'], isNull);
              return {...reply, 'boundDbUuid': _d};
            }
            if (action == 'observe' && traceOverride != null) {
              expect(reply['state'], 'idle');
              expect(reply['phase'], 'none');
              final intake = reply['nativeIntake'] as Map;
              return {
                ...reply,
                'nativeIntake': {
                  ...intake,
                  'reads': {
                    ...intake['reads'] as Map,
                    'activationTrace': traceOverride,
                  },
                },
              };
            }
            return reply;
          },
        );
        ReconfirmationRecord? recorded;
        final confirmationFlow = OfficialAccountReconfirmation.forAndroidHost(
          provider: provider,
          reader: owner,
          scopeRoot: scope,
          directOwner: DirectKakaoOwner(
            backend: FakeDirectKakaoBackend(memberId: int.parse(_member)),
            nativeAppKey: 'fixture',
          ),
          onRecorded: continueInPlace
              ? null
              : (record) async => recorded = record,
        );
        final peer = OfficialAccountReconfirmation.forAndroidHost(
          provider: provider,
          reader: owner,
          scopeRoot: scope,
          directOwner: DirectKakaoOwner.instance,
        );
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        expect(prefs.containsKey(AppPrefsKeys.sharingSelected), isFalse);
        expect(prefs.containsKey(AppPrefsKeys.sharingHadValidConsent), isFalse);
        final foregroundGates = <CommunityGate>[];
        CommunityGate makeGate({
          CommunityAuthService? auth,
          bool withStore = true,
          SharingStartupPhase? sharingStartup,
          DateTime Function()? statusClock,
        }) {
          final gate = CommunityGate(
            config: d422.config,
            takeoverProofForTest: fakeTakeoverProof,
            auth: auth ?? d422.auth,
            store: withStore ? store : null,
            sharingStartup: sharingStartup,
            httpClient: d422.client,
            statusClock: statusClock,
            configStatus: () => 'ok',
            appMode: () => 'standalone',
            officialAccountId: () async => D422HostFixture.user,
            checkDataOwner: (_) async => 'ok',
          );
          foregroundGates.add(gate);
          return gate;
        }

        if (actualChange) {
          final username = provider.standaloneUsername;
          final nextDataset = datasetKeyForOfficialId(username);
          await prefs.setString(AppPrefsKeys.standaloneUsername, username);
          await d422.storage.write(key: StandaloneAuthService.sessionStorageKey,
            value: OfficialSession(
              username: username, epoch: 'fixture-epoch', token: 'fixture',
              cookies: const {'JSESSIONID': 'fixture'},
            ).encode(),
          );
          final fence = jsonDecode(rawFence!) as Map;
          fence['target_digest'] = sha256.convert(utf8.encode(username)).toString();
          final observedScopes = fence['remote_scopes'] as List;
          final firstScope = observedScopes.single as Map;
          final firstContext = firstScope['context'] as Map;
          final firstReceipt = jsonDecode(rawReceipt!) as Map;
          final effect = (firstReceipt['effects'] as List).single as Map;
          final originalReceipts = {D422HostFixture.receiptKey: rawReceipt};
          for (var i = 1; i < 3; i++) {
            final context = {
              ...firstContext,
              'verified_at': '2026-11-25T01:00:0$i.000Z',
              if (i == 2) 'state': 'inactive',
              if (i == 2) 'inactive_reason': 'gate:writer_superseded',
            };
            observedScopes.add({...firstScope, 'context': context});
            final id = newUuidV4();
            final key = '$reconfirmationReceiptPrefix$id';
            final record = jsonEncode({
              ...firstReceipt, 'operation_id': id,
              'effects': [{
                ...effect, 'before': context,
                'after': {...context, 'state': 'inactive', 'inactive_reason': 'official_account_change'},
              }],
            });
            originalReceipts[key] = record;
            await store.setMeta(key, record);
          }
          final original = jsonEncode(fence);
          await store.setMeta(reconfirmationFenceKey, original);
          await store.setMeta('access_explicit_denial_v1', 'writer_superseded');
          await store.setMeta('raw_backfill_pace', '{"day":"2026-11-29","fg":0,"bg":0}');
          await store.setMeta('raw_backfill_unstick', '2026-10-22.1');
          final retainedJournal = (await store.db.query('source_journal')).single;
          for (var i = 1; i < 4; i++) {
            await store.db.insert('source_journal', {
              ...retainedJournal, 'event_id': newUuidV4(),
              'source_revision': 20 + i, 'source_report_id': 'retained-fixture-$i',
            });
          }
          await store.db.update('context', {'inactive_reason': 'dataset_change'});
          final oldLocal = await store.localDatasetId();
          final oldCapture = jsonEncode(
            d422.s20CaptureOrigin(null, oldLocal)
              ..remove('connection_id')..remove('writer_epoch')
              ..['recorded_at'] = '2026-11-25T00:00:00.123456Z',
          );
          await store.setMeta('sharing_capture_origin_v1', oldCapture);
          await store.db.insert('server_completed', {
            'dataset_key': d422.dataset, 'key_prefix': 'old', 'fetched_at': D422HostFixture.at,
          });
          await store.db.insert('server_completed', {
            'dataset_key': nextDataset, 'key_prefix': 'new', 'fetched_at': D422HostFixture.at,
          });
          final personalBefore = await DatabaseFiles.hash(File(personalPath));
          final gate = makeGate();
          CommunityWiring.gate = gate;
          AuthControlWiring.invoker = host.invoke;
          AuthControlWiring.legacyOwnerIntake = owner;
          AuthControlSharing.bind(
            service: d422, mayQueryServer: () async => true,
            isSharingActive: () async => true,
          );
          registerM1fAuthProduct(openStore: () async => store);
          var disposed = false;
          addTearDown(() {
            if (!disposed) gate.dispose();
            CommunityWiring.gate = null;
            AuthControlSharing.unbind();
            AuthControlWiring.invoker = null;
            AuthControlWiring.legacyOwnerIntake = null;
            AuthCommitFenceBindings.productBootstrap = null;
            AuthCommitFenceBindings.sessionTransitions = null;
            AuthCommitFenceBindings.businessUnits = null;
          });
          if (flow.contains('inquiry')) {
            final known = flow.endsWith('with original');
            await OfficialAccountChangeDisplay.remember(
              changeId: D422HostFixture.change,
              previousUsername: D422HostFixture.user,
              targetUsername: username,
            );
            final missing = flow.endsWith('missing fence');
            if (missing) {
              await store.db.delete('meta', where: 'key=?', whereArgs: [reconfirmationFenceKey]);
            } else if (!known) {
              await store.setMeta(reconfirmationFenceKey, '{');
            }
            final packets = <Map<String, Object?>>[];
            var submissions = 0;
            d422.accountChangeRoute = (request) async {
              final body = (jsonDecode(request.body) as Map).cast<String, Object?>();
              packets.add(body);
              if (request.url.path.endsWith('account-change-check')) {
                expect(known, isTrue);
                return http.Response(jsonEncode({
                  'protocol': 2, 'state': 'unidentified',
                  'checked_at': DateTime.now().toUtc().toIso8601String(),
                }), 200);
              }
              expect(request.url.path, endsWith('/account-change-inquiry'));
              expect(body['protocol'], 1);
              expect(body['reason'], known ? 'unidentified' : 'history_unavailable');
              expect(body['previous'], known ? hasLength(1) : isEmpty);
              expect(body.keys, unorderedEquals([
                'protocol', 'operation_id', 'pending_digest',
                'current_dataset_key', 'previous', 'reason',
              ]));
              submissions++;
              return http.Response(jsonEncode({
                'protocol': 1, 'inquiry_code': 'SR-${submissions.toString().padLeft(32, '0')}',
              }), 200);
            };
            PendingOfficialChangeReview? reviewed;
            if (known) {
              reviewed = await confirmationFlow.checkPendingOfficialChange(
                viewCurrent: () => true, chooseMethod: (_) async => KakaoLoginMethod.account,
              );
              expect(reviewed?.result, isA<AccountChangeUnidentified>());
            } else if (missing) {
              expect(await confirmationFlow.pendingOfficialChange(), isNull);
            } else {
              await expectLater(confirmationFlow.pendingOfficialChange(),
                throwsA(isA<PendingAccountChangeRejected>()));
            }
            expect(submissions, 0);
            final issued = <String>[];
            for (var attempt = 0; attempt < 2; attempt++) {
              final inquiry = (await confirmationFlow.inquireOfficialChange(
                review: reviewed, viewCurrent: () => true,
                chooseMethod: (_) async => KakaoLoginMethod.account,
              ))!;
              issued.add(inquiry.code);
              expect(inquiry.currentUsername, username);
              expect(inquiry.previousUsername, known ? D422HostFixture.user : null);
              final link = SupportLinks.accountChangeInquiry(
                inquiryCode: inquiry.code, deviceModel: '시험 기종', appVersion: '2.7.9',
              );
              expect(link.queryParameters.keys, unorderedEquals([
                'template', 'inquiry-code', 'device-model', 'app-version',
              ]));
              expect(link.toString(), isNot(contains(username)));
            }
            expect(issued.toSet(), hasLength(2));
            expect(submissions, 2);
            expect(packets.every((p) => !jsonEncode(p).contains(username) &&
                !jsonEncode(p).contains(D422HostFixture.user)), isTrue);
            expect(await store.localDatasetId(), oldLocal);
            expect(await store.meta('sharing_capture_origin_v1'), oldCapture);
            expect(await store.meta(officialAccountChangeCompletionKey), isNull);
            expect(await store.meta(sameAccountResolutionKey), isNull);
            return;
          }
          final loseResponse = flow.endsWith('lost finish response');
          final needsFinish = !flow.endsWith('already completed');
          final cutAfterSql = flow.endsWith('local commit interrupted');
          String? replacementSecret;
          String? localAfterCut;
          final operationIds = <String>[];
          var finishes = 0;
          var serverDone = !needsFinish;
          String? deletionAt;
          d422.accountChangeRoute = (request) async {
            final body = jsonDecode(request.body) as Map;
            final previous = body['previous'] as List;
            final isFinish = request.url.path.endsWith('finish');
            expect(previous, [{
              'connection_id': D422HostFixture.connection, 'dataset_key': d422.dataset,
            }]);
            expect(body['current_dataset_key'], nextDataset);
            expect(body['protocol'], isFinish ? 1 : 2);
            operationIds.add(body['operation_id'] as String);
            Map<String, Object?> receipt() => {
              'operation_id': body['operation_id'],
              'pending_digest': body['pending_digest'],
              'current_dataset_key': nextDataset,
              'previous': previous,
              'completed_at': deletionAt,
              'evidence': {
                'kind': needsFinish ? 'operation' : 'prior_deletion',
                'deletions': [{
                  'dataset_key': d422.dataset, 'deletion_id': _d,
                  'deleted_at': deletionAt,
                }],
              },
            };
            if (isFinish) {
              expect(body['confirmed'], isTrue);
              expect(body['confirmation_token'], isA<String>());
              finishes++;
              serverDone = true;
              deletionAt = DateTime.now().toUtc().toIso8601String();
              if (loseResponse) throw http.ClientException('response lost');
              return http.Response(jsonEncode({
                'protocol': 1, 'state': 'completed', 'receipt': receipt(),
              }), 200, headers: const {'content-type': 'application/json; charset=utf-8'});
            }
            final checked = DateTime.now().toUtc();
            final expires = (checked.millisecondsSinceEpoch ~/ 1000) + 300;
            deletionAt ??= checked.subtract(const Duration(seconds: 1)).toIso8601String();
            final Map<String, Object?> result = serverDone
                ? {
                  'state': 'already_completed',
                  'receipt': receipt(),
                }
                : {
                  'state': 'ready',
                  'expires_at': DateTime.fromMillisecondsSinceEpoch(expires * 1000, isUtc: true).toIso8601String(),
                  'confirmation_token': '$expires.${'a' * 64}',
                  'impact': {'dataset_key': d422.dataset, 'binding_revision': _d,
                    'deleted_reports': 1, 'active_writers': <Object>[]},
                };
            return http.Response(jsonEncode({
              'protocol': 2, 'checked_at': checked.toIso8601String(), ...result,
            }), 200, headers: const {'content-type': 'application/json; charset=utf-8'});
          };
          Future<PendingOfficialChangeReview> lookup() async =>
              (await confirmationFlow.checkPendingOfficialChange(
                viewCurrent: () => true, chooseMethod: (_) async => KakaoLoginMethod.account,
              ))!;
          if (flow.contains('rejects')) {
            if (flow.contains('stored connection')) {
              const key = 'community_connection_v1';
              final stored = jsonDecode((await d422.storage.read(key: key))!) as Map;
              await d422.storage.write(key: key, value: jsonEncode({
                ...stored,
                'connection_id': _d,
              }));
            } else {
              final mixed = flow.contains('current journal');
              final row = (await store.db.query('source_journal')).first;
            await store.db.insert('source_journal', {
              ...row,
              'event_id': newUuidV4(),
              'source_revision': 31,
              if (mixed) 'dataset_key': nextDataset else 'connection_id': _d,
            });
            }
            final journal = await store.db.query('source_journal', orderBy: 'source_revision');
            final outbox = await store.db.query('outbox', orderBy: 'event_id');
            await expectLater(lookup(), throwsA(
              isA<PendingAccountChangeRejected>().having(
                (error) => error.failure, 'failure', PendingAccountChangeFailure.invalid,
              ),
            ));
            expect(finishes, 0);
            expect(operationIds, hasLength(1));
            expect(d422.requests.where((path) => path.endsWith('/account-change-finish')), isEmpty);
            expect(await store.db.query('source_journal', orderBy: 'source_revision'), journal);
            expect(await store.db.query('outbox', orderBy: 'event_id'), outbox);
            expect(await store.localDatasetId(), oldLocal);
            expect(await store.meta('sharing_capture_origin_v1'), oldCapture);
            expect(await store.meta(officialAccountChangeCompletionKey), isNull);
            expect(await store.meta(reconfirmationFenceKey), original);
            return;
          }
          var reviewed = await lookup();
          if (needsFinish) {
            expect(reviewed.result, isA<AccountChangeReady>());
            expect(await confirmationFlow.finishOfficialChange(
              reviewed, viewCurrent: () => true, confirmed: false,
            ), isFalse);
            expect(await store.meta(officialAccountChangeCompletionKey), isNull);
            expect(finishes, 0);
            await LocalDbService.closeDb();
            await CommunityStore.closeForTest(path);
            if (loseResponse) {
              await expectLater(
                confirmationFlow.finishOfficialChange(reviewed,
                  viewCurrent: () => true, confirmed: true),
                throwsA(isA<CommunityAccountError>()),
              );
              store = await CommunityStore.open(path: path, scopeRoot: scope);
              expect(await store.localDatasetId(), oldLocal);
              expect(await store.meta('sharing_capture_origin_v1'), oldCapture);
              expect(OfficialAccountChangeCompletion.parse(
                (await store.meta(officialAccountChangeCompletionKey))!,
              ).phase, OfficialAccountCompletionPhase.prepared);
              expect(finishes, 1);
              reviewed = await lookup();
            } else if (cutAfterSql) {
              d422.storage.stopBeforeConnectionRemoval = true;
              await expectLater(
                confirmationFlow.finishOfficialChange(reviewed,
                  viewCurrent: () => true, confirmed: true),
                throwsStateError,
              );
              store = await CommunityStore.open(path: path, scopeRoot: scope);
              final applied = OfficialAccountChangeCompletion.parse(
                (await store.meta(officialAccountChangeCompletionKey))!,
              );
              expect(applied.phase, OfficialAccountCompletionPhase.applied);
              localAfterCut = await store.localDatasetId();
              expect(localAfterCut, isNot(oldLocal));
              expect(finishes, 1);
              replacementSecret = jsonEncode({
                'v': 1, 'connection_id': _d, 'connection_secret': 'new-synthetic',
                'dataset_key': nextDataset, 'project_namespace': d422.namespace,
                'writer_epoch': 19,
              });
              await d422.storage.write(key: 'community_connection_v1', value: replacementSecret);
              await CommunityStore.closeForTest(path);
              await restart();
              await host.command({'op': 'storage_attach'});
              await startupF6();
              AuthControlWiring.invoker = host.invoke;
              store = await CommunityStore.open(path: path, scopeRoot: scope);
              gate.dispose();
              disposed = true;
              CommunityWiring.gate = null;
              expect(await confirmationFlow.resumeFinishedOfficialChange(), isTrue);
              expect(await store.localDatasetId(), localAfterCut);
              expect(finishes, 1);
            } else {
              expect(await confirmationFlow.finishOfficialChange(reviewed,
                viewCurrent: () => true, confirmed: true), isTrue);
            }
          }
          if (!needsFinish || loseResponse) {
            expect(reviewed.result, isA<AccountChangeAlreadyCompleted>());
            await LocalDbService.closeDb();
            await CommunityStore.closeForTest(path);
            expect(await confirmationFlow.finishOfficialChange(reviewed,
              viewCurrent: () => true, confirmed: false), isTrue);
          }
          store = await CommunityStore.open(path: path, scopeRoot: scope);
          final complete = OfficialAccountChangeCompletion.parse(
            (await store.meta(officialAccountChangeCompletionKey))!,
          );
          expect(complete.phase, OfficialAccountCompletionPhase.completed);
          expect(await store.localDatasetId(), isNot(oldLocal));
          final journal = await store.db.query('source_journal');
          expect(journal, hasLength(4));
          expect(journal.every((row) => row['blocked_reason'] == 'deleted_by_user'), isTrue);
          expect((await store.db.query('server_completed')).single['dataset_key'], nextDataset);
          expect(await store.meta(reconfirmationFenceKey), original);
          for (final entry in originalReceipts.entries) {
            expect(await store.meta(entry.key), entry.value);
          }
          expect(await DatabaseFiles.hash(File(personalPath)), personalBefore);
          expect(await d422.storage.read(key: 'community_connection_v1'),
            replacementSecret);
          expect((await readLocalCaptureOriginFrom(store.db)).isKnownGrant, isFalse);
          expect(operationIds.toSet(), hasLength(1));
          expect(finishes, needsFinish ? 1 : 0);
          expect(await SharingWorkAdmission.read(store), isNull);
          if (!disposed) {
            gate.dispose();
            disposed = true;
            CommunityWiring.gate = null;
            final first = await owner.read(path);
            expect(first.d370Reads['personalAccountChangePending']!.name, 'absent');
            expect(first.ownerEvidence, isNotNull);
            expect(await confirmationFlow.resumeFinishedOfficialChange(), isTrue);
          }
          expect((await client.status()).data['boundDbUuid'], isNotNull);
          expect((await d422.auth.externalAuthSession())?.loginInstance, isNotNull);
          expect(await SharingWorkAdmission.read(
            store, foreground: true, startSameAccountSharing: true,
          ), isNotNull);

          if (!loseResponse && !cutAfterSql && needsFinish) {
            final nextGate = CommunityGate(
              config: d422.config, auth: d422.auth, store: store,
              httpClient: d422.client, configStatus: () => 'ok', appMode: () => 'standalone',
              officialAccountId: () async => username, checkDataOwner: (_) async => 'ok',
              deviceLabel: () => '시험 휴대폰', mayQuerySharingOverride: () async => true,
            );
            addTearDown(nextGate.dispose);
            await nextGate.refreshNow();
            expect(await store.activeContext(), isNull);
            d422.statusWithoutConnection = true;
            const nextConnection = '70000000-0000-4000-8000-000000000022';
            final registrations = <bool>[];
            d422.connectionRegistration = (request) async {
              final body = jsonDecode(request.body) as Map;
              expect(body['dataset_key'], nextDataset);
              registrations.add(body['takeover'] as bool);
              d422.statusWithoutConnection = false;
              d422.respondingConnection = nextConnection;
              d422.respondingEpoch = 7;
              d422.respondingDataset = nextDataset;
              return http.Response(jsonEncode({
                'connection_id': nextConnection, 'writer_epoch': 7,
              }), 200);
            };
            expect(await nextGate.refreshForSharingStart(), isTrue);
            if (!nextGate.hasConfirmedCaptureWriter) {
              expect(await nextGate.refreshForSharingStart(), isTrue);
            }
            expect(registrations, [false]);
            expect(nextGate.hasConfirmedCaptureWriter, isTrue);
            final origin = await readLocalCaptureOriginFrom(store.db);
            expect(origin.connectionId, nextConnection);
            expect(origin.datasetKey, nextDataset);
            expect(await SharingWorkAdmission.read(store), isNotNull);
            expect(await store.meta(reconfirmationFenceKey), original);
          }
          return;
        }

        if (flow.startsWith('D422 K20')) {
          final fence = jsonDecode(rawFence!) as Map;
          final scopes = fence['remote_scopes'] as List;
          final initialScope = scopes.single as Map;
          final initialContext = initialScope['context'] as Map;
          final initialReceipt = jsonDecode(rawReceipt!) as Map;
          final oldEffects = initialReceipt['effects'] as List;
          final receipts = {D422HostFixture.receiptKey: rawReceipt};
          final nextChange = flow.contains('next change');
          final measured = flow.endsWith('three observations') || nextChange ? 3 : 2;
          for (var i = 1; i < measured; i++) {
            final before = {
              ...initialContext,
              'verified_at': '2026-11-25T00:00:0$i.000Z',
              if (i == 2) 'state': 'inactive',
              if (i == 2) 'inactive_reason': 'gate:writer_superseded',
            };
            scopes.add({...initialScope, 'context': before});
            final op = newUuidV4();
            final key = '$reconfirmationReceiptPrefix$op';
            final receipt = jsonEncode({
              ...initialReceipt, 'operation_id': op,
              'effects': [{
                ...oldEffects.single as Map,
                'before': before, 'after': {...before,
                  'state': 'inactive', 'inactive_reason': 'official_account_change'},
              }],
            });
            receipts[key] = receipt;
            await store.setMeta(key, receipt);
          }
          final storedFence = jsonEncode(fence);
          await store.setMeta(reconfirmationFenceKey, storedFence);
          await store.setMeta('access_explicit_denial_v1', 'writer_superseded');
          await store.db.update('context', {'inactive_reason': 'dataset_change'});
          final capture = d422.s20CaptureOrigin(null, await store.localDatasetId())
            ..remove('connection_id')
            ..remove('writer_epoch')
            ..['recorded_at'] = '2026-11-25T00:00:00.123456Z';
          final oldCapture = jsonEncode(capture);
          expect(capture.keys, hasLength(8));
          await store.setMeta('sharing_capture_origin_v1', oldCapture);
          await store.setMeta('raw_backfill_pace', '{"day":"2026-11-29","fg":0,"bg":0}');
          final oldContext = await store.context();
          final localDataset = await store.localDatasetId();
          final priorPin = await pin.readAsBytes();
          final gate = CommunityGate(
            config: d422.config, auth: d422.auth, store: store,
            httpClient: d422.client, configStatus: () => 'ok',
            appMode: () => 'standalone',
            officialAccountId: () async => D422HostFixture.user,
            checkDataOwner: (_) async => 'ok',
            deviceLabel: () => '시험 휴대폰', mayQuerySharingOverride: () async => true,
          );
          CommunityWiring.gate = gate;
          var gateDisposed = false;
          AuthControlWiring.invoker = host.invoke;
          AuthControlWiring.legacyOwnerIntake = owner;
          AuthControlSharing.bind(
            service: d422, mayQueryServer: () async => true,
            isSharingActive: () async => true,
          );
          registerM1fAuthProduct(openStore: () async => store);
          addTearDown(() {
            if (!gateDisposed) gate.dispose();
            CommunityWiring.gate = null;
            AuthControlSharing.unbind();
            AuthControlWiring.invoker = null;
            AuthControlWiring.legacyOwnerIntake = null;
            AuthCommitFenceBindings.productBootstrap = null;
            AuthCommitFenceBindings.sessionTransitions = null;
            AuthCommitFenceBindings.businessUnits = null;
          });
          final loginProof = AccountChangeSessionProof(
            ownerId: D422HostFixture.owner, sessionId: D422HostFixture.sid,
          );
          var lookups = 0;
          d422.accountChangeRoute = (req) async {
            lookups++;
            final body = jsonDecode(req.body) as Map;
            final previous = body['previous'] as List;
            expect(body['protocol'], 2);
            expect(req.headers['cache-control'], 'no-cache, no-store');
            expect(previous, [{
              'connection_id': D422HostFixture.connection, 'dataset_key': d422.dataset,
            }]);
            final checked = DateTime.now().toUtc();
            final response = {
              'protocol': 2,
              'state': 'same_account_ready',
              'checked_at': checked.toIso8601String(),
              'expires_at': checked.add(const Duration(minutes: 5)).toIso8601String(),
              'evidence': {
                'purpose': sameAccountNoCleanupPurpose,
                'operation_id': body['operation_id'],
                'pending_digest': body['pending_digest'],
                'current_dataset_key': d422.dataset,
                'binding_revision': newUuidV4(),
                'account_fingerprint': loginProof.accountFingerprint,
                'session_fingerprint': loginProof.sessionFingerprint,
                'previous': [{
                  ...previous.single as Map, 'status': 'superseded', 'writer_epoch': '5',
                  'consent_grant_ids': [D422HostFixture.grant],
                }],
                'active_writer': {
                  'connection_id': _d, 'dataset_key': d422.dataset,
                  'writer_epoch': '6', 'device_label': '시험 휴대폰', 'platform': 'android',
                },
                'consent': {
                  'state': 'active', 'grant_id': D422HostFixture.grant,
                  'policy_version': 'p1', 'consent_text_sha256': d422.policyHash,
                },
                'server_cleanup': 'not_required',
              },
            };
            return http.Response(jsonEncode(response), 200,
              headers: const {'content-type': 'application/json; charset=utf-8'});
          };
          expect(await confirmationFlow.candidate(), isNull);
          final found = await confirmationFlow.pendingOfficialChange();
          expect(found, isNotNull);
          expect(found!.source.observations.length, greaterThanOrEqualTo(measured));
          expect(lookups, 0);
          if (tester != null) {
            final widget = tester;
            final install = AuthCommitFenceBindings.productBootstrap;
            var failedInstallations = 0;
            AuthCommitFenceBindings.productBootstrap = () async {
              failedInstallations++;
              throw const AuthFenceWait('bootstrap_legacy_read_malformed');
            };
            try {
              gate.publishSharingStartup(SharingStartupPhase.ready);
              await d422.auth.load();
              expect(d422.auth.verifiedGateSession, isNull);
              expect(failedInstallations, 1);
            } finally {
              AuthCommitFenceBindings.productBootstrap = install;
            }
            Future<void> settleUntil(Finder target) async {
              final watch = Stopwatch()..start();
              while (target.evaluate().isEmpty &&
                  watch.elapsed < const Duration(seconds: 20)) {
                await widget.pump(const Duration(milliseconds: 80));
                await Future<void>.delayed(const Duration(milliseconds: 20));
              }
              expect(target, findsOneWidget);
            }
            try {
              await widget.pumpWidget(
                MultiProvider(
                  providers: [
                    ChangeNotifierProvider<ReportProvider>.value(value: provider),
                    ChangeNotifierProvider<CommunityGate>.value(value: gate),
                    Provider<OfficialAccountReconfirmation>.value(value: confirmationFlow),
                  ],
                  child: MaterialApp(
                    theme: AppTheme.light(),
                    home: ReportMapScreen(
                      locationGateway: _ResumeLocation(),
                      tileProvider: _BlankTileProvider(),
                      payloadLoader: ({bounds, required zoom, year,
                        required category, required pinBasis}) async =>
                          ReportMapPayload.fromJson({}),
                    ),
                  ),
                ),
              );
              final shareEntry = find.byKey(const ValueKey('map-share-setup-button'));
              await settleUntil(shareEntry);
              expect(find.text('이 휴대폰의 공유 상태를 확인하고 있어요.'), findsNothing);
              await widget.ensureVisible(shareEntry);
              await widget.tap(shareEntry);
              final check = find.text('기록 확인하기');
              await settleUntil(check);
              expect(lookups, 0);
              await widget.pump(const Duration(milliseconds: 350));
              await widget.ensureVisible(check);
              await widget.tap(check);
              final ownerLogin = find.text('카카오계정 직접 입력');
              await settleUntil(ownerLogin);
              await widget.pump(const Duration(milliseconds: 350));
              await widget.tap(ownerLogin);
              await settleUntil(find.text('이 계정으로 계속하기'));
              expect(lookups, 1);
              expect(await store.meta(sameAccountResolutionKey), isNull);
            } finally {
              await widget.pumpWidget(const SizedBox.shrink());
            }
          }
          final priorLookups = lookups;
          final review = await confirmationFlow.checkPendingOfficialChange(
            viewCurrent: () => true, chooseMethod: (_) async => KakaoLoginMethod.account,
          );
          expect(review?.result, isA<SameAccountReady>());
          expect(await confirmationFlow.keepPendingSameAccount(
            review!, viewCurrent: () => false,
          ), isFalse);
          expect(await store.meta(sameAccountResolutionKey), isNull);
          expect(lookups, priorLookups + 1);
          await LocalDbService.closeDb();
          final observedDenial = (await store.meta('access_denial_revision_v1'))!;
          await store.setMeta('access_denial_revision_v1', '11');
          await CommunityStore.closeForTest(path);
          expect(await confirmationFlow.keepPendingSameAccount(
            review, viewCurrent: () => true,
          ), isFalse);
          store = await CommunityStore.open(path: path, scopeRoot: scope);
          expect(await store.meta(sameAccountResolutionKey), isNull);
          await store.setMeta('access_denial_revision_v1', observedDenial);
          await CommunityStore.closeForTest(path);
          final concurrent = await Future.wait([
            confirmationFlow.keepPendingSameAccount(review, viewCurrent: () => true),
            confirmationFlow.keepPendingSameAccount(review, viewCurrent: () => true),
          ]);
          expect(concurrent, [true, false]);
          store = await CommunityStore.open(path: path, scopeRoot: scope);
          final stored = (await store.meta(sameAccountResolutionKey))!;
          final kept = SameAccountResolution.parse(stored);
          expect(await kept.verify(), isTrue);
          expect(() => OfficialAccountChangeCompletion.parse(stored), throwsFormatException);
          expect(await store.meta(reconfirmationFenceKey), storedFence);
          for (final entry in receipts.entries) {
            expect(await store.meta(entry.key), entry.value);
          }
          expect(await store.context(), oldContext);
          expect(await store.meta('sharing_capture_origin_v1'), oldCapture);
          expect(await store.localDatasetId(), localDataset);
          expect(await SharingWorkAdmission.read(store), isNull);
          await store.setMeta(reconfirmationFenceKey, ' $storedFence');
          expect((await owner.read(path)).ownerEvidence, isNull);
          await store.setMeta(reconfirmationFenceKey, storedFence);
          final oldKey = List<int>.of(d422.key);
          d422.key = List.filled(32, 255);
          expect((await owner.read(path)).ownerEvidence, isNull);
          d422.key = oldKey;
          final initialRevision = (await store.meta('access_denial_revision_v1'))!;
          await store.setMeta('access_denial_revision_v1', '11');
          expect((await owner.read(path)).ownerEvidence, isNull);
          await store.setMeta('access_denial_revision_v1', initialRevision);
          final accepted = await owner.read(path);
          expect(accepted.reconfirmationOnly, isTrue);
          expect(accepted.reads['personalAccountChangePending']!.name, 'present');
          expect(accepted.d370Reads['personalAccountChangePending']!.name, 'absent');
          expect(accepted.ownerEvidence, isNotNull);
          final defaultRead = await OwnerLegacyIntakeReader(authConfig: d422.config).read(path);
          expect(defaultRead.d370Reads, accepted.d370Reads);
          expect(defaultRead.ownerEvidence?.digest, accepted.ownerEvidence?.digest);
          if (measured == 2) {
            await CommunityStore.closeForTest(path);
            await restart();
            await host.command({'op': 'storage_attach'});
            await startupF6();
            AuthControlWiring.invoker = host.invoke;
            store = await CommunityStore.open(path: path, scopeRoot: scope);
          }
          gate.dispose();
          gateDisposed = true;
          CommunityWiring.gate = null;
          expect(await confirmationFlow.resumeKeptSameAccount(), isTrue);
          final active = await client.status();
          final adoptedDb = active.data['boundDbUuid'] as String;
          final binding = await AuthCommitFence(store: store, dbUuid: adoptedDb).readAuthority();
          expect(binding?.phase, AuthPhase.stable);
          expect((await d422.auth.externalAuthSession())?.loginInstance, binding?.loginInstance);
          expect(await store.meta(sameAccountResolutionKey), stored);
          expect(await store.meta('sharing_capture_origin_v1'), oldCapture);
          expect(await pin.readAsBytes(), priorPin);
          expect(lookups, priorLookups + 1);
          expect(d422.requests, [
            for (var lookup = 0; lookup <= priorLookups; lookup++) ...[
              '/auth/v1/user',
              '/functions/v1/community-account/account-change-check',
            ],
          ]);
          expect(await SharingWorkAdmission.read(store, foreground: true), isNull);
          expect(await SharingWorkAdmission.read(
            store, foreground: true, startSameAccountSharing: true,
          ), isNotNull);
          expect(await SharingWorkAdmission.read(store), isNull);

          final startGate = CommunityGate(
            takeoverProofForTest: fakeTakeoverProof,
            config: d422.config, auth: d422.auth, store: store,
            httpClient: d422.client, configStatus: () => 'ok',
            appMode: () => 'standalone',
            officialAccountId: () async => D422HostFixture.user,
            checkDataOwner: (_) async => 'ok',
            deviceLabel: () => '시험 휴대폰', mayQuerySharingOverride: () async => true,
          );
          addTearDown(startGate.dispose);
          const priorWriter = '70000000-0000-4000-8000-000000000009';
          const newWriter = '70000000-0000-4000-8000-000000000010';
          var writer = priorWriter;
          d422.otherDevice = true;
          final registrations = <bool>[];
          d422.connectionRegistration = (request) async {
            final body = jsonDecode(request.body) as Map;
            final takeover = body['takeover'] as bool;
            registrations.add(takeover);
            expect(body['dataset_key'], d422.dataset);
            if (!takeover) {
              return http.Response(
                jsonEncode({
                  'error': {
                    'code': 'writer_conflict',
                    'message': 'busy',
                    'active_writer': {
                      'device_label': '시험 휴대폰',
                      'target_token': takeoverFixtureTarget,
                    },
                  },
                }),
                409,
                headers: const {
                  'content-type': 'application/json; charset=utf-8',
                },
              );
            }
            writer = newWriter;
            d422.otherDevice = false;
            d422.respondingConnection = newWriter;
            d422.respondingEpoch = 7;
            return http.Response(
              jsonEncode({
                'protocol': 3,
                'connection_id': newWriter,
                'writer_epoch': 7,
                'superseded_previous': true,
              }),
              200,
            );
          };
          await startGate.refreshNow();
          expect(registrations, isEmpty);
          expect(await startGate.refreshForSharingStart(), isTrue);
          expect(registrations, [false]);
          expect(startGate.writerConflict, isNotNull);
          expect(writer, priorWriter);
          expect(await store.meta('sharing_capture_origin_v1'), oldCapture);
          if (measured == 2) {
            await startGate.declineWriterTransfer(startGate.generation);
            expect(registrations, [false]);
            expect(writer, priorWriter);
            expect(await store.activeContext(), isNull);
          } else {
            expect(await startGate.requestTakeover(), isFalse);
            expect(registrations, [false]);
            expect(
              await startGate.requestTakeover(expected: startGate.writerConflict),
              isTrue,
              reason: startGate.notice,
            );
            expect(registrations, [false, true]);
            expect(writer, newWriter);
            final ctx = (await store.activeContext())!;
            expect(ctx['connection_id'], newWriter);
            expect(ctx['writer_epoch'], 7);
            final origin = await readLocalCaptureOriginFrom(store.db);
            expect(origin.connectionId, newWriter);
            expect(origin.writerEpoch, 7);
            expect(await SharingWorkAdmission.read(store), isNotNull);
            await SharingStatusService(store: store).markSharingSelected();
            expect((await startGate.requireFreshSharing()).canEnter, isTrue);
            await d422.seedPersonalSource(store, newReport: 'SPP-2611-0000002');
            await d422.uploadRetainedSource(
              store, startGate, initialOwnership: true,
              expectedConnection: newWriter, expectedEpoch: 7, expectedReports: 2,
            );
          }
          expect(await store.localDatasetId(), localDataset);
          expect(await store.meta(reconfirmationFenceKey), storedFence);
          expect(d422.requests.where((path) => path.contains('delete') ||
            path.contains('account-change-finish')), isEmpty);
          if (nextChange) {
            final keepPending = flow.endsWith('retains pending scopes');
            if (keepPending) {
              await store.db.delete(
                'meta', where: 'key=?', whereArgs: [sameAccountResolutionKey],
              );
            } else {
              expect(await SameAccountResolution.readCurrent(store), isNotNull);
            }
            final changeId = newUuidV4();
            final scopeReader = reader();
            final changed = await SyncOperationAdmission.runAccountChange(
              (guard) async => prepareLocalOfficialScopeChange(
                guard: guard,
                expectedAssessment: await scopeReader.assess(),
                targetDigest: sha256.convert(utf8.encode('different-official-fixture')).toString(),
                changeId: changeId,
              ),
              null,
              refreshScope: () async {},
              checkMemory: () {},
              openStore: () async => store,
            );
            expect(changed?.changeId, changeId);
            final updated = jsonDecode((await store.meta(reconfirmationFenceKey))!) as Map;
            expect(updated['change_id'], changeId);
            final scopes = updated['remote_scopes'] as List;
            expect(scopes, hasLength(keepPending ? measured + 1 : 1));
            expect(scopes.take(scopes.length - 1), keepPending ? (jsonDecode(storedFence) as Map)['remote_scopes'] : isEmpty);
            expect((scopes.last['context'] as Map)['connection_id'], newWriter);
          }
          return;
        }

        Future<void> showMap(CommunityGate gate, {required bool card}) async {
          final widget = tester!;
          final location = _ResumeLocation();
          expect(gate.canEnter, !card);
          await widget.pumpWidget(
            MultiProvider(
              providers: [
                ChangeNotifierProvider<ReportProvider>.value(value: provider),
                ChangeNotifierProvider<CommunityGate>.value(value: gate),
                Provider<OfficialAccountReconfirmation>.value(
                  value: confirmationFlow,
                ),
              ],
              child: MaterialApp(
                theme: AppTheme.light(),
                home: ReportMapScreen(
                  locationGateway: location,
                  tileProvider: _BlankTileProvider(),
                  payloadLoader:
                      ({
                        bounds,
                        required zoom,
                        year,
                        required category,
                        required pinBasis,
                      }) async => ReportMapPayload.fromJson({}),
                ),
              ),
            ),
          );
          await widget.pump();
          Future<ReconfirmationCandidate?>? mapRead() => widget
              .widget<FutureBuilder<ReconfirmationCandidate?>>(
                find.descendant(
                  of: find.byType(SharingReconfirmationCard),
                  matching: find.byType(
                    FutureBuilder<ReconfirmationCandidate?>,
                  ),
                ),
              )
              .future;
          final initialRead = mapRead();
          await initialRead;
          await widget.pump();
          final action = find.text('계정 확인하기');
          final map = find.byKey(const ValueKey('map-community-map-button'));
          expect(action, card ? findsOneWidget : findsNothing);
          expect(map, card ? findsNothing : findsOneWidget);
          if (card) {
            expect(find.byType(FlutterMap), findsNothing);
            final attempts = lockAttempts;
            widget.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.paused,
            );
            location.granted = true;
            await widget.binding.setSurfaceSize(const Size(640, 480));
            widget.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            );
            await widget.pump();
            await widget.pump();
            expect(find.byType(FlutterMap), findsOneWidget);
            expect(mapRead(), same(initialRead));
            expect(lockAttempts, attempts);
            expect(action, findsOneWidget);
            await widget.binding.setSurfaceSize(null);
          }
          await widget.pumpWidget(const SizedBox.shrink());
        }

        Map<String, Object?>? reactivated;
        if (liveContext) {
          final status = await control.status();
          expect(status['code'], 'Recovering');
          expect(status['boundDbUuid'], isNull);
          final observed = await control.observeRecovery();
          expect(observed.state.name, 'idle');
          expect(observed.phase.name, 'none');
          expect(observed.nativeIntake!.reads['activationTrace']!.name, 'malformed');

          await d422.auth.load();
          final gate = makeGate();
          try {
            await gate.refreshNow();
            expect(gate.canEnter, isFalse, reason: gate.state.state);
            expect(d422.requests, isEmpty);
            expect(await store.activeContext(), isNull);
            // Build 262 could persist this active row before the fix. Keep
            // exercising recovery and tamper checks on those installations.
            final inactive = (await store.context())!;
            await store.setContext({for (final k in contextFields) k: inactive[k]});
            // The bridge runs the actual Android coordinator without sending
            // databaseDrain back to the engine that started each exchange.
            final openPersonal = await LocalDbService.db;
            reactivated = (await store.activeContext())!;
            expect(reactivated['inactive_reason'], isNull);
            expect(reactivated['verified_at'], isNot(D422HostFixture.at));
            expect(reconfirmationUtc(reactivated['verified_at']), isTrue);
            expect(await store.meta('access_explicit_denial_v1'), d422.denialReason);
            expect(await store.meta(reconfirmationFenceKey), rawFence);
            expect(await store.meta(D422HostFixture.receiptKey), rawReceipt);
            expect(await confirmationFlow.candidate(), isNotNull);
            expect(openPersonal.isOpen, isFalse);
            expect(store.db.isOpen, isTrue);

            for (final mutation in <String, Object?>{
              'connection_id': _d,
              'writer_epoch': 6,
              'inactive_reason': 'gate:kakao_required',
              'verified_at': '2026-11-26T00:01:00+09:00',
            }.entries) {
              await store.db.update('context', {mutation.key: mutation.value});
              expect(await confirmationFlow.candidate(), isNull, reason: mutation.key);
              await store.db.update('context', reactivated);
            }
            traceOverride = 'absent';
            expect(await confirmationFlow.candidate(), isNull);
            traceOverride = null;
            simulateBound = true;
            expect(await confirmationFlow.candidate(), isNull);
            simulateBound = false;
            if (!continueInPlace) await showMap(gate, card: true);
          } finally {
            gate.dispose();
          }
        }
        final beforeCandidateRequests = List<String>.of(d422.requests);
        final historyKey = ConsentHistory.key(d422.fingerprint);
        final history = await d422.storage.read(key: historyKey);
        expect(history, isNotNull);
        await d422.storage.delete(key: historyKey);
        expect(await confirmationFlow.candidate(), isNull);
        expect(d422.requests, beforeCandidateRequests);
        await d422.storage.write(key: historyKey, value: history);
        const uploadOwner = 'run:fixture:startup';
        const uploadDuration = Duration(minutes: 1);
        final consent = ConsentHistory(store);
        Future<void> refreshG1(int second) => consent.markG1(
          d422.fingerprint,
          D422HostFixture.member,
          d422.dataset,
          session: D422HostFixture.at,
          successfulAt: DateTime.utc(2026, 11, 26, 0, 0, second),
        );
        if (continueInPlace) {
          await refreshG1(1);
          duringAliasProposal = () async {
            duringAliasProposal = null;
            expect(
              await store.acquireLease('upload', uploadOwner, uploadDuration),
              isTrue,
            );
            await store.setMeta('manifest_scope', '${d422.dataset}:5');
          };
        }
        final candidateIdle = Completer<void>();
        Future<void>? candidateBackground;
        if (continueInPlace) {
          candidateBackground = LocalDbService.runBackgroundWork(
            () => candidateIdle.future,
          );
          afterCreationRelease = () {
            afterCreationRelease = null;
            candidateIdle.complete();
          };
        }
        final candidateRead = confirmationFlow.candidate();
        final duplicateRead = competingCreation ? peer.candidate() : null;
        final candidate = await candidateRead;
        if (duplicateRead != null) expect(await duplicateRead, same(candidate));
        await candidateBackground;
        expect(candidate, isNotNull);
        if (continueInPlace) {
          expect(duringAliasProposal, isNull);
          expect((await store.leaseRow('upload'))?['owner'], uploadOwner);
          await store.releaseLease('upload', uploadOwner);
          final denialRevision = await store.meta('access_denial_revision_v1');
          await store.setMeta('access_denial_revision_v1', '11');
          expect(
            (await confirmationFlow.confirm(
              candidate!,
              current: () => true,
              chooseMethod: (_) async => KakaoLoginMethod.account,
            )).outcome,
            ReconfirmationOutcome.changed,
          );
          await store.setMeta('access_denial_revision_v1', denialRevision!);
          await refreshG1(2);
          final notice = {...ClientNotice.fallback, 'level': 'info'};
          await ClientNotice.save(store, notice);
          await ClientNotice.markShown(store, notice);
        }
        expect(prefs.containsKey(AppPrefsKeys.sharingSelected), isFalse);
        expect(d422.requests, beforeCandidateRequests);
        expect(portalRequests, isEmpty);
        expect(
          (await confirmationFlow.confirm(
            candidate!,
            current: () => true,
            chooseMethod: (_) async => null,
          )).outcome,
          ReconfirmationOutcome.cancelled,
        );
        expect(prefs.containsKey(AppPrefsKeys.sharingSelected), isFalse);
        expect(await store.meta(reconfirmationKey), isNull);
        expect(d422.requests, beforeCandidateRequests);
        if (reactivated != null) {
          await store.db.update('context', {
            'verified_at': '2026-11-26T00:01:01.000Z',
          });
        }
        final personalBeforeConfirm = await LocalDbService.db;
        if (continueInPlace) {
          final previousSink = RuntimeDiagnostics.sink;
          final records = <String>[];
          final denial = await store.meta('access_denial_revision_v1');
          try {
            RuntimeDiagnostics.sink = records.add;
            final unsafe = await confirmationFlow.confirm(candidate,
              current: () => true,
              chooseMethod: (_) async {
                await store.setMeta('access_denial_revision_v1', '11');
                return KakaoLoginMethod.account;
              });
            expect(unsafe.outcome, ReconfirmationOutcome.changed);
            expect(records.where((line) => line.contains('"code":"changed_sql"') &&
                line.contains('"phase":"confirmKakao"')), hasLength(1));
            expect(await store.meta(reconfirmationKey), isNull);
          } finally {
            RuntimeDiagnostics.sink = previousSink;
            await store.setMeta('access_denial_revision_v1', denial!);
          }
          if (competingCreation) {
            // Once the admitted body has begun, even a busy error must
            // unwind with no second proposal, seal or commit.
            var entered = 0;
            duringAliasProposal = () async {
              entered++;
              throw const PrivateFileHoldBusy();
            };
            expect(
              (await confirmationFlow.confirm(
                candidate,
                current: () => true,
                chooseMethod: (_) async => KakaoLoginMethod.account,
              )).outcome,
              ReconfirmationOutcome.wait,
            );
            expect(entered, 1);
            expect(await store.meta(reconfirmationKey), isNull);
            expect(prefs.containsKey(AppPrefsKeys.sharingSelected), isFalse);
            duringAliasProposal = null;

            final hold = await PrivateFiles.holdExclusiveLock(
              creationScopeLockFile(slotFile),
            );
            var current = true;
            final cancelled = confirmationFlow.confirm(
              candidate,
              current: () => current,
              chooseMethod: (_) async => KakaoLoginMethod.account,
            );
            try {
              await Future.any([firstHoldRefusal.future, cancelled]);
              expect(firstHoldRefusal.isCompleted, isTrue);
              current = false;
              expect((await cancelled).outcome, ReconfirmationOutcome.changed);
              expect(holdRefusals, 1);
              expect(await store.meta(reconfirmationKey), isNull);
            } finally {
              await hold.release();
            }
            holdRefusals = 0;
            firstHoldRefusal = Completer<void>();
          }
          final gate = makeGate();
          CommunityWiring.gate = gate;
          SharingScope.install(
            SharingStatusService(
              serverCheck: () async => SharingServerDecision.allowed,
            ),
          );
          AuthControlWiring.invoker = host.invoke;
          AuthControlSharing.bind(
            service: d422,
            mayQueryServer: () async => true,
            isSharingActive: () async => true,
          );
          registerM1fAuthProduct(openStore: () async => store);
          addTearDown(() {
            gate.dispose();
            CommunityWiring.gate = null;
            SharingScope.resetForTest();
            AuthControlWiring.invoker = null;
            AuthCommitFenceBindings.productBootstrap = null;
            AuthCommitFenceBindings.sessionTransitions = null;
            AuthCommitFenceBindings.businessUnits = null;
            AuthControlSharing.unbind();
          });
          final gateDb = store.db;
          final previousVersionProvider = ClientNotice.versionProvider;
          final previousVersion = AppVersion.value;
          ClientNotice.versionProvider = () async => '2.7.8';
          AppVersion.value = '2.7.8';
          addTearDown(() {
            ClientNotice.versionProvider = previousVersionProvider;
            AppVersion.value = previousVersion;
            ClientNotice.current.value = null;
          });
          final notice = {
            ...ClientNotice.fallback,
            'min_version': {'pc': '3.6.0', 'mobile': '2.7.0'},
          };
          d422.statusNotice = notice;
          var locksAtStatus = 0;
          PrivateFileHold? competingHold;
          Future<ReconfirmationCandidate?>? deferredCandidate;
          var deferredCandidateFinished = false;
          final closingCloud = Completer<void>();
          final allowCloudClose = Completer<void>();
          Object? latestSharedId, delayedCloseId;
          final originalFactory = databaseFactory;
          final transport = originalFactory as SqfliteInvokeHandler;
          databaseFactory = buildDatabaseFactory(
            invokeMethod: (method, [arguments]) async {
              final args = arguments as Map?;
              if (method == 'closeDatabase' &&
                  delayedCloseId != null &&
                  args?['id'] == delayedCloseId) {
                delayedCloseId = null;
                closingCloud.complete();
                await allowCloudClose.future;
              }
              final result = await transport.invokeMethod<Object?>(
                method,
                arguments,
              );
              if (method == 'openDatabase' && args?['path'] == path) {
                latestSharedId = (result as Map)['id'];
              }
              return result;
            },
          );
          await databaseFactory.setDatabasesPath(
            await originalFactory.getDatabasesPath(),
          );
          addTearDown(() => databaseFactory = originalFactory);
          d422.onStatus = () async {
            d422.onStatus = null;
            // The sealed baseline was read before the HTTP exchange. A new
            // operational hold during that exchange cannot change its scope.
            await store.setMeta(
              statusVerificationKey,
              'pending:11111111-1111-4111-8111-111111111111',
            );
            if (competingCreation) {
              competingHold = await PrivateFiles.holdExclusiveLock(
                creationScopeLockFile(slotFile),
              );
              addTearDown(() async => await competingHold?.release());
              deferredCandidate = peer.candidate().then((candidate) {
                deferredCandidateFinished = true;
                return candidate;
              });
            }
            locksAtStatus = lockAttempts;
            delayedCloseId = latestSharedId;
            expect(delayedCloseId, isNotNull);
            final r = await host.command({
              'op': 'storage_call',
              'method': 'dbConnect',
              'args': {'path': personalPath},
            });
            final competingConnection = r['value'];
            expect(competingConnection, isNotNull);
            afterCreationRelease = () async {
              if (exchangeRefusals == 0) return;
              afterCreationRelease = null;
              expect(exchangeRefusals, 1);
              await host.command({
                'op': 'storage_call',
                'method': 'dbRelease',
                'args': {'token': competingConnection},
              });
            };
          };
          var bootstrapReady = false;
          if (competingCreation) {
            final previousSink = RuntimeDiagnostics.sink;
            RuntimeDiagnostics.sink = (line) {
              if (line.contains('"event":"bootstrap"') &&
                  line.contains('"code":"BootstrapReady"')) {
                bootstrapReady = true;
              }
              previousSink?.call(line);
            };
            addTearDown(() => RuntimeDiagnostics.sink = previousSink);
          }
          final pendingOutcome = confirmationFlow.confirm(
            candidate,
            current: () => true,
            chooseMethod: (_) async {
              expect(
                await store.acquireLease('upload', uploadOwner, uploadDuration),
                isTrue,
              );
              await store.setMeta('progress_report.result', '{"status":"ok"}');
              final rawSession = (await d422.storage.read(key: CommunityAuthService.sessionKey))!;
              final session = jsonDecode(rawSession) as Map;
              await d422.storage.write(key: CommunityAuthService.sessionKey,
                value: jsonEncode({...session,
                  'access_token': "${session['access_token']}-rotated",
                  'refresh_token': 'fixture-rotated',
                }));
              await prefs.setBool(AppPrefsKeys.secureStorageV10Migrated, true);
              var backgroundChecks = 0;
              Future<HeadlessGate> check(CommunityStore _, SharedPreferences p) async {
                backgroundChecks++;
                return HeadlessGate.ok;
              }
              expect(await runCommunityUploadTask(communityPeriodicTaskName, openStore: () async => store, verifyGate: check), isTrue);
              final statusTask = await runCommunityStatusTask(openStore: () async => store, verifyGate: check);
              expect(statusTask, 'deferred');
              expect(backgroundChecks, 0);
              final priorHistory = await consent.latest(d422.fingerprint);
              final requests = d422.requests.length;
              expect(await refreshGateHeadless(store, sharing: AllowedSharing()), HeadlessGate.blocked);
              await refreshG1(3);
              await consent.clearCapture();
              expect(await consent.latest(d422.fingerprint), priorHistory);
              expect(await RawBackfillRuntime.run(store: store, background: true,
                verify: () => throw StateError('unexpected verification'), sharing: AllowedSharing()), isNull);
              expect(d422.requests, hasLength(requests));
              final syncOwner = newUuidV4();
              expect(await store.acquireLease('personal_sync', syncOwner, const Duration(minutes: 1)), isTrue);
              afterSessionRead = () async {
                afterSessionRead = null;
                await store.releaseLease('personal_sync', syncOwner);
              };
              await ClientNotice.save(store, notice);
              expect(ClientNotice.current.value, isNull);
              return KakaoLoginMethod.account;
            },
          );
          await Future.any([closingCloud.future, pendingOutcome]);
          expect(closingCloud.isCompleted, isTrue);
          try {
            await Future<void>.delayed(const Duration(milliseconds: 150));
            expect(lockAttempts, locksAtStatus);
          } finally {
            allowCloudClose.complete();
          }
          if (competingCreation) {
            await Future.any([firstHoldRefusal.future, pendingOutcome]);
            expect(firstHoldRefusal.isCompleted, isTrue);
            final hold = competingHold!;
            try {
              // Start timing at the first actual Kotlin refusal, after the
              // status response and after the read DB has closed.
              await Future<void>.delayed(const Duration(milliseconds: 3600));
              await hold.verify();
              expect(holdRefusals, greaterThan(1));
              expect(exchangeRefusals, 0);
              expect(deferredCandidateFinished, isFalse);
              expect(await store.meta(reconfirmationKey), isNull);
            } finally {
              await hold.release();
              competingHold = null;
            }
          }
          final outcome = await pendingOutcome;
          expect(outcome.outcome, ReconfirmationOutcome.saved);
          if (competingCreation) {
            expect(deferredCandidate, isNotNull);
            expect(await deferredCandidate, isNull);
            expect(bootstrapReady, isTrue);
          }
          expect(exchangeRefusals, 1);
          expect(jsonDecode((await store.meta('client_notice'))!), notice);
          expect((await store.leaseRow('upload'))?['owner'], uploadOwner);
          await store.releaseLease('upload', uploadOwner);
          expect(personalBeforeConfirm.isOpen, isFalse);
          final personalAfter = await LocalDbService.db;
          expect(await personalAfter.query('sync_meta'), isNotEmpty);
          expect(store.db, same(gateDb));
          expect(
            await CommunityStore.open(path: path, scopeRoot: scope),
            same(store),
          );
          expect(await store.meta(reconfirmationFenceKey), rawFence);
          expect(await store.meta(D422HostFixture.receiptKey), rawReceipt);
          expect(await pin.readAsBytes(), original);
          expect((await client.status()).code, 'Ready');
          expect(gate.canEnter, isTrue);
          final approval = await ReconfirmationExecution.open(
            shared: path,
            record: (await retainedReconfirmation(store))!,
            scopeRoot: scope,
          );
          await approval.protectPersonal(() async {
            expect(await DatabaseStorage.isExclusive(personalPath), isTrue);
            expect(personalAfter.isOpen, isFalse);
          });
          expect(await SharingWorkAdmission.read(store), isNotNull);
          await d422.uploadRetainedSource(store, gate);
          return;
        }
        final outcome = await confirmationFlow.confirm(
          candidate,
          current: () => true,
          chooseMethod: (_) async => KakaoLoginMethod.account,
        );
        expect(outcome.outcome, ReconfirmationOutcome.saved);
        expect(personalBeforeConfirm.isOpen, isFalse);
        expect(portalRequests, hasLength(2));
        await prefs.reload();
        expect(prefs.getBool(AppPrefsKeys.sharingSelected), isTrue);
        expect(prefs.containsKey(AppPrefsKeys.sharingHadValidConsent), isFalse);
        expect(recorded?.denialReason, d422.denialReason);
        final recheckNow = DateTime.now().toUtc();
        d422.serverClock = () => recheckNow;
        late final String activatedDb;
        final approval = await ReconfirmationExecution.open(
          shared: path,
          record: recorded!,
          reader: owner,
          scopeRoot: scope,
          now: () => recheckNow,
        );
        try {
          final key = d422.key;
          d422.key = List.filled(32, 7);
          await expectLater(
            approval.validate(requireFresh: false),
            throwsA(isA<AuthFenceWait>()),
          );
          d422.key = key;
          final transferred = await ReconfirmationExecution.open(
            shared: path,
            record: approval.record,
            scopeRoot: scope,
            reader: owner,
            transfer: _Transferred(),
          );
          await expectLater(
            transferred.validate(requireFresh: false),
            throwsA(isA<AuthFenceWait>()),
          );
          final local = await approval.validate(requireFresh: false);
          await approval.readFresh(d422.auth, local, isCurrent: () async => true);
          final otherDenial = d422.immediateDenial
              ? 'kakao_required'
              : 'reauth_required';
          await expectLater(
            store.db.transaction((tx) async {
              await store.setMeta('access_explicit_denial_v1', otherDenial, tx);
              await tx.update('context', {
                'inactive_reason': reconfirmationInactiveReason(otherDenial),
              });
              await approval.requireOriginalContext(tx);
            }),
            throwsA(isA<AuthFenceWait>()),
          );
          expect(
            await store.meta('access_explicit_denial_v1'),
            d422.denialReason,
          );
          final accepted = await approval.ownerReader.read(path);
          expect(accepted.reads['personalAccountChangePending']!.name, 'present');
          expect(
            accepted.d370Reads['personalAccountChangePending']!.name,
            'absent',
          );
          AuthControlWiring.invoker = host.invoke;
          AuthControlSharing.bind(
            service: d422,
            mayQueryServer: () async => true,
            isSharingActive: () async => true,
          );
          addTearDown(() {
            AuthControlWiring.invoker = null;
            AuthCommitFenceBindings.productBootstrap = null;
            AuthCommitFenceBindings.sessionTransitions = null;
            AuthCommitFenceBindings.businessUnits = null;
            AuthControlSharing.unbind();
          });
          registerM1fAuthProduct(openStore: () async => store);
          d422.storage.stopAfterTag = interruptLogin;
          await d422.auth.recheckReconfirmedPreparation(approval);
          activatedDb = (await store.meta('db_incarnation'))!;
          if (reportedS20) {
            expect(approval.record.subject['db_incarnation'], isNull);
            final receipt = jsonDecode((await store.meta('creation_receipt'))!) as Map;
            expect(receipt['operation'], 'legacy_empty_exception');
            expect(receipt['dbUuid'], activatedDb);
          } else {
            expect(activatedDb, _d);
          }
          if (interruptLogin) {
            final inProgress = await AuthCommitFence(
              store: store,
              dbUuid: activatedDb,
            ).readAuthority();
            expect(inProgress?.phase, AuthPhase.transitioning);
            expect(inProgress?.pendingOpId, approval.record.confirmationId);
            final saved = (await d422.auth.externalAuthSession())?.loginInstance;
            expect(saved, isNotNull);
            await CommunityStore.closeForTest(path);
            await restart();
            await host.command({'op': 'storage_attach'});
            await startupF6();
            store = await CommunityStore.open(path: path, scopeRoot: scope);
            AuthCommitFenceBindings.sessionTransitions = null;
            AuthCommitFenceBindings.businessUnits = null;
            AuthControlWiring.invoker = host.invoke;
            await d422.auth.recheckPreparation();
            expect(
              (await AuthCommitFence(
                store: store,
                dbUuid: activatedDb,
              ).readAuthority())?.phase,
              AuthPhase.transitioning,
            );
            final recovered = await ReconfirmationExecution.open(
              shared: path,
              record: approval.record,
              scopeRoot: scope,
              reader: owner,
              now: () => recheckNow,
            );
            final awaiting = await recovered.validate(requireFresh: false);
            expect(awaiting.sql.loginTransitionPending, isTrue);
            await recovered.readFresh(
              d422.auth,
              awaiting,
              isCurrent: () async => true,
            );
            await d422.auth.recheckReconfirmedPreparation(recovered);
            expect((await d422.auth.externalAuthSession())?.loginInstance, saved);
          }
        } finally {
          d422.serverClock = null;
        }
        final native = await client.status();
        expect(native.code, 'Ready');
        expect(native.data['boundDbUuid'], activatedDb);
        if (liveContext) {
          expect(sealChecked, isTrue);
          final slot = CreationScopeRecord.decode(await slotFile.readAsString())!;
          expect(slot['phase'], 'ACTIVATED');
          final envelope = decodeD370OwnerEnvelope(
            jsonDecode(slot['intakeEvidence'] as String),
          );
          expect(envelope['dbUuid'], activatedDb);
          expect((await store.activeContext())?['verified_at'], '2026-11-26T00:01:01.000Z');
        }
        final authority = await AuthCommitFence(
          store: store,
          dbUuid: activatedDb,
        ).readAuthority();
        expect(authority?.phase, AuthPhase.stable);
        final login = await d422.auth.externalAuthSession();
        expect(login?.loginInstance, authority?.loginInstance);
        expect(
          await store.meta('access_explicit_denial_v1'),
          d422.denialReason,
        );
        // Recreate the native engine before the first writer refresh. Only
        // the existing SQL and secure session survive this cut.
        await CommunityStore.closeForTest(path);
        await restart();
        await host.command({'op': 'storage_attach'});
        await startupF6();
        store = await CommunityStore.open(path: path, scopeRoot: scope);
        AuthCommitFenceBindings.sessionTransitions = null;
        AuthCommitFenceBindings.businessUnits = null;
        AuthControlWiring.invoker = host.invoke;
        await d422.auth.recheckPreparation();
        expect((await client.status()).data['boundDbUuid'], activatedDb);
        expect(
          (await d422.auth.externalAuthSession())?.loginInstance,
          login?.loginInstance,
        );
        final resumed = await ReconfirmationExecution.open(
          shared: path,
          record: approval.record,
          scopeRoot: scope,
          reader: owner,
        );
        expect(resumed.fresh, isFalse);
        final gate = makeGate();
        addTearDown(gate.dispose);
        final beforeOrdinary = List<String>.of(d422.requests);
        await gate.refreshNow();
        expect(d422.requests, beforeOrdinary);
        d422.otherDevice = true;
        await expectLater(
          gate.refreshReconfirmedWriter(resumed),
          throwsA(isA<ReconfirmationStatusRejected>()),
        );
        expect(
          await store.meta('access_explicit_denial_v1'),
          d422.denialReason,
        );
        d422.otherDevice = false;
        d422.onStatus = () => store.setMeta('access_denial_revision_v1', '11');
        expect(
          (await gate.refreshReconfirmedWriter(resumed)).outcome,
          ReconfirmationOutcome.changed,
        );
        expect(await store.meta('access_denial_revision_v1'), '11');
        expect(
          await store.meta('access_explicit_denial_v1'),
          d422.denialReason,
        );
        d422.onStatus = null;
        await store.setMeta('access_denial_revision_v1', '10');

        String? firstShare;
        if (liveContext) {
          final start = await FirstShareConfirmation.remember(
            store,
            ShareUploadScope(
              projectNamespace: d422.namespace,
              ownerId: D422HostFixture.owner,
              datasetKey: d422.dataset,
              localDatasetId: await store.localDatasetId(),
              consentGrantId: D422HostFixture.grant,
            ),
            login: login!.loginInstance!,
            current: () => true,
          );
          firstShare = await store.meta(firstShareConfirmationKey);
          final saved = jsonDecode(firstShare!) as Map;
          for (final changed in [
            {'scope': 'a' * 64},
            {'new_consent': true},
            {'revocation': start.revocation + 1},
            {'connection': D422HostFixture.connection, 'epoch': d422.initialEpoch},
          ]) {
            await store.setMeta(
              firstShareConfirmationKey,
              jsonEncode({...saved, ...changed}),
            );
            await expectLater(
              gate.refreshReconfirmedWriter(resumed),
              throwsA(isA<AuthFenceWait>().having(
                (error) => error.code, 'code', 'reconfirmation_changed',
              )),
            );
          }
          await store.setMeta(firstShareConfirmationKey, firstShare);
        }
        if (reportedS20) {
          final key = ownershipUploadKey(activatedDb, D422HostFixture.owner);
          final snapshotKey = '$key:snapshot';
          final snapshotMetaKey = '$key:snapshot_meta';
          final control = {
            'state': 'allowed',
            'reason': null,
            'inquiry_id': null,
            'revision': '0',
            'blocked_at': null,
          };
          final snapshot = const OwnershipSnapshot('0', null, [], []).toJson();
          final snapshotMeta = {
            'at_ms': DateTime.parse(D422HostFixture.at).millisecondsSinceEpoch,
            'control': '0',
          };
          await store.setMeta(key, jsonEncode(control));
          await store.setMeta(snapshotKey, jsonEncode(snapshot));
          await store.setMeta(snapshotMetaKey, jsonEncode(snapshotMeta));
          const originKey = 'sharing_capture_origin_v1';
          final captureOrigin = d422.s20CaptureOrigin(
            activatedDb,
            await store.localDatasetId(),
          );
          await store.setMeta(originKey, jsonEncode(captureOrigin));
          final liveMeta = {
            for (final row in await store.db.query('meta'))
              row['key'] as String: row['value'] as String,
          };
          expect(liveMeta.length, 2497);
          expect(liveMeta.keys.where((k) => k.startsWith('raw_receipt:')).length, 2468);
          expect(liveMeta.keys.where((k) => !k.startsWith('raw_receipt:')), unorderedEquals([
            'access_denial_revision_v1', 'access_explicit_denial_v1', 'client_notice',
            'creation_receipt', 'dataset_history', 'db_incarnation', 'fine_estimate_resend_done',
            'ingest_status', 'last_status_work_at', 'local_dataset_id', 'manifest_scope',
            'next_revision', D422HostFixture.receiptKey, reconfirmationKey, reconfirmationFenceKey,
            key, snapshotKey, snapshotMetaKey, 'progress_report.last',
            'progress_report.result', 'raw_backfill', 'raw_backfill_pace',
            'raw_backfill_progress_call', 'raw_backfill_unstick', 'schema_version',
            originKey, firstShareConfirmationKey, 'v3_activation:${D422HostFixture.owner}/${d422.dataset}',
            'v3_status:${d422.fingerprint}',
          ]));
          final tables = [
            for (final row in await store.db.rawQuery(
              "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
            ))
              row['name'] as String,
          ];
          expect(tables, unorderedEquals([
            'auth_authority', 'auth_transition_preparation', 'context', 'detail_status',
            'leases', 'meta', 'outbox', 'raw_backfill_items', 'raw_backfill_supplements',
            'raw_body_blobs', 'rebuild_items', 'rebuild_jobs', 'report_latest',
            'report_latest_staging', 'schedule_runs', 'server_completed',
            'source_journal', 'upload_control', 'upload_runs', 'v3_client_state',
            'v3_source_cursor', 'v3_source_queue',
          ]));
          expect(await store.db.query('leases'), isEmpty);
          final approvalMeta = Map.of(liveMeta);
          (await resumed.progress()).checkCreationSql(approvalMeta);
          expect(approvalMeta['db_incarnation'], isNull);
          LegacyProducerInventory inventory(Map<String, String> meta) =>
              classifyLegacyProducerRows(
                meta: meta,
                knownMeta: liveMeta.containsKey,
                leases: const [],
                collectedSql: const {},
                failedCollectedReads: const {},
                knownLease: (_) => false,
              );
          expect(inventory(liveMeta).sharedAccessEvidence.name, 'present');
          expect(inventory(approvalMeta).sharedAccessEvidence.name, 'malformed');
          expect(inventory(liveMeta).writers.neutral.name, 'absent');
          final requestsBefore = d422.requests.length;
          final foreignCacheKey = ownershipUploadKey(_d, D422HostFixture.owner);
          final otherOwnerKey = ownershipUploadKey(
            activatedDb,
            'b80d96eb-85f8-4461-b0cc-b8c6ec37682a',
          );
          final reportRef = OwnershipReportRef('a' * 64, 'SPP-2601-000001');
          final exclusion = OwnershipExclusion(
            '59998606-4c7c-461f-b2a8-3e535213f41b',
            reportRef,
            '0',
            D422HostFixture.at,
          );
          final reupload = OwnershipReupload(
            'c102fce0-5c22-44c8-876d-b9e6fa3edd01',
            reportRef,
            '1',
            '0',
            D422HostFixture.at,
          );
          final rejectedCaches = <String, Map<String, Object?>>{
            'different database': {foreignCacheKey: control},
            'control revision': {key: {...control, 'revision': '1'}},
            'blocked control': {
              key: {
                ...control,
                'state': 'blocked',
                'reason': 'ownership_conflict',
                'inquiry_id': 'OB1-ABCDEFGHIJKLMNOPQRSTUVWXYZ',
                'blocked_at': D422HostFixture.at,
              },
            },
            'exclusion': {
              snapshotKey: {...snapshot, 'exclusions': [exclusion.toJson()]},
            },
            'reupload': {
              snapshotKey: {...snapshot, 'reuploads': [reupload.toJson()]},
            },
            'snapshot revision': {
              snapshotKey: {...snapshot, 'revision': '1'},
            },
            'snapshot control revision': {
              snapshotMetaKey: {...snapshotMeta, 'control': '1'},
            },
            'missing snapshot metadata': {snapshotMetaKey: null},
            'different owner in the active database': {
              otherOwnerKey: control,
              '$otherOwnerKey:snapshot': snapshot,
              '$otherOwnerKey:snapshot_meta': snapshotMeta,
            },
          };
          Future<void> writeCacheRow(String cacheKey, String? value) async {
            if (value == null) {
              await store.db.delete('meta', where: 'key=?', whereArgs: [cacheKey]);
            } else {
              await store.setMeta(cacheKey, value);
            }
          }

          for (final MapEntry(key: name, value: rows) in rejectedCaches.entries) {
            final before = d422.requests.length;
            for (final MapEntry(key: cacheKey, value: row) in rows.entries) {
              await writeCacheRow(cacheKey, row == null ? null : jsonEncode(row));
            }
            await expectLater(
              gate.refreshReconfirmedWriter(resumed),
              throwsA(
                isA<ReconfirmationLocalRejected>().having(
                  (error) => error.reason,
                  'reason',
                  ReconfirmationLocalFailure.pending,
                ),
              ),
              reason: name,
            );
            expect(d422.requests, hasLength(before), reason: name);
            for (final cacheKey in rows.keys) {
              await writeCacheRow(cacheKey, liveMeta[cacheKey]);
            }
          }
          await store.setMeta(originKey, jsonEncode({...captureOrigin, 'db_incarnation': _d}));
          await expectLater(
            gate.refreshReconfirmedWriter(resumed),
            throwsA(isA<ReconfirmationLocalRejected>().having(
              (error) => error.diagnostic, 'diagnostic', ReconfirmationReason.recoveryHistory,
            )),
          );
          await store.setMeta(originKey, jsonEncode({...captureOrigin, 'revocation_revision': 1}));
          await expectLater(
            gate.refreshReconfirmedWriter(resumed),
            throwsA(isA<AuthFenceWait>().having(
              (error) => error.code, 'code', 'reconfirmation_changed',
            )),
          );
          expect(d422.requests, hasLength(requestsBefore));
          await store.setMeta(originKey, jsonEncode(captureOrigin));
        }
        final result = await gate.refreshReconfirmedWriter(resumed);
        expect(result.outcome, ReconfirmationOutcome.saved);
        expect(await hasReconfirmedAccess(store, approval.record), isTrue);
        expect(await store.meta(firstShareConfirmationKey), firstShare);
        if (liveContext) {
          expect(await confirmationFlow.candidate(), isNull);
          await showMap(gate, card: false);
        }
        expect(
          (await reader().assess(
            preserveOfficialTarget: target,
          )).canPreserveOfficialScope,
          isTrue,
        );
        expect((await reader().assess()).canPreserveOfficialScope, isFalse);
        expect(
          (await reader().assess(
            preserveOfficialTarget: 'f' * 64,
          )).canPreserveOfficialScope,
          isFalse,
        );
        var manifests = 0;
        final manifestClient = CommunityIngestClient(
          supabaseUrl: d422.config.supabaseUrl,
          publishableKey: d422.config.publishableKey,
          httpClient: MockClient((request) async {
            manifests++;
            expect(
              jsonDecode(request.body)['connection_id'],
              D422HostFixture.connection,
            );
            return http.Response(
              jsonEncode({
                'protocol': 1,
                'dataset_key': d422.dataset,
                'writer_epoch': d422.initialEpoch,
                'total': 0,
                'manifest_token': '1',
                'key_prefixes': <String>[],
                'next_after': null,
              }),
              200,
            );
          }),
        );
        var uploadCount = 0;
        var jobs = 0;
        var selectedDriver = false;
        final sharing = SharingStatusService(
          serverCheck: () async => selectedDriver && gate.canEnter
              ? SharingServerDecision.allowed
              : SharingServerDecision.denied,
        );
        final controller = CommunityUploadController.instance;
        SharingScope.install(sharing);
        CommunityWiring.gate = gate;
        addTearDown(() {
          controller.stop();
          CommunityWiring.gate = null;
          SharingScope.resetForTest();
          manifestClient.close();
        });
        controller.start(
          () async => _D422TestUploader(() async {
            await d422.uploadRetainedSource(
              store,
              gate,
              initialOwnership: reportedS20,
            );
            uploadCount++;
          }),
          sharing: sharing,
          recoverSharingJobs: () async => jobs++,
          prepareSharing: () => CommunityWiring.refreshManifest(
            store,
            client: manifestClient,
            token: d422.auth.getAccessToken,
          ),
        );
        await controller.idle();
        expect(manifests, 0);
        expect(uploadCount, 0);
        selectedDriver = true;
        expect(await sharing.isSharingActive(), isTrue);
        expect(
          (await CommunityWiring.resumeReconfirmation(
            store: store,
            auth: d422.auth,
            record: approval.record,
          )).outcome,
          ReconfirmationOutcome.saved,
        );
        await controller.idle();
        expect(uploadCount, 1);
        expect(manifests, 1);
        expect(jobs, 1);
        expect(await store.meta('manifest_scope'), '${d422.dataset}:${d422.initialEpoch}');
        await CommunityWiring.resumeReconfirmation(
          store: store,
          auth: d422.auth,
          record: approval.record,
        );
        await controller.idle();
        expect(uploadCount, 1);
        expect(await store.meta('access_explicit_denial_v1'), isNull);
        expect(await store.meta('access_denial_revision_v1'), '10');
        expect(await store.meta(reconfirmationFenceKey), rawFence);
        expect(await store.meta(D422HostFixture.receiptKey), rawReceipt);
        expect(await pin.readAsBytes(), original);
        Future<void> verifyOfficialSave({
          String expectedConnection = D422HostFixture.connection,
          int expectedEpoch = 5,
          Object? oldJournalEvent,
          Future<void> Function(CommunityGate)? verifyPending,
          Future<CommunityGate> Function()? reopen,
        }) async {
          controller.stop();
          final prefs = await SharedPreferences.getInstance();
          await sharing.markSharingSelected();
          final provider = ReportProvider();
          addTearDown(provider.dispose);
          await provider.init();
          provider.readOfficialAccountNeedsReset = (_) async => false;
          final front = CommunityGate(
            config: d422.config,
            auth: d422.auth,
            store: store,
            httpClient: d422.client,
            configStatus: () => 'ok',
            appMode: () => 'standalone',
            officialAccountId: () async => provider.standaloneUsername,
            datasetGeneration: () => provider.accountConfigEpoch,
            checkDataOwner: (_) async => 'ok',
          );
          CommunityWiring.gate = front;
          addTearDown(front.dispose);
          expect(await owner.isCompletedReapprovalPersonalScope(
            personalPath, path, D422HostFixture.member,
          ), isTrue, reason: 'the personal DB must have no open change or exchange');
          for (final generation in ['work_generation', 'source_generation']) {
            expect(await store.meta(generation), approval.record.subject[generation],
              reason: generation);
          }
          final oldIdentity = prefs.getString(processingIdentityKey)!;
          final oldProof = AccessEvidence.decode(oldIdentity)!;
          final revision = prefs.getInt('native_config_generation')!;
          final approvalBytes = await store.meta(reconfirmationKey);
          final outboxBefore = await store.db.query('outbox');
          final legacy = flow.endsWith('legacy stalled');
          final processCut = flow.endsWith('process cut');
          if (legacy) {
            final rejectedBefore = d422.requests.length;
            await prefs.setInt('native_config_generation', revision + 2);
            expect((await front.refreshNow()).canEnter, isFalse);
            await prefs.setInt('native_config_generation', revision - 1);
            expect((await front.refreshNow()).canEnter, isFalse);
            await prefs.setInt('native_config_generation', revision + 1);
            await prefs.setString(processingIdentityKey,
              jsonEncode({...oldProof, 'identity': 'f' * 64}));
            expect((await front.refreshNow()).canEnter, isFalse);
            await prefs.setString(processingIdentityKey, oldIdentity);
            expect(d422.requests, hasLength(rejectedBefore));
            final key = StandaloneAuthService.sessionStorageKey;
            final saved = (await d422.storage.read(key: key))!;
            final ready = OfficialSession.decode(saved)!;
            final old = (await readOfficialSaveCandidate(store, auth: d422.auth))!;
            final epochMismatch = OfficialSession(
              token: ready.token, username: ready.username, epoch: 'other-epoch',
              cookies: ready.cookies,
            ).encode();
            try {
              for (final invalid in [null, epochMismatch]) {
                final beforeInvalid = d422.requests.length;
                if (invalid == null) {
                  await d422.storage.delete(key: key);
                } else {
                  await d422.storage.write(key: key, value: invalid);
                }
                expect(await readOfficialSaveCandidate(store, auth: d422.auth), isNull);
                expect(await old.currentPrefs(), isFalse);
                expect((await front.refreshNow()).canEnter, isFalse);
                expect(d422.requests, hasLength(beforeInvalid));
                expect(prefs.getString(processingIdentityKey), oldIdentity);
                expect(await store.meta(reapprovalProgressKey), isNull);
              }
            } finally {
              await d422.storage.write(key: key, value: saved);
            }
          } else {
            StandaloneAuthService.httpClientFactoryForTest =
                _OfficialPortalLoginClient.new;
            addTearDown(
              () => StandaloneAuthService.httpClientFactoryForTest = null,
            );
            await StandaloneAuthService.login(
              D422HostFixture.user,
              'synthetic',
            );
            Future<void> save() => provider.setStandaloneConfig(
              D422HostFixture.user, phoneNumber: '01000000000',
            );
            if (repeatedSave) {
              const competitor = 'fixture-competing-save';
              expect(await store.acquireLease(
                'personal_sync', competitor, const Duration(minutes: 1),
              ), isTrue);
              try {
                final credential = await StandaloneAuthService.manualSaveRevision(fromThisProcess: true);
                expect(credential, isNotNull);
                final receipt = await StandaloneAuthService.readSameAccountSaveReceipt();
                for (var failed = 0; failed < 2; failed++) {
                  await expectLater(save(), throwsA(isA<DbBusyException>()));
                  expect(await StandaloneAuthService.manualSaveRevision(fromThisProcess: true), credential);
                  expect(await StandaloneAuthService.readSameAccountSaveReceipt(), receipt);
                  expect(prefs.getInt('native_config_generation'), revision);
                }
              } finally {
                await store.releaseLease('personal_sync', competitor);
              }
            }
            await save();
            expect(prefs.getInt('native_config_generation'), revision + 1);
          }
          expect(await SharingWorkAdmission.read(store), isNull);
          expect(prefs.getString(processingIdentityKey), oldIdentity);
          final before = d422.requests.length;
          await verifyPending?.call(front);
          expect(d422.requests, hasLength(before));
          if (oldJournalEvent != null) {
            final rows = await store.db.query('source_journal',
                where: 'event_id=?', whereArgs: [oldJournalEvent]);
            final fingerprint = rows.single['contributor_fingerprint'];
            Future<void> changeOwner(Object? owner) => store.db.update(
              'source_journal', {'contributor_fingerprint': owner},
              where: 'event_id=?', whereArgs: [oldJournalEvent],
            );
            await changeOwner('f' * 32);
            try {
              expect((await front.refreshNow()).canEnter, isFalse);
              expect(d422.requests, hasLength(before));
            } finally {
              await changeOwner(fingerprint);
            }
          }
          expect(await refreshGateHeadless(
            store, sharing: AllowedSharing(), config: d422.config, prefs: prefs,
          ), HeadlessGate.blocked);
          expect(d422.requests, hasLength(before));
          final savedPreferences = SharedPreferencesStorePlatform.instance;
          if (processCut) {
            final data = await savedPreferences.getAll();
            SharedPreferencesStorePlatform.instance = _CutReapprovalPrefs(
              data,
              afterWrite: true,
            );
          }
          try {
            if (processCut) {
              expect((await front.refreshNow()).canEnter, isFalse);
              expect(await hasPendingStatusVerification(store.db), isTrue);
              expect(await SharingWorkAdmission.read(store), isNull);
              await prefs.reload();
              expect(
                AccessEvidence.decode(
                  prefs.getString(processingIdentityKey),
                )?['native_generation'],
                revision + 1,
              );
            }
            if (!legacy && !processCut) {
              front.onAppModeChanged(
                reauthenticatedGeneration: provider.reauthenticatedAccountEpoch,
              );
              for (var i = 0; i < 500 && !front.canEnter; i++) {
                await Future<void>.delayed(const Duration(milliseconds: 20));
              }
              expect(front.canEnter, isTrue);
            } else {
              expect((await front.refreshNow()).canEnter, isTrue);
            }
            expect(await SharingWorkAdmission.read(store), isNotNull);
            expect(await hasPendingStatusVerification(store.db), isFalse);
            expect(
              await store.meta(statusVerificationKey),
              startsWith('confirmed:'),
            );
            expect(await store.meta(reapprovalProgressKey), isNull);
            expect(await store.meta(reconfirmationKey), approvalBytes);
            expect(await store.db.query('outbox'), outboxBefore);
            await prefs.reload();
            final proof = AccessEvidence.decode(
              prefs.getString(processingIdentityKey),
            );
            expect(proof?['native_generation'], revision + 1);
            expect(proof?['queue_owner'], oldProof['queue_owner']);
            expect(proof?['reconfirmation_id'], approval.record.confirmationId);
            expect(
              d422.requests
                  .skip(before)
                  .where((path) => path.endsWith('/status')),
              hasLength(processCut ? 2 : 1),
            );
            final uploadGate = reopen == null ? front : await reopen();
            if (reopen != null) {
              expect((await uploadGate.refreshNow()).canEnter, isTrue);
              expect(await SharingWorkAdmission.read(store), isNotNull);
            }
            await d422.seedPersonalSource(store, newReport: 'SPP-2611-0000002');
            await d422.uploadRetainedSource(
              store,
              uploadGate,
              initialOwnership: true,
              expectedReports: 1,
              expectedConnection: expectedConnection,
              expectedEpoch: expectedEpoch,
            );
          } finally {
            if (processCut) {
              SharedPreferencesStorePlatform.instance = savedPreferences;
            }
          }
        }
        if (officialSave && !savedAfterReclaim) {
          await verifyOfficialSave();
          return;
        }
        if (roundTrip || preservedHeadless) {
          controller.stop();
          final previousPaths = PathProviderPlatform.instance;
          PathProviderPlatform.instance = _D422FixturePaths(base);
          addTearDown(() => PathProviderPlatform.instance = previousPaths);
          await SharingStatusService(store: store).markSharingSelected();
          final origin = (await store.meta('sharing_capture_origin_v1'))!;
          final approvalBytes = (await store.meta(reconfirmationKey))!;
          final oldCreation = await slotFile.readAsBytes();
          final diagnostics = <String>[];
          final sink = RuntimeDiagnostics.sink;
          RuntimeDiagnostics.sink = diagnostics.add;
          addTearDown(() => RuntimeDiagnostics.sink = sink);

          Future<CommunityGate> coldGate() async {
            // The worker and the next foreground isolate have separate
            // in-memory cloud services even though they use the same DB.
            final cloud = CloudAvailability.shared;
            if (identical(cloud?.store, store)) {
              cloud?.dispose();
              CloudAvailability.shared = null;
            }
            await LocalDbService.closeDb();
            await CommunityStore.closeForTest(path);
            await restart();
            await host.command({'op': 'storage_attach'});
            await startupF6();
            store = await CommunityStore.open(path: path, scopeRoot: scope);
            AuthCommitFenceBindings.sessionTransitions = null;
            AuthCommitFenceBindings.businessUnits = null;
            AuthControlWiring.invoker = host.invoke;
            await d422.auth.recheckPreparation();
            final next = makeGate();
            addTearDown(next.dispose);
            CommunityWiring.gate = next;
            return next;
          }

          Future<void> checkReconnect(
            CommunityGate current, {
            bool refresh = true,
          }) async {
            final before = d422.requests.length;
            final result = await current.continuePendingReconfirmation();
            if (refresh) await current.refreshNow();
            expect((result?.code, current.writerSuperseded), ('pending', true));
            expect(
              (await current.deviceSharingVerdict).state,
              'writer_superseded',
            );
            expect(await hasReconfirmedAccess(store, approval.record), isFalse);
            expect(await SharingWorkAdmission.read(store), isNull);
            expect(
              await SharingWorkAdmission.read(store, foreground: true),
              isNull,
            );
            await tester!.pumpWidget(
              MaterialApp(
                home: Scaffold(body: WriterReconnectNotice(gate: current)),
              ),
            );
            expect(find.text(WriterReconnectNotice.button), findsOneWidget);
            expect(d422.requests.length, before);
          }

          Future<String> seedWriterJournal(String id, Map<String, Object?> writer) async {
            await d422.seedPersonalSource(store, newReport: id);
            final event = (await store.db.query('source_journal',
              where: 'source_report_id=?', whereArgs: [id],
            )).single['event_id']! as String;
            // Seed the writer stamp that would have been saved by the prior
            // resend. The fixture's local draft uses the original grant origin.
            await store.db.update('source_journal', {
              'connection_id': writer['connection_id'],
              'writer_epoch': writer['writer_epoch'],
            }, where: 'event_id=?', whereArgs: [event]);
            return event;
          }
          Future<void> holdJournal(String event) => store.db.update(
            'source_journal', {'blocked_reason': 'fixture_held'},
            where: 'event_id=?', whereArgs: [event],
          );
          Future<void> addLegacyOutbox(String event) => store.db.insert('outbox', {
            'event_id': event,
            'state': 'pending',
            'enqueued_trigger': 'fine_estimate_resend',
            'enqueued_at': D422HostFixture.at,
          });
          Future<({String item, String key, String event, String scope})> linkReport(String id) async {
            final context = (await store.activeContext())!;
            final event = await seedWriterJournal(id, context);
            final local = await store.localDatasetId();
            final scope = ShareUploadScope(
              projectNamespace: d422.namespace, ownerId: D422HostFixture.owner,
              datasetKey: d422.dataset, localDatasetId: local,
              consentGrantId: D422HostFixture.grant,
            );
            final stateScope = v3StateScope(
              owner: scope.ownerId, dataset: scope.datasetKey, local: local,
            );
            final queueScope = v3NormalQueueScope(
              namespace: scope.projectNamespace, owner: scope.ownerId,
              local: local, context: context,
            );
            final sharing = AllowedSharing();
            await NormalV3Writer.run(
              store: store, sharing: sharing, owner: scope.ownerId,
              readSession: d422.auth.externalAuthSession,
              body: (writer) async {
                final bridge = NormalCaptureBridge(
                  queue: V3SourceQueue(store.db, queueScope,
                    writeExecutor: writer.atomic, current: writer.currentInTx),
                  source: V3StoredSource(db: await LocalDbService.db, current: () async => true),
                  state: writer.state(stateScope), stateIn: (tx) => writer.stateIn(tx, stateScope),
                  scope: scope, context: context, sharing: sharing,
                );
                await bridge.initialize();
                await bridge.link(pageBudget: 1);
              },
            );
            final pending = (await store.db.query('v3_source_queue',
              where: "scope=? AND source_id=? AND delivery='pending'", whereArgs: [queueScope, id],
            )).single;
            final key = normalCaptureLinkKey(queueScope, event);
            final link = await SqlV3State(store.db, stateScope).read(key);
            expect(link?['queue_item_id'], pending['item_id']);
            // Leave these held pending rows in-place while uploading a different report.
            await store.db.update('v3_source_queue', {
              'next_retry_ms': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
            }, where: 'item_id=?', whereArgs: [pending['item_id']]);
            await holdJournal(event);
            return (item: pending['item_id']! as String, key: key, event: event, scope: stateScope);
          }
          final originalCapture = cloudRecovery
              ? await linkReport('SPP-2611-0000029')
              : null;

          if (preservedHeadless) {
            // vc288 had already reclaimed once. Its next worker deactivated
            // that later writer without mirroring the denial to preferences.
            const vc288Connection = '70000000-0000-4000-8000-000000000006';
            const vc288Epoch = 6;
            final storedConnection = (await d422.storage.read(
              key: 'community_connection_v1',
            ))!;
            const writer = {
              'connection_id': vc288Connection,
              'writer_epoch': vc288Epoch,
            };
            await d422.storage.write(
              key: 'community_connection_v1',
              value: jsonEncode({...jsonDecode(storedConnection) as Map, ...writer}),
            );
            final priorProof = AccessEvidence.decode(
              prefs.getString(processingIdentityKey),
            )!;
            await prefs.setString(processingIdentityKey, jsonEncode({
              ...({...priorProof}
                ..remove('reconfirmation_id')
                ..remove('reconfirmation_denial')),
              'context': {...priorProof['context'] as Map, ...writer},
            }));
            d422.respondingConnection = vc288Connection;
            d422.respondingEpoch = vc288Epoch;
            await store.transaction((tx) async {
              await tx.update('context', writer);
              await store.setMeta(
                'access_explicit_denial_v1',
                'writer_superseded',
                tx,
              );
              await store.setMeta('access_denial_revision_v1', '11', tx);
              await store.deactivateContext(
                'gate:writer_superseded',
                executor: tx,
              );
            });
            await prefs.setString(accessRevisionKey, '11');
            await prefs.setBool(
              UserActionNotifier.prefsWriterSuperseded,
              false,
            );
            expect(
              (await store.context())?['inactive_reason'],
              'gate:writer_superseded',
            );
            expect(
              prefs.getBool(UserActionNotifier.prefsWriterSuperseded),
              isFalse,
            );
            d422.otherDevice = true;
          } else {
            d422.otherDevice = true;
            await gate.refreshNow();
            expect(await store.activeContext(), isNull);
            expect(
              prefs.getBool(UserActionNotifier.prefsWriterSuperseded),
              isTrue,
            );
          }

          var current = await coldGate();
          await checkReconnect(current);
          var registrations = 0;
          Future<void> reclaim(int epoch) async {
            final connection =
                '70000000-0000-4000-8000-${epoch.toString().padLeft(12, '0')}';
            d422.connectionRegistration = (request) async {
              registrations++;
              final body = jsonDecode(request.body) as Map;
              expect(body['takeover'], isTrue);
              expect(body['dataset_key'], d422.dataset);
              d422.respondingConnection = connection;
              d422.respondingEpoch = epoch;
              d422.otherDevice = false;
              return http.Response(
                jsonEncode({
                  'protocol': 3,
                  'connection_id': connection,
                  'writer_epoch': epoch,
                  'superseded_previous': true,
                }),
                200,
                headers: const {'content-type': 'application/json'},
              );
            };
            expect(
              await current.requestTakeover(),
              isTrue,
              reason: 'epoch $epoch: ${current.state.state} ${current.state.reasons}\n'
                  '${diagnostics.skip(diagnostics.length > 24 ? diagnostics.length - 24 : 0).join('\n')}',
            );
            expect(current.canEnter, isTrue);
            expect(current.writerSuperseded, isFalse);
            expect(await store.meta('access_explicit_denial_v1'), isNull);
            final context = (await store.activeContext())!;
            expect(context['connection_id'], connection);
            expect(context['writer_epoch'], epoch);
            expect(await SharingWorkAdmission.read(store), isNotNull);
          }

          Future<PostBindReapproval?> readMaintenance() =>
              current.readPostBindReapproval(
                shared: path,
                personal: personalPath,
                username: D422HostFixture.user,
                reader: owner,
                record: approval.record,
              );

          Future<void> expectMaintenanceMatches() async {
            final previous = diagnostics.length;
            expect(
              await readMaintenance(),
              isNull,
              reason: 'current access is already valid',
            );
            final maintenance = diagnostics.skip(previous);
            for (final phase in [
              'maintenanceBinding',
              'maintenanceCurrentAccess',
            ]) {
              expect(
                maintenance.where(
                  (line) =>
                      line.contains('"phase":"$phase"') &&
                      line.contains('"code":"maintenance_match"'),
                ),
                isNotEmpty,
                reason: maintenance
                    .where((line) => line.contains('maintenance'))
                    .join('\n'),
              );
            }
            expect(
              maintenance.where(
                (line) => line.contains('maintenance_mismatch'),
              ),
              isEmpty,
            );
          }

          Future<void> upload(int epoch, {String? report}) async {
            await d422.seedPersonalSource(
              store,
              newReport:
                  report ?? 'SPP-2611-${epoch.toString().padLeft(7, '0')}',
            );
            await d422.uploadRetainedSource(
              store,
              current,
              initialOwnership: true,
              expectedConnection: d422.respondingConnection,
              expectedEpoch: epoch,
            );
          }

          await reclaim(preservedHeadless ? 9 : 7);

          Future<void> enterLegacyCloudOutage() async {
            expect(await hasReconfirmedAccess(store, approval.record), isTrue);
            await ConsentHistory(store).pauseCapture(
              d422.fingerprint,
              d422.dataset,
            );
            final active = (await store.activeContext())!;
            final snapshot = AccessEvidence.decode(
              await store.meta('offline_capture'),
            );
            expect(snapshot?['context'], active);
            expect(snapshot?['blocked_reason'], isNull);
            // Exercise the inactive context retained by older clients.
            await store.deactivateContext('cloud_unavailable');
            expect(await store.activeContext(), isNull);
            expect(await hasReconfirmedAccess(store, approval.record), isFalse);
            current = await coldGate();
          }

          Future<void> checkCloudRecovery(int epoch) async {
            final before = d422.requests.length;
            final previous = (await store.context())!;
            d422.onStatus = () async {
              expect(await store.activeContext(), isNull);
              expect(await SharingWorkAdmission.read(store), isNull);
            };
            try {
              final restored = await recoverRetainedCloudWriter(
                store, auth: d422.auth, live: () => true,
              );
              expect(restored?.status, isNotNull, reason: diagnostics
                  .where((line) => line.contains('maintenance'))
                  .join('\n'));
              expect(restored?.retry, isFalse);
            } finally {
              d422.onStatus = null;
            }
            expect(d422.requests.skip(before), [
              '/auth/v1/user', '/functions/v1/community-account/status',
            ]);
            final active = (await store.activeContext())!;
            expect(active['connection_id'], previous['connection_id']);
            expect(active['writer_epoch'], epoch);
            expect(await store.meta('offline_capture'), isNull);
            expect(await hasReconfirmedAccess(store, approval.record), isTrue);
            expect(await SharingWorkAdmission.read(store), isNotNull);
            expect(await store.meta(reconfirmationKey), approvalBytes);
            expect(await store.meta(reconfirmationFenceKey), rawFence);
          }

          if (cloudRecovery && !repeatedRecovery) {
            final event = originalCapture!.event;
            await addLegacyOutbox(event);
            final before = await store.db.query('outbox');
            final pending = await store.db.query(
              'v3_source_queue',
              where: "item_id=? AND delivery='pending'",
              whereArgs: [originalCapture.item],
            );
            expect(pending, hasLength(1));
            await enterLegacyCloudOutage();
            const connectionKey = 'community_connection_v1';
            final savedWriter = (await d422.storage.read(key: connectionKey))!;
            final savedProof = prefs.getString(processingIdentityKey)!;
            final savedCapture = (await store.meta('offline_capture'))!;
            final staleEpoch = {'writer_epoch': d422.initialEpoch};
            String withStaleEpoch(String raw) {
              final value = AccessEvidence.decode(raw)!;
              return jsonEncode({
                ...value,
                'context': {...value['context'] as Map, ...staleEpoch},
              });
            }
            try {
              await store.db.update('context', staleEpoch, where: 'id=1');
              await d422.storage.write(key: connectionKey, value: jsonEncode({
                ...AccessEvidence.decode(savedWriter)!, ...staleEpoch,
              }));
              await prefs.setString(processingIdentityKey,
                withStaleEpoch(savedProof));
              await store.setMeta('offline_capture', withStaleEpoch(savedCapture));
              final requests = d422.requests.length;
              expect(await recoverRetainedCloudWriter(
                store, auth: d422.auth, live: () => true,
              ), isNull, reason: 'different writer with a recycled epoch');
              expect(d422.requests, hasLength(requests));
            } finally {
              await store.db.update('context', {'writer_epoch': 7}, where: 'id=1');
              await d422.storage.write(key: connectionKey, value: savedWriter);
              await prefs.setString(processingIdentityKey, savedProof);
              await store.setMeta('offline_capture', savedCapture);
            }
            await checkCloudRecovery(7);
            expect(await store.db.query('outbox'), before);
            expect(await store.db.query(
              'v3_source_queue', where: 'item_id=?',
              whereArgs: [originalCapture.item],
            ), pending);
            await upload(7);
            return;
          }
          if (repeatedTakeover) {
            final originalScope = ((jsonDecode(
              (await store.meta(reconfirmationFenceKey))!,
            ) as Map)['remote_scopes'] as List).single as Map;
            final originalWriter = (originalScope['context'] as Map).cast<String, Object?>();
            expect(originalWriter['writer_epoch'], 1);
            final original = await seedWriterJournal('SPP-2611-0000030', originalWriter);
            await holdJournal(original);
            final intermediate = await linkReport('SPP-2611-0000031');
            const unlinkedSource = 'SPP-2611-0000033';
            final unlinked = await seedWriterJournal(unlinkedSource, (await store.activeContext())!);
            await holdJournal(unlinked);
            d422.otherDevice = true;
            expect(await refreshGateHeadless(
              store, sharing: AllowedSharing(), config: d422.config,
              prefs: prefs, secureStorage: d422.storage,
              client: CommunityAccountClient(supabaseUrl: d422.config.supabaseUrl,
                publishableKey: d422.config.publishableKey, client: d422.client),
            ), HeadlessGate.blocked);
            current = await coldGate();
            await checkReconnect(current);
            await reclaim(8);
            final newest = await linkReport('SPP-2611-0000032');
            final retainedEvents = [original, intermediate.event, unlinked, newest.event];
            for (final event in retainedEvents) {
              await addLegacyOutbox(event);
            }
            expect(await store.db.query('v3_source_queue',
                where: 'source_id=?', whereArgs: [unlinkedSource]), isEmpty);
            Future<List<Map<String, Object?>>> retainedRows(String table) => store.db.query(
              table, where: 'event_id IN (?, ?, ?, ?)',
              whereArgs: retainedEvents, orderBy: 'event_id',
            );
            final outboxBefore = await retainedRows('outbox');
            final journalBefore = await retainedRows('source_journal');
            expect(outboxBefore, hasLength(4));
            expect(outboxBefore.map((row) => row['state']), everyElement('pending'));
            expect(journalBefore.map((row) => row['writer_epoch']),
              unorderedEquals([originalWriter['writer_epoch'], 7, 7, 8]));
            final items = [
              if (originalCapture != null) originalCapture.item,
              intermediate.item,
              newest.item,
            ];
            Future<List<Map<String, Object?>>> pendingRows() => store.db.query(
              'v3_source_queue',
              where: "delivery='pending' AND item_id IN (${List.filled(items.length, '?').join(', ')})",
              whereArgs: items, orderBy: 'item_id',
            );
            final pendingBefore = await pendingRows();
            expect(pendingBefore, hasLength(items.length));
            Future<void> rejectTamperedQueue(
              Future<void> Function(String reason) expectRejected,
            ) async {
              final state = SqlV3State(store.db, intermediate.scope);
              final link = (await state.read(intermediate.key))!;
              await state.remove(intermediate.key);
              try {
                await expectRejected('missing capture link');
              } finally {
                await state.write(intermediate.key, link);
              }
              await state.write(intermediate.key, {
                ...link,
                'queue_item_id': newUuidV4(),
              });
              try {
                await expectRejected(
                  'W1 capture link points to a different queue item',
                );
              } finally {
                await state.write(intermediate.key, link);
              }

              final wrongScope = SqlV3State(
                store.db,
                'fixture-other-state-scope',
              );
              await state.remove(intermediate.key);
              try {
                await wrongScope.write(intermediate.key, link);
                await expectRejected(
                  'W3 capture link is stored in a different state scope',
                );
              } finally {
                await wrongScope.remove(intermediate.key);
                await state.write(intermediate.key, link);
              }

              final journal = (await store.db.query('source_journal',
                where: 'event_id=?', whereArgs: [intermediate.event],
              )).single;
              // Isolate the V3 witness from the legacy outbox's dataset guard.
              final linkedOutbox = outboxBefore.singleWhere(
                (row) => row['event_id'] == intermediate.event,
              );
              Future<void> setOutboxState(Object? state) => store.db.update(
                'outbox',
                {'state': state},
                where: 'event_id=?',
                whereArgs: [intermediate.event],
              );
              try {
                await setOutboxState('dead_letter');
                for (final (field, value) in [
                  ('dataset_key', 'e' * 64),
                  ('contributor_fingerprint', 'f' * 32),
                  ('consent_grant_id', newUuidV4()),
                ]) {
                  Future<void> change(Object? value) => store.db.update(
                    'source_journal', {field: value},
                    where: 'event_id=?', whereArgs: [intermediate.event],
                  );
                  await change(value);
                  try {
                    await expectRejected(
                      'capture link journal has a different $field',
                    );
                  } finally {
                    await change(journal[field]);
                  }
                }
              } finally {
                await setOutboxState(linkedOutbox['state']);
              }

              // Use the unlinked row so each failure exercises the legacy
              // outbox guard independently of the V3 capture-link witness.
              final originalEpoch = originalWriter['writer_epoch']! as int;
              final source = journalBefore.singleWhere((row) => row['event_id'] == unlinked);
              for (final (field, value) in <(String, Object?)>[
                ('contributor_fingerprint', 'f' * 32),
                ('dataset_key', 'e' * 64),
                ('consent_grant_id', newUuidV4()),
                ('local_dataset_id', newUuidV4()),
                ('project_namespace', 'fixture-other-project'),
                ('writer_epoch', originalEpoch),
                ('writer_epoch', originalEpoch - 1),
                ('writer_epoch', 8),
                ('writer_epoch', 9),
                ('writer_epoch', 7.5),
                ('connection_id', ''),
                ('connection_id', null),
              ]) {
                Future<void> change(Object? v) => store.db.update(
                  'source_journal', {field: v}, where: 'event_id=?', whereArgs: [unlinked],
                );
                await change(value);
                try {
                  await expectRejected(field);
                } finally {
                  await change(source[field]);
                }
              }

              final orphan = newUuidV4();
              try {
                // Simulate a corrupted historical DB, then restore normal FK enforcement.
                await store.db.execute('PRAGMA foreign_keys=OFF');
                await addLegacyOutbox(orphan);
                await store.db.execute('PRAGMA foreign_keys=ON');
                await expectRejected('orphan outbox row');
              } finally {
                await store.db.delete('outbox', where: 'event_id=?', whereArgs: [orphan]);
                await store.db.execute('PRAGMA foreign_keys=ON');
              }
            }

            if (repeatedRecovery) {
              // Reproduce publication of an account-only result on an active
              // writer, as in the existing 2.7.1 maintenance fixture.
              final binding = (await AccessBinding.current(
                store, prefs, auth: d422.auth, namespace: d422.namespace,
                dbOwner: () => owner.readReconfirmationMember(personalPath),
              ))!;
              final evidence = AccessEvidence(store, prefs);
              expect(await evidence.confirm(
                binding, await evidence.begin(), DateTime.now(),
                current: () async => true, uploadVerified: false,
              ), isTrue);
              expect(await hasReconfirmedAccess(store, approval.record), isFalse);
              // 요구 변경: 사용자 결정 D614(U1, 설명 뒤 추천안). The judgement
              // only reads; unsent earlier-writer rows stay and do not block.
              expect(
                (await readMaintenance())?.kind,
                PostBindReapprovalKind.maintenance,
                reason: 'retained earlier-writer rows no longer block',
              );
              // The same tamper matrix must still close plain maintenance.
              await rejectTamperedQueue((reason) async {
                expect(await readMaintenance(), isNull, reason: reason);
              });
              final candidate = (await confirmationFlow.candidate())!;
              expect(candidate.isPostBindReapproval, isTrue);
              expect(
                (await confirmationFlow.confirm(
                  candidate,
                  current: () => true,
                  chooseMethod: (_) async => null,
                )).outcome,
                ReconfirmationOutcome.saved,
              );
              await expectMaintenanceMatches();
              await upload(8, report: 'SPP-2611-00000018');
              await enterLegacyCloudOutage();
              expect(await readMaintenance(), isNull);
              await rejectTamperedQueue((reason) async {
                final before = d422.requests.length;
                expect(await recoverRetainedCloudWriter(
                  store, auth: d422.auth, live: () => true,
                ), isNull, reason: reason);
                expect(d422.requests, hasLength(before), reason: reason);
                expect(await store.activeContext(), isNull, reason: reason);
                expect(await SharingWorkAdmission.read(store), isNull, reason: reason);
              });
              await checkCloudRecovery(8);
            } else {
              await verifyOfficialSave(
                expectedConnection: d422.respondingConnection, expectedEpoch: 8,
                reopen: coldGate,
                verifyPending: (front) => rejectTamperedQueue((reason) async {
                  final before = d422.requests.length;
                  expect((await front.refreshNow()).canEnter, isFalse, reason: reason);
                  expect(d422.requests, hasLength(before), reason: reason);
                  expect(await store.meta(reapprovalProgressKey), isNull, reason: reason);
                }),
              );
            }
            expect(await pendingRows(), pendingBefore);
            expect(await retainedRows('outbox'), outboxBefore);
            expect(await retainedRows('source_journal'), journalBefore);
            if (repeatedRecovery) await upload(8);
            return;
          }
          if (savedAfterReclaim) {
            final journals = await store.db.query(
              'source_journal',
              where: 'connection_id=?',
              whereArgs: [D422HostFixture.connection],
              limit: 1,
            );
            final oldEvent = journals.single['event_id'];
            await store.db.insert('outbox', {
              'event_id': oldEvent,
              'state': 'blocked',
              'enqueued_trigger': 'recovery',
              'enqueued_at': D422HostFixture.at,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
            final oldRow = await store.db.query('source_journal',
                where: 'event_id=?', whereArgs: [oldEvent]);
            final oldOutbox = await store.db.query('outbox',
                where: 'event_id=?', whereArgs: [oldEvent]);
            await verifyOfficialSave(
              expectedConnection: d422.respondingConnection, expectedEpoch: 7,
              oldJournalEvent: oldEvent,
            );
            expect(await store.db.query('outbox',
                where: 'event_id=?', whereArgs: [oldEvent]), oldOutbox);
            expect(await store.db.query('source_journal',
                where: 'event_id=?', whereArgs: [oldEvent]), oldRow);
            return;
          }
          await expectMaintenanceMatches();
          if (roundTrip) {
            final currentProof = AccessEvidence.decode(
              prefs.getString(processingIdentityKey),
            )!;
            final vc288Proof = {...currentProof}
              ..remove('reconfirmation_id')
              ..remove('reconfirmation_denial');
            await prefs.setString(
              processingIdentityKey,
              jsonEncode(vc288Proof),
            );
            expect(await hasReconfirmedAccess(store, approval.record), isTrue);
            final eligible = await readMaintenance();
            expect(eligible, isNotNull);

            const denialKey = 'access_explicit_denial_v1';
            await store.setMeta(denialKey, 'writer_superseded');
            expect(await hasReconfirmedAccess(store, approval.record), isFalse);
            expect(await SharingWorkAdmission.read(store), isNull);
            await prefs.setBool(UserActionNotifier.prefsWriterSuperseded, true);
            for (final denial in [
              'kakao_required',
              'suspended',
              'official_account_change_required',
            ]) {
              await store.setMeta(denialKey, denial);
              expect(
                await readRetainedWriterReconnect(
                  store,
                  approval.record,
                  auth: d422.auth,
                ),
                isNull,
                reason: denial,
              );
            }
            await store.db.delete(
              'meta',
              where: 'key=?',
              whereArgs: [denialKey],
            );
            expect(
              await readRetainedWriterReconnect(
                store,
                approval.record,
                auth: d422.auth,
              ),
              isNull,
              reason: 'an active context cannot be superseded by preferences',
            );
            for (final reason in [
              'gate:kakao_required',
              'dataset_change',
              'gate:writer_superseded',
            ]) {
              await store.deactivateContext(reason);
              expect(
                await readRetainedWriterReconnect(
                  store,
                  approval.record,
                  auth: d422.auth,
                ),
                isNull,
                reason: reason,
              );
            }
            await store.db.update('context', {
              'state': 'active',
              'inactive_reason': null,
            });
            expect(
              await readMaintenance(),
              isNull,
              reason: 'superseded preference',
            );
            await prefs.setBool(
              UserActionNotifier.prefsWriterSuperseded,
              false,
            );

            Future<void> rejectSecure(
              String key,
              List<(String, Object)> changes,
            ) async {
              final raw = (await d422.storage.read(key: key))!;
              try {
                for (final (field, value) in changes) {
                  await d422.storage.write(
                    key: key,
                    value: jsonEncode({
                      ...jsonDecode(raw) as Map,
                      field: value,
                    }),
                  );
                  expect(await readMaintenance(), isNull, reason: field);
                }
              } finally {
                await d422.storage.write(key: key, value: raw);
              }
            }

            await rejectSecure('community_connection_v1', [
              ('connection_id', D422HostFixture.connection),
              ('writer_epoch', 6),
              ('dataset_key', 'e' * 64),
            ]);
            await rejectSecure(
              'community_consent_history_v1:${d422.fingerprint}',
              [('grant_id', newUuidV4())],
            );
            await rejectSecure(CommunityAuthService.sessionKey, [
              ('user_id', newUuidV4()),
            ]);
            for (final (field, value) in <(String, Object)>[
              ('owner_id', newUuidV4()),
              ('dataset_key', 'e' * 64),
              ('connection_id', newUuidV4()),
              ('writer_epoch', 99),
            ]) {
              await store.setMeta(
                'sharing_capture_origin_v1',
                jsonEncode({...jsonDecode(origin) as Map, field: value}),
              );
              expect(await readMaintenance(), isNull, reason: field);
            }
            await store.setMeta('sharing_capture_origin_v1', origin);
            expect(await readMaintenance(), isNotNull);

            final candidate = (await confirmationFlow.candidate())!;
            expect(candidate.isPostBindReapproval, isTrue);
            expect(
              (await confirmationFlow.confirm(
                candidate,
                current: () => true,
                chooseMethod: (_) async => null,
              )).outcome,
              ReconfirmationOutcome.saved,
            );
            await expectMaintenanceMatches();
            await upload(7);
            d422.otherDevice = true;
            final exposed = Completer<void>();
            final observedGate = current;
            void onChanged() {
              if (observedGate.writerSuperseded && !exposed.isCompleted) {
                exposed.complete();
              }
            }

            observedGate.addListener(onChanged);
            try {
              expect(
                await refreshGateHeadless(
                  store,
                  sharing: AllowedSharing(),
                  config: d422.config,
                  prefs: prefs,
                  secureStorage: d422.storage,
                  client: CommunityAccountClient(
                    supabaseUrl: d422.config.supabaseUrl,
                    publishableKey: d422.config.publishableKey,
                    client: d422.client,
                  ),
                ),
                HeadlessGate.blocked,
              );
              expect(
                await store.meta('access_explicit_denial_v1'),
                'writer_superseded',
              );
              expect(
                (await store.context())?['inactive_reason'],
                'gate:writer_superseded',
              );
              expect(
                prefs.getBool(UserActionNotifier.prefsWriterSuperseded),
                isTrue,
              );
              await exposed.future.timeout(const Duration(seconds: 10));
            } finally {
              observedGate.removeListener(onChanged);
            }
            await checkReconnect(current, refresh: false);
            current = await coldGate();
            await checkReconnect(current);
            await reclaim(8);
            await expectMaintenanceMatches();
            await upload(8);
          } else {
            await upload(9);
          }
          expect(registrations, roundTrip ? 2 : 1);
          final proof = AccessEvidence.decode(
            prefs.getString(processingIdentityKey),
          )!;
          expect(proof['reconfirmation_id'], approval.record.confirmationId);
          expect(
            proof['reconfirmation_denial'],
            await store.meta('access_denial_revision_v1'),
          );
          expect(await store.meta('sharing_capture_origin_v1'), origin);
          expect(await store.meta(reconfirmationKey), approvalBytes);
          expect(await store.meta(reconfirmationFenceKey), rawFence);
          expect(await store.meta(D422HostFixture.receiptKey), rawReceipt);
          expect(await pin.readAsBytes(), original);
          expect(await slotFile.readAsBytes(), oldCreation);
          expect(
            diagnostics.where(
              (line) => line.contains('"code":"evidence_denial"'),
            ),
            isEmpty,
          );
          return;
        }
        if (retainedTakeover) {
          controller.stop();
          final previousPaths = PathProviderPlatform.instance;
          PathProviderPlatform.instance = _D422FixturePaths(base);
          addTearDown(() => PathProviderPlatform.instance = previousPaths);
          await SharingStatusService(store: store).markSharingSelected();
          final origin = (await store.meta('sharing_capture_origin_v1'))!;
          final approvalBytes = (await store.meta(reconfirmationKey))!;
          final oldContext = (await store.activeContext())!;
          expect(
            (jsonDecode(origin) as Map)['connection_id'],
            oldContext['connection_id'],
          );
          expect(await hasReconfirmedAccess(store, approval.record), isTrue);

          // Mirror the durable superseded status seen on the old phone.
          await store.deactivateContext('writer:connection_superseded');
          await prefs.setBool(UserActionNotifier.prefsWriterSuperseded, true);
          d422.otherDevice = true;
          await LocalDbService.closeDb();
          await CommunityStore.closeForTest(path);
          await restart();
          await host.command({'op': 'storage_attach'});
          await startupF6();
          store = await CommunityStore.open(path: path, scopeRoot: scope);
          AuthCommitFenceBindings.sessionTransitions = null;
          AuthCommitFenceBindings.businessUnits = null;
          AuthControlWiring.invoker = host.invoke;
          await d422.auth.recheckPreparation();
          final reopened = makeGate();
          addTearDown(reopened.dispose);
          CommunityWiring.gate = reopened;
          final requestsAtStartup = d422.requests.length;
          await reopened.refreshNow();
          expect(d422.requests.length, requestsAtStartup);
          final verdict = await reopened.deviceSharingVerdict;
          expect(verdict.state, 'writer_superseded');
          expect(deviceSharingChecking(verdict), isFalse);
          expect(reopened.writerSuperseded, isTrue);
          expect(await reopened.refreshForSharingStart(), isFalse);
          expect(d422.requests.length, requestsAtStartup);
          await tester!.pumpWidget(
            Provider<OfficialAccountReconfirmation>.value(
              value: confirmationFlow,
              child: MaterialApp(
                home: Scaffold(
                  body: SharingReconfirmationCard(
                    fallback: WriterReconnectNotice(gate: reopened),
                  ),
                ),
              ),
            ),
          );
          expect(find.text(WriterReconnectNotice.button), findsOneWidget);
          final diagnostics = <String>[];
          final sink = RuntimeDiagnostics.sink;
          RuntimeDiagnostics.sink = diagnostics.add;
          try {
            expect(await confirmationFlow.candidate(), isNull);
            expect(await confirmationFlow.candidate(), isNull);
            await tester.pump();
            expect(find.text('지도 공유를 다시 확인해 주세요'), findsNothing);
            expect(
              diagnostics.where(
                (line) => line.contains('maintenance_mismatch'),
              ),
              isEmpty,
            );
          } finally {
            RuntimeDiagnostics.sink = sink;
          }
          expect(
            await SharingWorkAdmission.read(
              store,
              startSameAccountSharing: true,
            ),
            isNull,
          );
          expect(
            await SharingWorkAdmission.read(store, foreground: true),
            isNull,
          );
          expect(
            await SharingWorkAdmission.read(
              store,
              foreground: true,
              startSameAccountSharing: true,
            ),
            isNotNull,
          );

          Future<void> refused(
            String reason,
            FutureOr<void> Function() change,
            FutureOr<void> Function() restore,
          ) async {
            final priorRequests = List<String>.of(d422.requests);
            await change();
            try {
              expect(
                await SharingWorkAdmission.read(
                  store,
                  foreground: true,
                  startSameAccountSharing: true,
                ),
                isNull,
                reason: reason,
              );
              expect(await reopened.requestTakeover(), isFalse, reason: reason);
              await reopened.refreshNow();
              expect(
                (await reopened.deviceSharingVerdict).state,
                'verification_required',
                reason: reason,
              );
              expect(reopened.writerSuperseded, isFalse, reason: reason);
              await tester.pump();
              expect(
                find.text(WriterReconnectNotice.button),
                findsNothing,
                reason: reason,
              );
              expect(d422.requests, priorRequests, reason: reason);
            } finally {
              await restore();
            }
          }

          const suppliedMeta = {
            reconfirmationKey: '{',
            'access_explicit_denial_v1': 'kakao_required',
            'revoke_pending': '{}',
            reapprovalProgressKey: '{}',
            'local_dataset_id': 'different-local',
            'db_incarnation': '60000000-0000-4000-8000-000000000060',
            'work_generation': '123456',
            'source_generation': '123456',
          };
          for (final entry in suppliedMeta.entries) {
            final previous = await store.meta(entry.key);
            await refused(
              entry.key,
              () => store.setMeta(entry.key, entry.value),
              () async {
                if (previous == null) {
                  await store.db.delete(
                    'meta',
                    where: 'key=?',
                    whereArgs: [entry.key],
                  );
                } else {
                  await store.setMeta(entry.key, previous);
                }
              },
            );
          }
          final key = d422.key;
          await refused(
            'MAC',
            () => d422.key = List.filled(32, 255),
            () => d422.key = key,
          );
          await refused(
            'personal owner',
            () => LocalDbService.setMeta(
              LocalDbService.kakaoMemberMetaKey,
              '654321',
            ),
            () => LocalDbService.setMeta(
              LocalDbService.kakaoMemberMetaKey,
              _member,
            ),
          );
          await refused(
            'official account',
            () => prefs.setString(AppPrefsKeys.standaloneUsername, 'other'),
            () => prefs.setString(
              AppPrefsKeys.standaloneUsername,
              D422HostFixture.user,
            ),
          );
          await refused(
            'quarantined',
            () => prefs.setBool(AppPrefsKeys.communityOwnerQuarantined, true),
            () => prefs.remove(AppPrefsKeys.communityOwnerQuarantined),
          );
          final session = (await d422.storage.read(
            key: CommunityAuthService.sessionKey,
          ))!;
          await refused(
            'other Kakao session',
            () => d422.storage.write(
              key: CommunityAuthService.sessionKey,
              value: jsonEncode({
                ...jsonDecode(session) as Map,
                'kakao_id': '654321',
              }),
            ),
            () => d422.storage.write(
              key: CommunityAuthService.sessionKey,
              value: session,
            ),
          );
          final authRow = (await store.db.query('auth_authority')).single;
          await refused(
            'uncompleted approval',
            () => store.db.update('auth_authority', {
              'last_completed_op_id': newUuidV4(),
            }),
            () => store.db.update('auth_authority', {
              'last_completed_op_id': authRow['last_completed_op_id'],
            }),
          );
          await refused(
            'installation',
            () => changedInstallation = newUuidV4(),
            () => changedInstallation = null,
          );
          final personalFile = File(await LocalDbService.getDbPath());
          final originalPersonal = File('${personalFile.path}.identity-test');
          await refused(
            'file identity',
            () async {
              await LocalDbService.closeDb();
              final originalIdentity = await DatabaseFiles.identity(personalFile);
              await personalFile.rename(originalPersonal.path);
              await originalPersonal.copy(personalFile.path);
              expect(await DatabaseFiles.identity(personalFile), isNot(originalIdentity));
            },
            () async {
              await LocalDbService.closeDb();
              await personalFile.delete();
              await originalPersonal.rename(personalFile.path);
            },
          );

          // The same-connection reapproval still refuses a superseded writer.
          expect(
            await reopened.readPostBindReapproval(
              shared: path,
              personal: personalPath,
              username: D422HostFixture.user,
              reader: owner,
              record: approval.record,
            ),
            isNull,
          );
          await reopened.refreshNow();
          expect(
            (await reopened.deviceSharingVerdict).state,
            'writer_superseded',
          );
          const newWriter = '70000000-0000-4000-8000-000000000012';
          var registrations = 0;
          d422.connectionRegistration = (request) async {
            registrations++;
            final body = jsonDecode(request.body) as Map;
            expect(body['takeover'], isTrue);
            expect(body['dataset_key'], d422.dataset);
            d422.respondingConnection = newWriter;
            d422.respondingEpoch = 7;
            d422.otherDevice = false;
            return http.Response(
              jsonEncode({
                'protocol': 3,
                'connection_id': newWriter,
                'writer_epoch': 7,
                'superseded_previous': true,
              }),
              200,
              headers: const {'content-type': 'application/json'},
            );
          };
          expect(registrations, 0);
          expect(
            await reopened.requestTakeover(),
            isTrue,
            reason: '${reopened.state.state}: ${reopened.notice}',
          );
          expect(registrations, 1);
          expect(reopened.writerSuperseded, isFalse);
          expect(
            prefs.getBool(UserActionNotifier.prefsWriterSuperseded),
            isFalse,
          );
          final context = (await store.activeContext())!;
          expect(context['connection_id'], newWriter);
          expect(context['writer_epoch'], 7);
          final binding = (await AccessBinding.current(
            store,
            prefs,
            auth: d422.auth,
            namespace: d422.namespace,
          ))!;
          expect(
            await AccessEvidence(
              store,
              prefs,
            ).valid(binding, DateTime.now(), upload: true),
            isNotNull,
          );
          expect(reopened.canEnter, isTrue);
          expect(await SharingWorkAdmission.read(store), isNotNull);
          expect(
            await SharingWorkAdmission.read(store, foreground: true),
            isNotNull,
          );
          expect(await store.meta('sharing_capture_origin_v1'), origin);
          expect(await store.meta(reconfirmationKey), approvalBytes);
          expect(await store.meta(reconfirmationFenceKey), rawFence);
          expect(await store.meta(D422HostFixture.receiptKey), rawReceipt);
          expect(await pin.readAsBytes(), original);

          // A stale sender must first obtain fresh status. Admission still
          // allows that check and the unmodified send gate stops the upload.
          final confirmed = AccessEvidence.decode(
            prefs.getString(processingIdentityKey),
          )!;
          await prefs.setString(
            processingIdentityKey,
            jsonEncode({
              ...confirmed,
              'last_success_at': DateTime.now()
                  .subtract(const Duration(hours: 25))
                  .millisecondsSinceEpoch,
            }),
          );
          expect(
            await AccessEvidence(
              store,
              prefs,
            ).valid(binding, DateTime.now(), upload: true),
            isNull,
          );
          expect(await SharingWorkAdmission.read(store), isNotNull);
          await store.setMeta(statusVerificationKey, 'pending:${newUuidV4()}');
          expect(
            await AccessEvidence(
              store,
              prefs,
            ).valid(binding, DateTime.now(), upload: true),
            isNull,
          );
          expect(await SharingWorkAdmission.read(store), isNotNull);
          final requestsBeforeRefresh = d422.requests.length;
          expect((await reopened.refreshNow()).canEnter, isTrue);
          expect(d422.requests.skip(requestsBeforeRefresh), [
            '/functions/v1/community-account/status',
          ]);
          expect(
            await AccessEvidence(
              store,
              prefs,
            ).valid(binding, DateTime.now(), upload: true),
            isNotNull,
          );

          // Use a new report so the second ACK cannot come from the old writer.
          await d422.seedPersonalSource(store, newReport: 'SPP-2611-0000002');
          await d422.uploadRetainedSource(
            store,
            reopened,
            initialOwnership: true,
            expectedConnection: newWriter,
            expectedEpoch: 7,
            expectedReports: 1,
          );
          return;
        }
        if (maintenance) {
          controller.stop();
          final previousPaths = PathProviderPlatform.instance;
          PathProviderPlatform.instance = _D422FixturePaths(base);
          addTearDown(() => PathProviderPlatform.instance = previousPaths);
          final prefs = await SharedPreferences.getInstance();
          Future<CommunityGate> reopen({DateTime Function()? statusClock}) async {
            await CommunityStore.closeForTest(path);
            await restart();
            await host.command({'op': 'storage_attach'});
            await startupF6();
            store = await CommunityStore.open(path: path, scopeRoot: scope);
            AuthCommitFenceBindings.sessionTransitions = null;
            AuthCommitFenceBindings.businessUnits = null;
            AuthControlWiring.invoker = host.invoke;
            await d422.auth.recheckPreparation();
            final gate = makeGate(statusClock: statusClock);
            addTearDown(gate.dispose);
            CommunityWiring.gate = gate;
            return gate;
          }
          Future<ReconfirmationResult> accept(ReconfirmationCandidate candidate,
              {bool Function()? current}) => confirmationFlow.confirm(
            candidate, current: current ?? () => true,
            chooseMethod: (_) async => fail('the existing login must be kept'),
          );
          Future<ReconfirmationResult?> choose(
            ReconfirmationCandidate candidate, {required bool approve}
          ) async {
            final widget = tester!;
            final finished = Completer<ReconfirmationResult>();
            var calls = 0;
            await widget.pumpWidget(MaterialApp(
              home: Builder(builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (_) => Scaffold(body: SharingReconfirmationView(
                    maskedUsername: 'fi***',
                    postBindReapproval: candidate.isPostBindReapproval,
                    confirm: (current) async {
                      calls++;
                      final outcome = await accept(candidate, current: current);
                      finished.complete(outcome);
                      return outcome;
                    },
                    openSharing: () {},
                    openSupport: () {},
                  )),
                )),
                child: const Text('확인 열기'),
              )),
            ));
            await widget.tap(find.text('확인 열기'));
            await widget.pumpAndSettle();
            expect(find.text('이 연결로 공유 계속하기'), findsOneWidget);
            expect(calls, 0);
            await widget.tap(find.text(approve ? '이 연결로 공유 계속하기' : '나중에'));
            await widget.pump();
            final result = approve ? await finished.future : null;
            await widget.pumpAndSettle();
            expect(calls, approve ? 1 : 0);
            await widget.pumpWidget(const SizedBox.shrink());
            return result;
          }
          if (after271) {
            await AccessEvidence(store, prefs).reject('kakao_required');
            final prior = (await confirmationFlow.candidate())!;
            expect((await accept(prior)).outcome, ReconfirmationOutcome.saved);
          }
          final active = (await store.activeContext())!;
          final revision = (await store.meta('access_denial_revision_v1'))!;
          final origin = await store.meta('sharing_capture_origin_v1');
          final initialCreation = await slotFile.readAsBytes();
          final scopeBefore = AccessEvidence.decode(
            prefs.getString(processingIdentityKey),
          )!['queue_owner'];
          final ordinary = CommunityAccountClient(
            supabaseUrl: d422.config.supabaseUrl,
            publishableKey: d422.config.publishableKey,
            client: d422.client,
          );
          late final CommunityAccountStatus status;
          d422.requireFreshStatusHeader = false;
          try {
            status = await ordinary.status(
              accessToken: (await d422.auth.getAccessToken())!,
              connectionId: D422HostFixture.connection,
            );
          } finally {
            d422.requireFreshStatusHeader = true;
          }
          final binding = (await AccessBinding.current(
            store, prefs, auth: d422.auth, namespace: d422.namespace,
            dbOwner: () => owner.readReconfirmationMember(personalPath),
          ))!;
          final writer = status.confirmsActiveWriter(
            connectionId: active['connection_id'],
            dataset: binding.dataset,
            writerEpoch: active['writer_epoch'],
            ownerFingerprint: binding.owner,
            consentGrant: active['consent_grant_id'],
            policyVersion: active['policy_version'],
            policyHash: active['consent_text_sha256'],
          );
          expect(writer, isFalse);
          final evidence = AccessEvidence(store, prefs);
          expect(await evidence.confirm(
            binding, await evidence.begin(), DateTime.now(),
            current: () async => true, uploadVerified: writer,
          ), isTrue);
          String? overwritten = prefs.getString(processingIdentityKey);
          final proof = AccessEvidence.decode(overwritten)!;
          expect(proof['upload_verified'], isFalse);
          expect(proof['reconfirmation_id'], isNull);
          expect(proof['queue_owner'], scopeBefore);
          expect(await store.meta('access_explicit_denial_v1'), isNull);
          expect(await store.meta(reapprovalProgressKey), isNull);
          expect(await store.context(), active);
          if (!after271) {
            await prefs.remove(processingIdentityKey);
            overwritten = null;
          }
          var reopened = await reopen();
          expect(await hasReconfirmedAccess(store, approval.record), isFalse);
          var requests = d422.requests.length;
          expect((await reopened.continuePendingReconfirmation())?.code,
              'evidence_denial');
          expect(d422.requests, hasLength(requests));
          final candidate = await confirmationFlow.candidate();
          expect(candidate?.isPostBindReapproval, isTrue);
          await prefs.setBool(UserActionNotifier.prefsWriterSuperseded, true);
          try {
            expect(await reopened.readPostBindReapproval(
              shared: path, personal: personalPath, username: D422HostFixture.user,
              reader: owner, record: approval.record,
            ), isNull);
          } finally {
            await prefs.remove(UserActionNotifier.prefsWriterSuperseded);
          }
          expect(d422.requests, hasLength(requests));
          expect(await choose(candidate!, approve: false), isNull);
          expect((await accept(candidate, current: () => false)).outcome,
              ReconfirmationOutcome.changed);
          expect(prefs.getString(processingIdentityKey), overwritten);
          expect(await store.meta(reapprovalProgressKey), isNull);
          expect(d422.requests, hasLength(requests));
          if (after271) {
            var viewOpen = true;
            d422.onStatus = () async => viewOpen = false;
            try {
              expect((await accept(candidate, current: () => viewOpen)).outcome,
                  isNot(ReconfirmationOutcome.saved));
            } finally {
              d422.onStatus = null;
            }
            expect(prefs.getString(processingIdentityKey), overwritten);
            expect(await store.meta(reapprovalProgressKey), isNull);
            requests = d422.requests.length;
            final accessMismatchReasons = <String, Object?>{};
            Future<void> readAccessMismatch(String expectedReason) async {
              final logged = <Map<String, dynamic>>[];
              final sink = RuntimeDiagnostics.sink;
              RuntimeDiagnostics.sink = (line) {
                final record = jsonDecode(line.substring(
                  RuntimeDiagnostics.tag.length + 1,
                )) as Map<String, dynamic>;
                if (record['event'] == 'reconfirmation' &&
                    record['phase'] == 'maintenanceAccess' &&
                    record['code'] == 'maintenance_mismatch') {
                  logged.add(record);
                }
              };
              try {
                expect(
                  await reopened.readPostBindReapproval(
                    shared: path,
                    personal: personalPath,
                    username: D422HostFixture.user,
                    reader: owner,
                    record: approval.record,
                  ),
                  isNull,
                  reason: expectedReason,
                );
              } finally {
                RuntimeDiagnostics.sink = sink;
              }
              accessMismatchReasons[expectedReason] = logged.single['reason'];
            }

            const itemsScopeKey = 'user_action.items_scope';
            final itemsScope = prefs.getString(itemsScopeKey);
            final previousIdentity = prefs.getString(processingIdentityKey)!;
            await prefs.remove(processingIdentityKey);
            await prefs.setString(itemsScopeKey, 'unrelated-fixture-scope');
            try {
              await readAccessMismatch('queue_scope');
            } finally {
              await prefs.setString(processingIdentityKey, previousIdentity);
              if (itemsScope == null) {
                await prefs.remove(itemsScopeKey);
              } else {
                await prefs.setString(itemsScopeKey, itemsScope);
              }
            }

            const gateCacheKey = 'community_gate_cache_v1';
            final previousCache = prefs.getString(gateCacheKey);
            await prefs.setString(gateCacheKey, '{"state":"unrecognized"}');
            try {
              await readAccessMismatch('state_cache');
            } finally {
              if (previousCache == null) {
                await prefs.remove(gateCacheKey);
              } else {
                await prefs.setString(gateCacheKey, previousCache);
              }
            }

            await prefs.setString(
              processingIdentityKey,
              jsonEncode({
                ...proof,
                'access_revision': '${int.parse(revision) + 1}',
              }),
            );
            try {
              await readAccessMismatch('access_proof');
            } finally {
              await prefs.setString(processingIdentityKey, previousIdentity);
            }

            await store.setMeta(reapprovalProgressKey, '{"v":2}');
            try {
              await readAccessMismatch('progress_record');
            } finally {
              await store.db.delete(
                'meta',
                where: 'key=?',
                whereArgs: [reapprovalProgressKey],
              );
            }
            Future<void> rejectedMeta(String key, String? value) async {
              final previous = await store.meta(key);
              Future<void> set(String? raw) async {
                if (raw == null) {
                  await store.db.delete('meta', where: 'key=?', whereArgs: [key]);
                } else {
                  await store.setMeta(key, raw);
                }
              }
              try {
                await set(value);
                expect(await confirmationFlow.candidate(), isNull, reason: key);
                expect(prefs.getString(processingIdentityKey), overwritten);
                expect(d422.requests, hasLength(requests));
              } finally {
                await set(previous);
              }
            }
            for (final (key, value) in [
              ('access_denial_revision_v1', null),
              ('access_denial_revision_v1', '011'),
              ('access_denial_revision_v1', '12'),
              ('access_explicit_denial_v1', 'kakao_required'),
              ('access_explicit_denial_v1', 'unrecognized'),
              ('sharing_capture_origin_v1', null),
              (reconfirmationFenceKey, ' ${rawFence!}'),
              (D422HostFixture.receiptKey, ' ${rawReceipt!}'),
              ('creation_receipt', null),
              (reapprovalProgressKey, '{"v":2}'),
              (sameAccountResolutionKey, '{}'),
              (officialAccountChangeCompletionKey, '{}'),
              ('deletion_pending:fixture', '{}'),
              ('revoke_pending', '{}'),
            ]) {
              await rejectedMeta(key, value);
            }
            for (final bad in [null, 'broken', '12']) {
              try {
                if (bad == null) {
                  await prefs.remove(accessRevisionKey);
                } else {
                  await prefs.setString(accessRevisionKey, bad);
                }
                expect(await confirmationFlow.candidate(), isNull);
              } finally {
                await prefs.setString(accessRevisionKey, revision);
              }
            }
            await prefs.setString(processingIdentityKey,
                jsonEncode({...proof, 'queue_owner': 'another-owner'}));
            expect(await confirmationFlow.candidate(), isNull);
            await prefs.setString(processingIdentityKey, overwritten!);
            await rejectedMeta('sharing_capture_origin_v1',
                jsonEncode({...jsonDecode(origin!) as Map, 'writer_epoch': 6}));
            final multiple = jsonDecode(rawFence) as Map;
            (multiple['remote_scopes'] as List).add(
              (multiple['remote_scopes'] as List).single,
            );
            await rejectedMeta(reconfirmationFenceKey, jsonEncode(multiple));
            await rejectedMeta(
              ownershipUploadKey(activatedDb, D422HostFixture.owner),
              jsonEncode({
                'state': 'blocked', 'reason': 'ownership_conflict',
                'revision': '0', 'inquiry_id': 'OB1-ABCDEFGHIJKLMNOPQRSTUVWXYZ',
                'blocked_at': D422HostFixture.at,
              }),
            );
            await pin.writeAsBytes([...original, 10]);
            try {
              expect(await confirmationFlow.candidate(), isNull);
            } finally {
              await pin.writeAsBytes(original);
            }
            await LocalDbService.setMeta(LocalDbService.officialChangePendingKey, 'pending');
            try {
              expect(await confirmationFlow.candidate(), isNull);
            } finally {
              await LocalDbService.deleteMeta(LocalDbService.officialChangePendingKey);
              await LocalDbService.closeDb();
            }
            const foreignItem = 'fixture-foreign-queue';
            await store.db.insert('v3_source_queue', {
              'scope': 'v2:${'f' * 64}', 'item_id': foreignItem,
              'source_id': foreignItem, 'identity': 'f' * 64,
              'source_state': 'present', 'delivery': 'pending',
            });
            try {
              expect(await confirmationFlow.candidate(), isNull);
              await readAccessMismatch('outbox_scope');
            } finally {
              await store.db.delete('v3_source_queue', where: 'item_id=?',
                  whereArgs: [foreignItem]);
            }
            const connectionKey = 'community_connection_v1';
            for (final (key, field, changed) in [
              (CommunityAuthService.sessionKey, 'kakao_id', '42'),
              (CommunityAuthService.sessionKey, 'login_instance', _d),
              (connectionKey, 'writer_epoch', 6),
              (connectionKey, 'dataset_key', 'f' * 64),
              (historyKey, 'grant_id', _d),
            ]) {
              final originalValue = (await d422.storage.read(key: key))!;
              try {
                await d422.storage.write(key: key,
                    value: jsonEncode({...jsonDecode(originalValue) as Map, field: changed}));
                expect(await confirmationFlow.candidate(), isNull, reason: field);
              } finally {
                await d422.storage.write(key: key, value: originalValue);
              }
            }
            await store.db.update('auth_authority', {'last_completed_op_id': _d});
            expect(await confirmationFlow.candidate(), isNull);
            await store.db.update('auth_authority', {
              'last_completed_op_id': approval.record.confirmationId,
            });
            await store.db.update('context', {
              'state': 'inactive', 'inactive_reason': 'gate:kakao_required',
            });
            try {
              expect(await confirmationFlow.candidate(), isNull);
              await readAccessMismatch('connection_inactive');
            } finally {
              await store.db.update('context', active);
            }
            expect(accessMismatchReasons, {
              'queue_scope': 'queue_scope',
              'state_cache': 'state_cache',
              'access_proof': 'access_proof',
              'progress_record': 'progress_record',
              'outbox_scope': 'outbox_scope',
              'connection_inactive': 'connection_inactive',
            });
            expect(d422.requests, hasLength(requests));
            final remoteFailures = <(void Function(), void Function())>[
              (() => d422.otherDevice = true, () => d422.otherDevice = false),
              (() => d422.currentSessionBound = false, () => d422.currentSessionBound = true),
              (() => d422.respondingEpoch = 6, () => d422.respondingEpoch = 5),
              (() => d422.consentRevoked = true, () => d422.consentRevoked = false),
              (() => d422.ownershipBlocked = true, () => d422.ownershipBlocked = false),
              (() => d422.echoConnection = _d, () => d422.echoConnection = null),
              (() => d422.statusHeaders = {'age': '1'}, () => d422.statusHeaders = const {}),
              for (final code in [302, 401, 503])
                (() => d422.maintenanceStatusCode = code, () => d422.maintenanceStatusCode = null),
            ];
            for (final (apply, restore) in remoteFailures) {
              final before = (await confirmationFlow.candidate())!;
              try {
                apply();
                expect((await accept(before)).outcome, isNot(ReconfirmationOutcome.saved));
                expect(await store.meta(reapprovalProgressKey), isNull);
                expect(prefs.getString(processingIdentityKey), overwritten);
              } finally {
                restore();
              }
            }
            final secret = (await d422.storage.read(key: connectionKey))!;
            final secureCandidate = (await confirmationFlow.candidate())!;
            d422.onStatus = () => d422.storage.write(
              key: connectionKey,
              value: jsonEncode({...jsonDecode(secret) as Map, 'connection_secret': 'elsewhere'}),
            );
            try {
              expect((await accept(secureCandidate)).outcome,
                  isNot(ReconfirmationOutcome.saved));
              expect(await store.meta(reapprovalProgressKey), isNull);
              expect(prefs.getString(processingIdentityKey), overwritten);
            } finally {
              d422.onStatus = null;
              await d422.storage.write(key: connectionKey, value: secret);
            }
          }
          final initialPersonal = await DatabaseFiles.hash(File(personalPath));
          final platformPrefs = SharedPreferencesStorePlatform.instance;
          final cut = _CutReapprovalPrefs(await platformPrefs.getAll(), afterWrite: after271);
          SharedPreferencesStorePlatform.instance = cut;
          addTearDown(() => SharedPreferencesStorePlatform.instance = platformPrefs);
          expect((await accept((await confirmationFlow.candidate())!)).outcome,
              isNot(ReconfirmationOutcome.saved));
          expect(cut.armed, isFalse);
          final marker = jsonDecode((await store.meta(reapprovalProgressKey))!) as Map;
          expect(marker['v'], 2);
          final blockedBinding = (await AccessBinding.current(
            store, prefs, auth: d422.auth, namespace: d422.namespace,
            dbOwner: () => owner.readReconfirmationMember(personalPath),
          ))!;
          expect(await AccessEvidence(store, prefs).valid(
            blockedBinding, DateTime.now(), upload: true,
          ), isNull);
          expect(await SharingWorkAdmission.read(store), isNull);
          expect(await hasReconfirmedAccess(store, approval.record), isFalse);
          reopened = await reopen();
          final beforeResume = d422.requests.length;
          expect((await reopened.continuePendingReconfirmation())?.outcome,
              ReconfirmationOutcome.evidence);
          final retry = (await confirmationFlow.candidate())!;
          expect(d422.requests, hasLength(beforeResume));
          var wakes = 0;
          controller.start(
            () async => _D422TestUploader(() async => wakes++),
            sharing: SharingStatusService(
              serverCheck: () async => reopened.canEnter
                  ? SharingServerDecision.allowed : SharingServerDecision.denied,
            ),
          );
          await controller.idle();
          expect(wakes, 0);
          final sent = Completer<void>();
          final reply = Completer<void>();
          d422.onStatus = () async {
            sent.complete();
            await reply.future;
          };
          final saving = choose(retry, approve: true);
          try {
            await Future.any([sent.future, saving]);
            expect(sent.isCompleted, isTrue);
            expect((await accept(retry)).outcome, ReconfirmationOutcome.wait);
            expect(wakes, 0);
          } finally {
            d422.onStatus = null;
            reply.complete();
          }
          final saved = (await saving)!;
          expect(saved.outcome, ReconfirmationOutcome.saved, reason: saved.code);
          await controller.idle();
          expect(wakes, 1);
          controller.stop();
          expect(await store.meta(reapprovalProgressKey), isNull);
          expect(await hasReconfirmedAccess(store, approval.record), isTrue);
          expect((await confirmationFlow.candidate()), isNull);
          expect(await store.context(), active);
          expect(await store.meta('sharing_capture_origin_v1'), origin);
          expect(await store.meta('access_denial_revision_v1'), revision);
          expect(await store.meta(reconfirmationKey), approval.record.encoded);
          expect(await store.meta(reconfirmationFenceKey), rawFence);
          expect(await store.meta(D422HostFixture.receiptKey), rawReceipt);
          expect(await pin.readAsBytes(), original);
          expect(await slotFile.readAsBytes(), initialCreation);
          expect(await DatabaseFiles.hash(File(personalPath)), initialPersonal);
          expect(d422.requests.skip(beforeResume), [
            '/auth/v1/user', '/functions/v1/community-account/status',
          ]);
          final priorCloud = CloudAvailability.shared;
          try {
            for (final suffix in ['4', '5']) {
              expect(await refreshGateHeadless(
                store, sharing: AllowedSharing(), config: d422.config,
                client: ordinary, prefs: prefs,
              ), HeadlessGate.ok);
              await d422.seedPersonalSource(store, newReport: 'SPP-2611-000000$suffix');
              await d422.uploadRetainedSource(store, reopened, initialOwnership: true);
              expect(await store.db.query('v3_source_queue', where: "delivery='pending'"),
                  isEmpty);
              expect(await hasReconfirmedAccess(store, approval.record), isTrue);
            }
          } finally {
            if (priorCloud == null) CloudAvailability.shared?.dispose();
            CloudAvailability.shared = priorCloud;
          }
          reopened = await reopen();
          final ordinaryRestart = d422.requests.length;
          expect(await hasReconfirmedAccess(store, approval.record), isTrue);
          expect(await reopened.continuePendingReconfirmation(), isNull);
          expect(await confirmationFlow.candidate(), isNull);
          expect(d422.requests, hasLength(ordinaryRestart));
          if (screenOff) {
            await prefs.setBool(AppPrefsKeys.secureStorageV11Initialized, true);
            void freshEngine() {
              final old = SharingScope.service;
              if (old != null) SharingScope.release(old);
              CloudAvailability.shared?.dispose();
              CloudAvailability.shared = null;
              expect(SharingScope.service, isNull);
            }
            Future<void> legacyCloudState() async {
              await ConsentHistory(store).pauseCapture(
                d422.fingerprint, d422.dataset,
              );
              await store.deactivateContext('cloud_unavailable');
              expect(await store.activeContext(), isNull);
              expect(await store.meta('offline_capture'), isNotNull);
              expect(await hasReconfirmedAccess(store, approval.record), isFalse);
            }
            HeadlessObservation? observation;
            Future<HeadlessGate> verify(CommunityStore s, SharedPreferences p) =>
                refreshGateHeadless(
                  s, sharing: backgroundPrecheckSharing(store: s),
                  config: d422.config, client: ordinary, prefs: p,
                  observe: (value) => observation = value,
                );

            final pastProof = AccessEvidence.decode(prefs.getString(processingIdentityKey))!;
            final pastContext = Map<String, Object?>.from(pastProof['context'] as Map);
            pastContext['verified_at'] = '2026-11-26T00:00:00.000Z';
            await prefs.setString(processingIdentityKey,
                jsonEncode({...pastProof, 'context': pastContext}));
            expect(await hasReconfirmedAccess(store, approval.record), isTrue);
            await legacyCloudState();
            reopened = await reopen();
            freshEngine();
            final lastProof = prefs.getString(processingIdentityKey)!;
            final oldSnapshot = (await store.meta('offline_capture'))!;
            final before = d422.requests.length;
            for (final key in ['reconfirmation_id', 'reconfirmation_denial']) {
              final proof = AccessEvidence.decode(lastProof)!;
              expect(proof['upload_verified'], isTrue);
              expect(proof.remove(key), isNotNull);
              await prefs.setString(processingIdentityKey, jsonEncode(proof));
              expect(await dispatchFixedBackgroundTask(
                communityStatusTaskName, openStore: () async => store, verifyGate: verify,
              ), 'deferred', reason: key);
              expect(d422.requests, hasLength(before), reason: key);
              expect(await store.activeContext(), isNull, reason: key);
            }
            final incomplete = AccessEvidence.decode(lastProof)!;
            expect(incomplete['reconfirmation_id'], approval.record.confirmationId);
            incomplete['upload_verified'] = false;
            await prefs.setString(processingIdentityKey, jsonEncode(incomplete));
            expect(await dispatchFixedBackgroundTask(
              communityStatusTaskName, openStore: () async => store, verifyGate: verify,
            ), 'deferred');
            expect(d422.requests, hasLength(before));
            incomplete.remove('reconfirmation_id');
            await prefs.setString(processingIdentityKey, jsonEncode(incomplete));
            expect(await dispatchFixedBackgroundTask(
              communityStatusTaskName, openStore: () async => store, verifyGate: verify,
            ), 'deferred');
            expect(d422.requests, hasLength(before));
            await prefs.setString(processingIdentityKey, lastProof);
            await store.setMeta('offline_capture', '{}');
            expect(await dispatchFixedBackgroundTask(
              communityStatusTaskName, openStore: () async => store, verifyGate: verify,
            ), 'deferred');
            expect(d422.requests, hasLength(before));
            final changedSnapshot = AccessEvidence.decode(oldSnapshot)!;
            changedSnapshot['context'] = {
              ...changedSnapshot['context'] as Map,
              'verified_at': '2026-11-26T12:00:00.000Z',
            };
            await store.setMeta('offline_capture', jsonEncode(changedSnapshot));
            expect(await dispatchFixedBackgroundTask(
              communityStatusTaskName, openStore: () async => store, verifyGate: verify,
            ), 'deferred');
            expect(d422.requests, hasLength(before));
            expect(await store.activeContext(), isNull);
            await store.setMeta('offline_capture', oldSnapshot);
            await store.setMeta('access_explicit_denial_v1', 'consent_revoked');
            expect(await dispatchFixedBackgroundTask(
              communityStatusTaskName, openStore: () async => store, verifyGate: verify,
            ), 'deferred');
            expect(d422.requests, hasLength(before));
            await store.db.delete('meta', where: 'key=?', whereArgs: ['access_explicit_denial_v1']);

            d422.respondingEpoch++;
            expect(await dispatchFixedBackgroundTask(
              communityStatusTaskName, openStore: () async => store, verifyGate: verify,
            ), 'deferred');
            d422.respondingEpoch--;
            expect(await store.activeContext(), isNull);
            expect(reservations, isEmpty);

            const storedConnection = 'community_connection_v1';
            final connection = (await d422.storage.read(key: storedConnection))!;
            d422.onStatus = () => d422.storage.write(
              key: storedConnection,
              value: jsonEncode({...jsonDecode(connection) as Map, 'connection_secret': 'changed'}),
            );
            try {
              expect(await dispatchFixedBackgroundTask(
                communityStatusTaskName, openStore: () async => store, verifyGate: verify,
              ), 'deferred');
              expect(await store.activeContext(), isNull);
            } finally {
              d422.onStatus = null;
              await d422.storage.write(key: storedConnection, value: connection);
            }

            final previousPrefs = SharedPreferencesStorePlatform.instance;
            final interruptedPrefs = _CutReapprovalPrefs(
              await previousPrefs.getAll(), afterWrite: true,
            );
            SharedPreferencesStorePlatform.instance = interruptedPrefs;
            addTearDown(() => SharedPreferencesStorePlatform.instance = previousPrefs);
            expect(await dispatchFixedBackgroundTask(
              communityStatusTaskName, openStore: () async => store, verifyGate: verify,
            ), 'deferred');
            expect(observation?.result, HeadlessGate.blocked);
            expect(interruptedPrefs.armed, isFalse);
            expect(await hasPendingStatusVerification(store.db), isTrue);
            expect(await store.activeContext(), isNull);
            expect(await hasReconfirmedAccess(store, approval.record), isFalse);
            expect(await store.meta('offline_capture'), oldSnapshot);

            final query = d422.requests.length;
            d422.onStatus = () async { expect(await store.activeContext(), isNull); };
            try {
              expect(await dispatchFixedBackgroundTask(
                communityStatusTaskName, openStore: () async => store, verifyGate: verify,
              ), 'executed');
            } finally {
              d422.onStatus = null;
            }
            expect(d422.requests.skip(query), [
              '/auth/v1/user', '/functions/v1/community-account/status',
            ]);
            expect(reservations, contains('community-upload-wake-v3'));
            expect(await store.meta('offline_capture'), isNull);
            expect(await hasReconfirmedAccess(store, approval.record), isTrue);

            final today = dueKey(DateTime.now().toUtc());
            final currentContext = (await store.activeContext())!;
            await store.db.insert('schedule_runs', {
              'project_namespace': projectNamespace(
                CommunityAuthConfig.fromEnvironment.supabaseUrl,
              ),
              'contributor_fingerprint': d422.fingerprint,
              'local_dataset_id': await store.localDatasetId(),
              'writer_epoch': currentContext['writer_epoch'],
              'schedule_key': today, 'scheduled_date_kst': today,
              'due_at_utc': isoUtc(DateTime.now()), 'state': 'succeeded',
            }, conflictAlgorithm: ConflictAlgorithm.replace);
            await d422.seedPersonalSource(store, newReport: 'SPP-2611-0000006');
            await legacyCloudState();
            freshEngine();
            final recoveryQuery = d422.requests.length;
            d422.onStatus = () async { expect(await store.activeContext(), isNull); };
            final entered = Completer<void>();
            final allowBatch = Completer<void>();
            var acked = 0;
            var finished = false;
            final run = dispatchFixedBackgroundTask(
              communityRecoveryTaskName,
              openStore: () async => store,
              verifyGate: verify,
              recoveryCheck: (_, {now}) async => true,
              upload: (_) async {
                final service = SharingScope.service;
                expect(service, isNotNull);
                expect(await hasReconfirmedAccess(store, approval.record), isTrue);
                entered.complete();
                await allowBatch.future;
                await d422.uploadRetainedSource(
                  store, reopened, initialOwnership: true, workerSharing: service!,
                );
                acked++;
                return const UploadRunResult(runId: '', result: 'sent', runIdKeyed: false);
              },
            ).whenComplete(() => finished = true);
            try {
              await Future.any([entered.future, run]);
              expect(entered.isCompleted, isTrue);
              expect(finished, isFalse);
              expect(acked, 0);
            } finally {
              allowBatch.complete();
              d422.onStatus = null;
            }
            expect(await run, 'executed');
            expect(acked, 1);
            expect(d422.requests.skip(recoveryQuery), [
              '/auth/v1/user', '/functions/v1/community-account/status',
            ]);
            expect(await store.meta(reconfirmationKey), approval.record.encoded);
            expect(await store.meta(reconfirmationFenceKey), rawFence);
            expect(await store.meta(D422HostFixture.receiptKey), rawReceipt);
            expect(await store.meta('sharing_capture_origin_v1'), origin);
            expect(await store.meta('access_denial_revision_v1'), revision);
            expect(await store.db.query('v3_source_queue', where: "delivery='pending'"), isEmpty);
            expect(await hasPendingStatusVerification(store.db), isFalse);
            await legacyCloudState();
            final ownershipKey = ownershipUploadKey(
              (await store.meta('db_incarnation'))!,
              D422HostFixture.owner,
            );
            final snapshotAtMs = (jsonDecode(
              (await store.meta('$ownershipKey:snapshot_meta'))!,
            ) as Map)['at_ms'] as int;
            final snapshotAt = DateTime.fromMillisecondsSinceEpoch(snapshotAtMs);
            var gateNow = snapshotAt.add(const Duration(seconds: 10));
            final widget = tester!;
            d422.serverClock = () => gateNow;
            try {
              reopened = await reopen(statusClock: () => gateNow);
              // A fresh process binds cloud bookkeeping to its own open store.
              final oldCloud = CloudAvailability.shared;
              CloudAvailability.shared = CloudAvailability(store, d422.config.supabaseUrl);
              addTearDown(() {
                CloudAvailability.shared?.dispose();
                CloudAvailability.shared = oldCloud;
              });
              final appQuery = d422.requests.length;
              expect((await reopened.requireFreshSharing()).canEnter, isTrue);
              expect(d422.requests.skip(appQuery), [
                '/auth/v1/user', '/functions/v1/community-account/status',
              ]);
              expect(await hasReconfirmedAccess(store, approval.record), isTrue);
              await d422.seedPersonalSource(store, newReport: 'SPP-2611-0000007');
              final front = assembleSharingStatus(store: store,
                requireFreshSharing: reopened.requireFreshSharing,
              );
              expect(await front.isSharingActive(), isTrue);
              widget.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
              addTearDown(() => widget.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
              final complete = Completer<void>();
              var runs = 0;
              var staleRequests = 0;
              final uploader = _D422TestUploader(() async {
                runs++;
                if (runs == 1) {
                  final before = d422.requests.length;
                  gateNow = gateNow.add(
                    communityGateFreshMaxAge + const Duration(seconds: 1),
                  );
                  Future<T> write<T>(Future<T> Function(Transaction tx) body) => store.transaction(body);
                  await expectLater(
                    CloudAvailability.withWriteExecutor(write, reopened.requireFreshSharing),
                    throwsA(isA<AuthFreshSharingRequired>()),
                  );
                  expect(d422.requests, hasLength(before));
                  staleRequests = d422.requests.length;
                } else {
                  try {
                    expect(d422.requests.skip(staleRequests),
                        ['/functions/v1/community-account/status']);
                    await d422.uploadRetainedSource(store, reopened, initialOwnership: true);
                    complete.complete();
                  } catch (error, stack) {
                    complete.completeError(error, stack);
                    rethrow;
                  }
                }
              }, result: () => runs == 1
                  ? const UploadRunResult(runId: '', result: 'more_pending',
                      errorCode: 'fresh_status_required')
                  : const UploadRunResult(runId: '', result: 'sent'));
              controller.start(() async => uploader, sharing: front);
              try {
                await complete.future.timeout(const Duration(minutes: 2));
                await controller.idle();
              } finally {
                controller.stop();
              }
              expect(runs, 2);
              expect(await store.db.query('v3_source_queue', where: "delivery='pending'"), isEmpty);
            } finally {
              d422.serverClock = null;
            }

            // A6 runs for minutes. Freeze the gate clock at entry so the
            // 300-second ownership refresh boundary and the 60-second status
            // age stay deterministic regardless of test duration. Entry time
            // is used (not the earlier +60s gate) so every proof written before
            // A6 stays non-negative and non-stale for this fixed clock.
            final a6Now = DateTime.now().toUtc();
            d422.serverClock = () => a6Now;
            late final CommunityAuthService restored;
            try {
              // The earlier UI engines are detached. The test harness keeps one
              // Dart isolate, so their old lifecycle listeners need detaching too.
              for (final old in foregroundGates) {
                widget.binding.removeObserver(old);
                old.stopPolling();
              }

              // Continue on the same SQLite family after the paused-screen ACK.
              var foregroundEntries = 0;
              Future<void> usePersonalApp(String session, Stopwatch entry) async {
                final widget = tester;
                final beforeRequests = d422.requests.length;
                final beforeChecks = foregroundSharedChecks;
                await LocalDbService.closeDb();
                debugPrint('A6 personal DB prepared for the foreground engine');
                foregroundStorage = session;
                final personalProvider = ReportProvider();
                final personalGate = CommunityGate(
                  auth: d422.auth,
                  appMode: () => 'standalone',
                  officialAccountId: () async => personalProvider.standaloneUsername,
                  datasetGeneration: () => personalProvider.accountConfigEpoch,
                  sharingStartup: SharingStartupPhase.waitingForWorker,
                  statusClock: () => a6Now,
                );
                Future<void> until(Finder finder) async {
                  while (finder.evaluate().isEmpty && entry.elapsed < const Duration(seconds: 30)) {
                    await widget.pump(const Duration(milliseconds: 80));
                    await Future<void>.delayed(const Duration(milliseconds: 20));
                  }
                  expect(finder, findsWidgets);
                }
                final report = find.byWidgetPredicate((widget) => widget is ReportListCard && widget.report.id == 'SPP-2611-0000020');
                try {
                  widget.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
                  await widget.pumpWidget(const StartupLoadingApp());
                  expect(find.byType(StartupLoadingScreen), findsOneWidget);
                  final firstFrameMs = entry.elapsedMilliseconds;
                  expect(entry.elapsed, lessThan(const Duration(seconds: 5)));
                  await personalProvider.init();
                  debugPrint('A6 personal provider initialized');
                  expect(personalProvider.isConfigured, isTrue);
                  expect(personalProvider.appMode, AppMode.standalone);
                  await widget.pumpWidget(MultiProvider(
                    providers: [
                      ChangeNotifierProvider<ReportProvider>.value(value: personalProvider),
                      ChangeNotifierProvider<CommunityGate>.value(value: personalGate),
                      ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
                    ],
                    child: const SafetyReportApp(),
                  ));
                  await personalGate.refreshPersonal();
                  expect(personalGate.personalAllowed, isTrue,
                    reason: 'Personal startup reported ${personalGate.personalStatus.name}');
                  await until(find.byType(MainNavigationScreen));
                  debugPrint('A6 personal home visible');
                  await widget.tap(find.text('신고내역'));
                  await until(report);
                  await widget.tap(report.first);
                  await until(find.byType(ReportDetailSheet));
                  final detailMs = entry.elapsedMilliseconds;
                  expect(entry.elapsed, lessThan(const Duration(seconds: 30)));
                  expect(personalGate.isChecked, isFalse);
                  expect(personalGate.canEnter, isFalse);
                  expect(personalGate.readySharedStore, isNull);
                  expect(foregroundSharedChecks, beforeChecks);
                  expect(d422.requests, hasLength(beforeRequests));
                  expect(await host.command({'op': 'storage_call', 'sessionId': session,
                    'method': 'transferCommunityOpenAllowed', 'args': <String, Object?>{},
                  }), {'value': false});
                  foregroundEntries++;
                  debugPrint('A6 personal entry $foregroundEntries: frame ${firstFrameMs}ms, detail ${detailMs}ms');
                } finally {
                  await widget.pumpWidget(const SizedBox.shrink());
                  personalGate.dispose();
                  // Dashboard startup owns a real summary read in this test isolate.
                  await personalProvider.fetchSummary();
                  await LocalDbService.closeDb();
                  personalProvider.dispose();
                  foregroundStorage = null;
                }
              }

              Future<({bool ran, int acks})> sendFromNewWorker({required bool cold}) async {
                final beforeDetach = await host.command({'op': 'snapshot'});
                await LocalDbService.closeDb();
                await CommunityStore.closeForTest(path);
                if (cold) {
                  await restart();
                } else {
                  expect((await host.command({'op': 'detach'}))['sessionDetached'], isTrue);
                }
                final background = await host.command({
                  'op': 'new_session', 'kind': 'worker', 'task': communityRecoveryTaskName,
                });
                expect(background['hostPid'] == beforeDetach['hostPid'], !cold);
                await host.command({'op': 'worker.ready'});
                await host.command({'op': 'storage_attach'});
                await startupF6();
                final workerSession = (background['currentSession'] as Map)['sessionId'];
                String? frontSession;
                Future<void>? foregroundStartup;
                Stopwatch? foregroundElapsed;
                Map<String, Object?>? foregroundFenceRequest;
                final workerDrained = Completer<void>();
                if (cold) {
                  expect(await host.command({'op': 'transfer_admit_worker'}), {'admitted': true});
                }
                store = await CommunityStore.open(path: path, scopeRoot: scope);
                freshEngine();
                OwnershipBroker.resetEngineForTest();
                AuthCommitFenceBindings.businessUnits = null;
                AuthCommitFenceBindings.sessionTransitions = null;
                AuthControlSharing.unbind();
                AuthControlWiring.invoker = host.invoke;
                observation = null;
                var acks = 0;
                final personalZone = Zone.current;
                final firstReopen = cold && foregroundEntries == 0;
                Future<void> beginForeground() async {
                  foregroundElapsed = Stopwatch()..start();
                  expect(frontSession, isNull);
                  final front = await host.command({'op': 'new_session', 'kind': 'engine'});
                  expect(front['hostPid'], background['hostPid']);
                  frontSession = (front['currentSession'] as Map)['sessionId'] as String;
                  await host.command({'op': 'storage_attach'});
                  await host.command({'op': 'use_session', 'sessionId': workerSession});
                  final testedFence = Completer<void>();
                  foregroundFence = (call) async {
                    try {
                      if (call.method == 'transferFenceCommunity') {
                        final reply = await host.command({
                          'op': 'storage_call', 'sessionId': frontSession,
                          'method': call.method, 'args': <String, Object?>{},
                        });
                        final value = reply.containsKey('value') ? reply['value'] : reply;
                        if (!workerDrained.isCompleted) expect(value, contains('ticket'));
                        return value;
                      }
                      final sent = await host.command({
                        'op': 'storage_async_send', 'sessionId': frontSession,
                        'method': call.method, 'args': call.arguments,
                      });
                      final request = {'sessionId': frontSession, 'id': sent['id']};
                      foregroundFenceRequest = request;
                      final beforeDrain = await host.command({
                        'op': 'storage_async_result', ...request,
                      });
                            expect(beforeDrain, {'pending': true}, reason: 'the cold worker still owns its input admission');
                      expect(await host.command({
                        'op': 'storage_call',
                        'method': 'transferCommunityOpenAllowed',
                        'args': <String, Object?>{},
                      }), {'value': true});
                      testedFence.complete();
                      await workerDrained.future;
                      final reply = await host.command({'op': 'storage_async_await', ...request});
                      expect(reply, {'value': 'ready'});
                      return reply['value'];
                    } catch (error, stack) {
                      if (!testedFence.isCompleted) testedFence.completeError(error, stack);
                      rethrow;
                    }
                  };
                  foregroundStartup = startupF6();
                  unawaited(foregroundStartup!.then<void>((_) {}, onError: (Object _) {}));
                  await testedFence.future;
                }

                final ran = await runCommunityUploadTask(
                  communityRecoveryTaskName,
                  openStore: () async => store,
                  verifyGate: verify,
                  recoveryCheck: (_, {now}) async => acks == 0,
                  protectedUpload: (_, sharing) async {
                    if (firstReopen) {
                      await beginForeground();
                      await personalZone.run(() => usePersonalApp(frontSession!, foregroundElapsed!));
                    }
                    await d422.uploadRetainedSource(
                      store, reopened, initialOwnership: true, workerSharing: sharing,
                      beforeSubmit: cold && !firstReopen ? beginForeground : null,
                    );
                    acks++;
                    return const UploadRunResult(
                      runId: '', result: 'sent', runIdKeyed: false,
                    );
                  },
                );
                expect(observation?.httpStatus, 200);
                expect(AuthCommitFenceBindings.businessUnits, isNull);
                expect(await store.meta('access_explicit_denial_v1'), isNull);
                expect(await store.meta('access_denial_revision_v1'), revision);
                expect(await hasReconfirmedAccess(store, approval.record), isTrue);
                if (cold) {
                  if (!firstReopen) {
                    await personalZone.run(() => usePersonalApp(frontSession!, foregroundElapsed!));
                  }
                  if (firstReopen) {
                    // Keep the original DB/worker admission open for the long UI test.
                    // The real HTTP request and ACK keep their normal time budgets.
                    final elapsed = foregroundElapsed!;
                    final remaining = const Duration(seconds: 31) - elapsed.elapsed;
                    if (remaining > Duration.zero) await Future<void>.delayed(remaining);
                    expect(await host.command({
                      'op': 'storage_async_result', ...foregroundFenceRequest!,
                    }), {'pending': true});
                    expect(elapsed.elapsed, greaterThan(const Duration(seconds: 30)));
                    debugPrint('A6 worker admission still held after ${elapsed.elapsedMilliseconds}ms');
                  }
                  await LocalDbService.closeDb();
                  await CommunityStore.closeForTest(path);
                  await host.command({'op': 'storage_detach'});
                  expect((await host.command({'op': 'detach'}))['sessionDetached'], isTrue);
                  expect(await host.command({'op': 'transfer_worker_drained'}), {'drained': true});
                  await host.command({'op': 'use_session', 'sessionId': frontSession});
                  workerDrained.complete();
                  await foregroundStartup;
                  foregroundFence = null;
                  store = await CommunityStore.open(path: path, scopeRoot: scope);
                }
                return (ran: ran, acks: acks);
              }

              await d422.seedPersonalSource(store, newReport: 'SPP-2611-0000008');
              expect(await sendFromNewWorker(cold: false), (ran: true, acks: 1));

              await d422.seedPersonalSource(store, newReport: 'SPP-2611-0000009');
              // The synthetic account is also signed into the personal portal.
              await prefs.setString(AppPrefsKeys.officialSessionEpoch, 'fixture-epoch');
              await d422.storage.write(
                key: StandaloneAuthService.sessionStorageKey,
                value: const OfficialSession(
                  username: D422HostFixture.user, token: 'fixture',
                  cookies: {'JSESSIONID': 'fixture'}, epoch: 'fixture-epoch',
                ).encode(),
              );
              expect(await StandaloneAuthService.storedSession(), isNotNull);
              await LocalDbService.requireAccountChangeComplete();
              final personalReportDb = await LocalDbService.db;
              await personalReportDb.insert('reports', {
                'ID': 'SPP-2611-0000020',
                'category': 'traffic',
                '신고번호': 'SPP-2611-0000020',
                '신고명': '개인 시작 시험',
              });
              await LocalDbService.closeDb();
              expect(await sendFromNewWorker(cold: true), (ran: true, acks: 1));
              await d422.seedPersonalSource(store, newReport: 'SPP-2611-0000011');
              expect(await sendFromNewWorker(cold: true), (ran: true, acks: 1));
              expect(foregroundEntries, 2);

              final activeBeforeReopen = await store.activeContext();
              expect(activeBeforeReopen, isNotNull);
              freshEngine();
              await CommunityStore.closeForTest(path);
              expect(await host.command({'op': 'transfer_touch_community_during_copy'}), {'armed': true});
              MainProcessTransferEvidence.resetForTest();
              var openAttempts = 0;
              Future<CommunityStore> openStore() async {
                openAttempts++;
                return store = await CommunityStore.open(path: path, scopeRoot: scope);
              }
              OwnershipBroker.resetEngineForTest();
              CommunityAssembly.resetForTest();
              addTearDown(CommunityAssembly.resetForTest);
              AuthControlWiring.invoker = host.invoke;
              restored = CommunityAuthService(
                config: d422.config, client: d422.client, storage: d422.storage,
              );
              CommunityAuthService.instance = restored;
              var startupChecks = 0;
              var startedWork = 0;
              final newFront = makeGate(
                auth: restored,
                withStore: false,
                sharingStartup: SharingStartupPhase.preparing,
                statusClock: () => a6Now,
              );
              addTearDown(newFront.dispose);
              expect(newFront.hasStore, isFalse);
              expect(SharingScope.service, isNull);
              final began = Completer<void>();
              final restoreRead = Completer<void>();
              d422.storage.beforeSessionRead = () async {
                if (began.isCompleted) return;
                began.complete();
                await restoreRead.future;
              };
              final assembling = CommunityAssembly.startForeground(
                gate: newFront,
                startSharingWork: () async { startedWork++; },
                open: openStore,
                runTransfer: (_) async {
                  startupChecks++;
                  final outcome = await readStartupF6();
                  if (startupChecks == 1) {
                    expect(outcome.failure, isA<PlatformException>()
                      .having((error) => error.code, 'code', 'RECOVERY_SOURCE')
                      .having((error) => error.details, 'details', 'changedFamily'));
                    expect(openAttempts, 0);
                  }
                  return outcome;
                },
              );
              await Future.any<void>([
                began.future,
                assembling.then<void>((_) {
                  expect(began.isCompleted, isTrue,
                    reason: 'the first gate check must reach authentication recovery');
                }),
              ]);
              try {
                expect(MainProcessTransferEvidence.outcome?.decision, isA<NotTransferred>());
                expect((await newFront.refreshNow()).state, 'verification_required');
                expect((await newFront.requireFreshSharing()).canEnter, isFalse);
                expect(await store.context(), activeBeforeReopen);
                expect(await store.meta('access_explicit_denial_v1'), isNull);
                expect(await store.meta('access_denial_revision_v1'), revision);
              } finally {
                d422.storage.beforeSessionRead = null;
                restoreRead.complete();
                await assembling;
              }
              expect(restored.verifiedGateSession?.phase, CommunityAccountPhase.connected);
              expect(AuthCommitFenceBindings.businessUnits, isNotNull);
              expect(newFront.isChecked, isTrue);
              expect(startedWork, 1);
              expect(startupChecks, 2);
              expect(openAttempts, 1);
              final freshAfterStartup = await newFront.requireFreshSharing();
              final retainedAccess = await hasReconfirmedAccess(
                store, approval.record, auth: restored,
              );
              expect(freshAfterStartup.canEnter, isTrue,
                reason: 'Startup sharing ${freshAfterStartup.state} ${freshAfterStartup.reasons}; '
                    'gate ${newFront.state.state}, retained access $retainedAccess, '
                    'active context ${await store.activeContext() != null}, '
                    'query ${await newFront.mayQuerySharingResult()}');
              expect(await confirmationFlow.candidate(), isNull);
              await d422.seedPersonalSource(store, newReport: 'SPP-2611-0000010');
              await d422.uploadRetainedSource(
                store, newFront, initialOwnership: true,
              );
              expect(await store.db.query('v3_source_queue', where: "delivery='pending'"), isEmpty);
              expect(await store.meta('access_explicit_denial_v1'), isNull);
              expect(await store.meta('access_denial_revision_v1'), revision);
              expect(await store.meta(reconfirmationKey), approval.record.encoded);
              expect(await store.meta(reconfirmationFenceKey), rawFence);
              expect(await store.meta(D422HostFixture.receiptKey), rawReceipt);
              expect(await pin.readAsBytes(), original);
            } finally {
              d422.serverClock = null;
            }
            final endOwnershipKey = ownershipUploadKey(
              (await store.meta('db_incarnation'))!,
              D422HostFixture.owner,
            );
            final endSnapshotAtMs = (jsonDecode(
              (await store.meta('$endOwnershipKey:snapshot_meta'))!,
            ) as Map)['at_ms'] as int;
            var boundaryNow = DateTime.fromMillisecondsSinceEpoch(endSnapshotAtMs)
                .add(const Duration(minutes: 5));
            final boundaryGate = makeGate(
              auth: restored,
              statusClock: () => boundaryNow,
            );
            addTearDown(boundaryGate.dispose);
            d422.ownershipStatusRoute = (_) async => http.Response(
              jsonEncode(ownwire.page(rev: '0', account: ownwire.allowedCtl('0'))),
              200,
            );
            try {
              final dueRequests = d422.requests.length;
              expect((await boundaryGate.refreshNow()).canEnter, isTrue);
              expect(
                d422.requests
                    .skip(dueRequests)
                    .where((p) => p == '/functions/v1/community-ingest-v3/ownership-status'),
                hasLength(1),
              );
              boundaryNow = boundaryNow.add(
                communityGateFreshMaxAge + const Duration(seconds: 1),
              );
              final freshAfterRefresh = d422.requests.length;
              expect((await boundaryGate.refreshNow()).canEnter, isTrue);
              expect(
                d422.requests
                    .skip(freshAfterRefresh)
                    .where((p) => p == '/functions/v1/community-ingest-v3/ownership-status'),
                isEmpty,
              );
            } finally {
              d422.ownershipStatusRoute = null;
            }
            return;
          }
          if (after271) {
            final access = AccessEvidence(store, prefs);
            final same = (await AccessBinding.current(
              store, prefs, auth: d422.auth, namespace: d422.namespace,
              dbOwner: () => owner.readReconfirmationMember(personalPath),
            ))!;
            expect(await access.confirm(
              same, await access.begin(), DateTime.now(), current: () async => true,
              uploadVerified: false,
            ), isTrue);
            final stale = (await confirmationFlow.candidate())!;
            d422.onStatus = () => access.reject('kakao_required');
            try {
              expect((await accept(stale)).outcome, isNot(ReconfirmationOutcome.saved));
            } finally {
              d422.onStatus = null;
            }
            expect(await store.meta('access_explicit_denial_v1'), 'kakao_required');
            expect(await store.meta(reapprovalProgressKey), isNull);
            expect(await hasReconfirmedAccess(store, approval.record), isFalse);
            expect(await store.meta('access_denial_revision_v1'),
                '${int.parse(revision) + 1}');
          }
          return;
        }
        if (reportedS20) {
          final previousPaths = PathProviderPlatform.instance;
          PathProviderPlatform.instance = _D422FixturePaths(base);
          addTearDown(() => PathProviderPlatform.instance = previousPaths);
          final active = (await store.activeContext())!;
          final receipt = jsonDecode(rawReceipt!) as Map;
          final effect = (receipt['effects'] as List).single as Map;
          final originalVerifiedAt = effect['after']['verified_at'];
          expect(active['verified_at'], isNot(originalVerifiedAt));
          final prefs = await SharedPreferences.getInstance();
          final requests = List<String>.of(d422.requests);
          controller.stop();
          await AccessEvidence(store, prefs).reject('kakao_required');
          final inactive = {
            ...active,
            'state': 'inactive',
            'inactive_reason': 'gate:kakao_required',
          };
          expect(await store.context(), inactive);
          expect(await store.meta('access_denial_revision_v1'), '11');
          expect(prefs.getString(accessRevisionKey), '11');
          expect(await hasReconfirmedAccess(store, approval.record), isFalse);

          await CommunityStore.closeForTest(path);
          await restart();
          await host.command({'op': 'storage_attach'});
          await startupF6();
          store = await CommunityStore.open(path: path, scopeRoot: scope);
          AuthCommitFenceBindings.sessionTransitions = null;
          AuthCommitFenceBindings.businessUnits = null;
          AuthControlWiring.invoker = host.invoke;
          await d422.auth.recheckPreparation();
          final restartedGate = makeGate();
          addTearDown(restartedGate.dispose);
          CommunityWiring.gate = restartedGate;
          expect((await client.status()).data['boundDbUuid'], activatedDb);
          expect(await store.context(), inactive);
          final restarted = await ReconfirmationExecution.open(
            shared: path,
            record: approval.record,
            scopeRoot: scope,
          );
          late final StackTrace refusalSite;
          try {
            await restarted.validate(allowActive: true, requireFresh: false);
            fail('A newer denial unexpectedly passed');
          } on ReconfirmationLocalRejected catch (error, stack) {
            refusalSite = stack;
            expect(
              error.reason,
              ReconfirmationLocalFailure.evidence,
              reason: '$stack',
            );
          }
          final report = <String>[];
          final originalSink = RuntimeDiagnostics.sink;
          try {
            RuntimeDiagnostics.sink = report.add;
            expect(
              (await restartedGate.continuePendingReconfirmation())?.outcome,
              ReconfirmationOutcome.evidence,
            );
          } finally {
            RuntimeDiagnostics.sink = originalSink;
          }
          final codes = [
            for (final line in report)
              jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1)) as Map,
          ];
          expect(
            codes
                .where((row) => row['event'] == 'reconfirmation')
                .map((row) => (row['code'], row['phase'])),
            [('evidence_context', 'continuePreparation')],
            reason: '$refusalSite',
          );

          // Even with the former timestamp, the new denial revisions still
          // prevent the sealed approval from reaching the server.
          await store.db.update('context', {'verified_at': originalVerifiedAt});
          await expectLater(
            restarted.validate(allowActive: true, requireFresh: false),
            throwsA(
              isA<AuthFenceWait>().having(
                (error) => error.code, 'code', 'reconfirmation_changed',
              ),
            ),
          );
          expect(d422.requests, requests);
          expect(await store.meta(reconfirmationKey), approval.record.encoded);
          expect(await store.meta('access_explicit_denial_v1'), 'kakao_required');
          expect(await store.activeContext(), isNull);

          await store.db.update('context', {'verified_at': inactive['verified_at']});
          Future<CommunityGate> restartApprovedStore() async {
            await CommunityStore.closeForTest(path);
            await restart();
            await host.command({'op': 'storage_attach'});
            await startupF6();
            store = await CommunityStore.open(path: path, scopeRoot: scope);
            AuthCommitFenceBindings.sessionTransitions = null;
            AuthCommitFenceBindings.businessUnits = null;
            AuthControlWiring.invoker = host.invoke;
            await d422.auth.recheckPreparation();
            final reopened = makeGate();
            addTearDown(reopened.dispose);
            CommunityWiring.gate = reopened;
            return reopened;
          }

          Future<ReconfirmationResult> reapprove(ReconfirmationCandidate candidate,
              {bool Function()? viewCurrent}) => confirmationFlow.confirm(
            candidate, current: viewCurrent ?? () => true,
            chooseMethod: (_) async => fail('the current Kakao session must be preserved'),
          );
          final oldProof = prefs.getString(processingIdentityKey);
          final contextKey = (await store.context())!;
          final noRequests = d422.requests.length;
          await store.db.update('context', {'verified_at': '2026-11-30T10:00:00.000Z'});
          expect(await confirmationFlow.candidate(), isNull);
          await store.db.update('context', contextKey);
          await prefs.setString(accessRevisionKey, '12');
          expect(await confirmationFlow.candidate(), isNull);
          await prefs.setString(accessRevisionKey, '11');
          for (final (key, changed) in [
            ('revoke_pending', '{}'),
            ('deletion_pending:fixture', '{}'),
            (reapprovalProgressKey, '{"v":1}'),
            (reconfirmationKey, '{'),
            (reconfirmationFenceKey, ' $rawFence'),
            (D422HostFixture.receiptKey, ' $rawReceipt'),
            ('sharing_capture_origin_v1', '{"revocation_revision":1}'),
            ('access_explicit_denial_v1', 'writer_superseded'),
          ]) {
            final saved = await store.meta(key);
            await store.setMeta(key, changed);
            expect(await confirmationFlow.candidate(), isNull, reason: key);
            if (saved == null) {
              await store.db.delete('meta', where: 'key=?', whereArgs: [key]);
            } else {
              await store.setMeta(key, saved);
            }
          }
          final multiple = jsonDecode(rawFence!) as Map;
          (multiple['remote_scopes'] as List).add(
            (multiple['remote_scopes'] as List).single,
          );
          await store.setMeta(reconfirmationFenceKey, jsonEncode(multiple));
          expect(await confirmationFlow.candidate(), isNull);
          await store.setMeta(reconfirmationFenceKey, rawFence);
          await LocalDbService.setMeta(LocalDbService.officialChangePendingKey, 'pending');
          expect(await confirmationFlow.candidate(), isNull);
          await (await LocalDbService.db).delete('sync_meta', where: 'key=?',
              whereArgs: [LocalDbService.officialChangePendingKey]);
          await LocalDbService.closeDb();
          final originalSession = (await d422.storage.read(key: CommunityAuthService.sessionKey))!;
          final decodedSession = jsonDecode(originalSession) as Map;
          final token = (decodedSession['access_token'] as String).split('.');
          final claims = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(token[1])))) as Map;
          claims['session_id'] = _d;
          token[1] = base64Url.encode(utf8.encode(jsonEncode(claims)));
          await d422.storage.write(key: CommunityAuthService.sessionKey,
              value: jsonEncode({...decodedSession, 'access_token': token.join('.')}));
          expect(await confirmationFlow.candidate(), isNull);
          await d422.storage.write(key: CommunityAuthService.sessionKey, value: originalSession);
          final candidate = await confirmationFlow.candidate();
          expect(candidate?.isPostBindReapproval, isTrue);
          expect((await reapprove(candidate!, viewCurrent: () => false)).outcome,
              ReconfirmationOutcome.changed);
          expect(d422.requests, hasLength(noRequests));
          expect(prefs.getString(processingIdentityKey), oldProof);
          for (final (enable, disable, outcome) in [
            (() => d422.statusForbidden = true, () => d422.statusForbidden = false, ReconfirmationOutcome.account),
            (() => d422.currentSessionBound = false, () => d422.currentSessionBound = true, ReconfirmationOutcome.device),
            (() => d422.otherDevice = true, () => d422.otherDevice = false, ReconfirmationOutcome.device),
            (() => d422.consentRevoked = true, () => d422.consentRevoked = false, ReconfirmationOutcome.consent),
            (() => d422.ownershipBlocked = true, () => d422.ownershipBlocked = false, ReconfirmationOutcome.wait),
          ]) {
            enable();
            try {
              final rejected = await reapprove(candidate);
              expect(rejected.outcome, outcome, reason: rejected.code);
              expect(await store.meta(reapprovalProgressKey), isNull);
              expect(await hasReconfirmedAccess(store, approval.record), isFalse);
              expect(prefs.getString(processingIdentityKey), oldProof);
            } finally {
              disable();
            }
          }

          var viewOpen = true;
          d422.onStatus = () async => viewOpen = false;
          final cancelled = await reapprove(candidate, viewCurrent: () => viewOpen);
          d422.onStatus = null;
          expect(cancelled.outcome, isNot(ReconfirmationOutcome.saved));
          expect(await store.meta(reapprovalProgressKey), isNull);
          expect(prefs.getString(processingIdentityKey), oldProof);

          var gateAfterHttp = restartedGate;
          var candidateAfterHttp = candidate;
          if (!promotedCaptureOrigin) {
            gateAfterHttp = await restartApprovedStore();
            expect(await store.context(), contextKey);
            expect(await store.meta('access_denial_revision_v1'), '11');
            final beforeStartup = d422.requests.length;
            expect((await gateAfterHttp.continuePendingReconfirmation())?.outcome,
                ReconfirmationOutcome.evidence);
            expect(d422.requests, hasLength(beforeStartup));
            expect(await hasReconfirmedAccess(store, approval.record), isFalse);
            final found = await confirmationFlow.candidate();
            expect(found?.isPostBindReapproval, isTrue);
            candidateAfterHttp = found!;
          }
          final prefsStore = SharedPreferencesStorePlatform.instance;
          final cut = _CutReapprovalPrefs(await prefsStore.getAll(),
              afterWrite: promotedCaptureOrigin);
          SharedPreferencesStorePlatform.instance = cut;
          addTearDown(() => SharedPreferencesStorePlatform.instance = prefsStore);
          final interrupted = await reapprove(candidateAfterHttp);
          expect(interrupted.outcome, ReconfirmationOutcome.wait, reason: interrupted.code);
          expect(cut.armed, isFalse);
          expect(await store.activeContext(), isNotNull);
          expect(await store.meta(reapprovalProgressKey), isNotNull);
          expect(await store.meta('access_explicit_denial_v1'), 'kakao_required');
          expect(await hasReconfirmedAccess(store, approval.record), isFalse);
          final storedProof = AccessEvidence.decode(prefs.getString(processingIdentityKey))!;
          expect(storedProof['reconfirmation_denial'], promotedCaptureOrigin ? '11' : '10');
          final stalled = d422.requests.length;
          expect((await gateAfterHttp.continuePendingReconfirmation())?.outcome,
              ReconfirmationOutcome.evidence);
          expect(d422.requests, hasLength(stalled));

          final recoveryGate = await restartApprovedStore();
          expect(await hasReconfirmedAccess(store, approval.record), isFalse);

          final creationBefore = await slotFile.readAsBytes();
          final originBefore = await store.meta('sharing_capture_origin_v1');
          final revisions = promotedCaptureOrigin ? ['11', '12'] : ['11', '13'];
          for (final (index, revision) in revisions.indexed) {
            final candidate = await confirmationFlow.candidate();
            expect(candidate?.isPostBindReapproval, isTrue, reason: 'denial $revision');
            final before = d422.requests.length;
            final personalBefore = await DatabaseFiles.hash(File(personalPath));
            final reachedStatus = Completer<void>();
            final releaseStatus = Completer<void>();
            d422.onStatus = () async {
              reachedStatus.complete();
              await releaseStatus.future;
            };
            final first = reapprove(candidate!);
            try {
              await Future.any([reachedStatus.future, first]);
              expect(reachedStatus.isCompleted, isTrue);
              expect((await reapprove(candidate)).outcome, ReconfirmationOutcome.wait);
            } finally {
              releaseStatus.complete();
              d422.onStatus = null;
            }
            final result = await first;
            expect(await DatabaseFiles.hash(File(personalPath)), personalBefore);
            expect(result.outcome, ReconfirmationOutcome.saved, reason: result.code);
            expect(await hasReconfirmedAccess(store, approval.record), isTrue);
            final access = AccessEvidence.decode(prefs.getString(processingIdentityKey))!;
            expect(access['reconfirmation_id'], approval.record.confirmationId);
            expect(access['reconfirmation_denial'], revision);
            expect(access['access_revision'], revision);
            expect(await store.meta(reapprovalProgressKey), isNull);
            expect(await store.meta(reconfirmationKey), approval.record.encoded);
            expect(await store.meta(reconfirmationFenceKey), rawFence);
            expect(await store.meta(D422HostFixture.receiptKey), rawReceipt);
            expect(await store.meta('sharing_capture_origin_v1'), originBefore);
            final live = (await store.activeContext())!;
            expect(live['connection_id'], inactive['connection_id']);
            expect(live['writer_epoch'], inactive['writer_epoch']);
            expect(d422.requests.skip(before), ['/auth/v1/user', '/functions/v1/community-account/status']);
            await d422.seedPersonalSource(
              store, newReport: 'SPP-2611-000000${index + 2}',
            );
            await d422.uploadRetainedSource(store, recoveryGate, initialOwnership: true);
            if (index == 1) {
              final scope = ShareUploadScope(
                projectNamespace: d422.namespace,
                ownerId: D422HostFixture.owner,
                datasetKey: d422.dataset,
                localDatasetId: await store.localDatasetId(),
                consentGrantId: D422HostFixture.grant,
              );
              final jobs = ShareFullSyncJobs(
                db: store.db,
                write: store.transaction,
                verifyRecoveredStart: (scope, tx) =>
                    FirstShareConfirmation.mayCreateJob(store, tx, scope),
              );
              final savedStart = await FirstShareConfirmation.remember(
                store, scope, login: access['login'] as String, current: () => true,
                writer: (connection: live['connection_id'] as String,
                    epoch: live['writer_epoch'] as int),
              );
              expect((await jobs.request(
                scope, ShareUploadStartReason.recoverConfirmedStart,
              ))?['created_reason'], 'recoverConfirmedStart');
              await savedStart.forget(store);
              final claimed = (await jobs.claim(scope))!;
              await store.transaction(
                (tx) => jobs.checkedIn(tx, claimed, 'SPP-2611-0000003'),
              );
              expect((await jobs.read(scope))?['phase'], 'collecting');
              expect(await hasReconfirmedAccess(store, approval.record), isTrue);

              final cacheIssuedAt = DateTime.fromMillisecondsSinceEpoch(
                access['last_success_at'] as int, isUtc: true,
              );
              final expiredAt = cacheIssuedAt.add(
                communityGateCacheTtl + const Duration(seconds: 1),
              );
              expect(await isGateCacheFresh(prefs, cacheIssuedAt), isTrue);
              expect(await isGateCacheFresh(prefs, expiredAt), isFalse);
              final client = CommunityAccountClient(
                supabaseUrl: d422.config.supabaseUrl,
                publishableKey: d422.config.publishableKey,
                client: d422.client,
              );
              final priorCloud = CloudAvailability.shared;
              Future<HeadlessGate> probe() => refreshGateHeadless(
                store, sharing: AllowedSharing(), config: d422.config,
                client: client, prefs: prefs, now: () => expiredAt,
              );
              late final Map<String, Object?>? headlessProof;
              late final HeadlessGate repeated;
              try {
                d422.requireFreshStatusHeader = false;
                expect(await probe(), HeadlessGate.ok);
                d422.requireFreshStatusHeader = true;
                await prefs.reload();
                headlessProof = AccessEvidence.decode(
                  prefs.getString(processingIdentityKey),
                );
                repeated = await probe();
              } finally {
                d422.requireFreshStatusHeader = true;
                if (priorCloud == null) CloudAvailability.shared?.dispose();
                CloudAvailability.shared = priorCloud;
              }
              final continued = await recoveryGate.continuePendingReconfirmation();
              String? uploadError;
              if (repeated != HeadlessGate.ok) {
                final denied = SharingStatusService(
                  serverCheck: () async => sharingDecisionForBlockedGate(
                    repeated == HeadlessGate.blocked ? 'verification_required' : 'cloud_unavailable',
                  ),
                );
                uploadError = (await uploadFromBackground(
                  store, 'recovery', sharing: denied,
                )).errorCode;
              }
              expect(headlessProof?['upload_verified'], isTrue, reason:
                'fresh writer proof, next verdict ${repeated.name}, '
                'upload ${uploadError ?? "admitted"}, continuation ${continued?.code}');
              expect(headlessProof?['last_success_at'], expiredAt.millisecondsSinceEpoch);
              expect(headlessProof?['reconfirmation_id'], approval.record.confirmationId);
              expect(repeated, HeadlessGate.ok);
              expect(continued, isNull);
              expect(await hasReconfirmedAccess(store, approval.record), isTrue);
            }
            await AccessEvidence(store, prefs).reject('kakao_required');
            expect(await hasReconfirmedAccess(store, approval.record), isFalse);
            expect((await recoveryGate.continuePendingReconfirmation())?.outcome,
                ReconfirmationOutcome.evidence);
            if (!promotedCaptureOrigin && index == 0) {
              final fromNewDenial = await confirmationFlow.candidate();
              expect(fromNewDenial?.isPostBindReapproval, isTrue);
              cut.armed = true;
              expect((await reapprove(fromNewDenial!)).outcome,
                  ReconfirmationOutcome.wait);
              expect(cut.armed, isFalse);
              expect(await store.meta(reapprovalProgressKey), isNotNull);
              await AccessEvidence(store, prefs).reject('kakao_required');
              expect(await store.meta('access_denial_revision_v1'), '13');
              expect(await hasReconfirmedAccess(store, approval.record), isFalse);
            }
          }
          final raced = await confirmationFlow.candidate();
          expect(raced?.isPostBindReapproval, isTrue);
          final beforeRace = prefs.getString(processingIdentityKey);
          d422.onStatus = () => AccessEvidence(store, prefs).reject('kakao_required');
          expect((await reapprove(raced!)).outcome, ReconfirmationOutcome.changed);
          d422.onStatus = null;
          expect(prefs.getString(processingIdentityKey), beforeRace);
          expect(await store.meta('access_explicit_denial_v1'), 'kakao_required');
          expect(await store.meta(reapprovalProgressKey), isNull);
          expect(await hasReconfirmedAccess(store, approval.record), isFalse);

          final closing = await confirmationFlow.candidate();
          expect(closing?.isPostBindReapproval, isTrue);
          var screenCurrent = true;
          cut.afterPublication = () => screenCurrent = false;
          final closed = await reapprove(closing!, viewCurrent: () => screenCurrent);
          cut.afterPublication = null;
          expect(closed.outcome, ReconfirmationOutcome.changed);
          expect(screenCurrent, isFalse);
          await prefs.reload();
          final published = AccessEvidence.decode(prefs.getString(processingIdentityKey));
          expect(published?['reconfirmation_denial'],
              await store.meta('access_denial_revision_v1'));
          expect(await store.meta('access_explicit_denial_v1'), 'kakao_required');
          expect(await store.meta(reapprovalProgressKey), isNotNull);
          expect(await hasReconfirmedAccess(store, approval.record), isFalse);
          expect(await pin.readAsBytes(), original);
          expect(await slotFile.readAsBytes(), creationBefore);
          final currentAuthority = await AuthCommitFence(store: store,
              dbUuid: activatedDb).readAuthority();
          expect(currentAuthority?.row, authority?.row);
        }
        return;
      }
      if (held) {
        final observed = await client.transport.observeRecovery();
        expect(observed.phase.name, 'awaitingSource');
        expect(
          observed.nativeIntake!.reads['activationTrace']!.name,
          'malformed',
        );
        await expectLater(
          client.status(),
          throwsA(
            isA<ControlError>().having(
              (error) => error.code,
              'code',
              'BootstrapRequired',
            ),
          ),
        );
        Future<void> approve() => approveHeldLegacyStore(
          transport: client.transport,
          logicalStore: path,
          scopeRoot: scope,
          identity: identity,
          native: native(),
          owner: owner,
          transfer: transfer,
          recorder: recorder,
          newId: controlV2NewNonce,
        );
        if (notice == null) {
          await approve();
        } else {
          await expectLater(approve(), throwsA(isA<StateError>()));
          expect(loseNotice, isNull);
          DatabaseStorage.debugNativeBridge = false;
          await CommunityStore.closeForTest(path);
          await restart();
          await host.command({'op': 'storage_attach'});
          DatabaseStorage.debugNativeBridge = true;
          await startupF6();
          store = await CommunityStore.open(path: path, scopeRoot: scope);
          if (notice == _NoticeCut.sourceVerified) {
            final resumed = await client.transport.observeRecovery();
            expect(resumed.phase.name, 'awaitingPending');
            expect(resumed.recoveryId, observed.recoveryId);
            expect(resumed.candidateEpoch, observed.candidateEpoch);
            await approve();
          }
        }
      }
      Future<ControlBootstrapResult> bootstrap() async {
        final status = await client.status();
        return AuthControlBootstrap(
          client: client,
          newId: controlV2NewNonce,
          firstBind: _GuardedBind(owner, identity, scope, path, host, !fresh, (
            phase,
          ) {
            if (phase == activationOnce) {
              activationOnce = null;
              host.process.kill(ProcessSignal.sigkill);
              throw StateError('host killed during alias activation');
            }
          }),
          bootstrapDb: () async {
            await adoptUnrecordedStore(
              nativeStatus: status.data,
              logicalStore: path,
              identity: identity,
              native: native(),
              owner: owner,
              transfer: transfer,
              recorder: recorder,
            );
            return AuthControlWiring.ensureDbIncarnation(store);
          },
        ).run(endCapabilityOnFailure: true);
      }

      final transition = File('$noBackup/native_d370_alias_transition_v1.json');
      String? sealedOperation;
      if (loseSeal || cut != null || activation != null) {
        if (loseSeal) {
          expect((await bootstrap()).status, isNot(ControlBootstrapStatus.ran));
          expect(await slotFile.exists(), isFalse);
        } else {
          try {
            expect(
              (await bootstrap()).status,
              isNot(ControlBootstrapStatus.ran),
            );
          } on Exception {
            // The socket may already have closed before cleanup can return.
          }
          expect(cutOnce, isNull);
          expect(activationOnce, isNull);
        }
        sealedOperation =
            (jsonDecode(await transition.readAsString()) as Map)['operationId']
                as String;
        DatabaseStorage.debugNativeBridge = false;
        await CommunityStore.closeForTest(path);
        if (tamper != null) {
          switch (tamper) {
            case _RecheckTamper.personalFile:
              await _replace(personalPath);
            case _RecheckTamper.sharedFile:
              await _replace(path);
            case _RecheckTamper.otherOwner:
              final db = await databaseFactoryFfi.openDatabase(personalPath);
              await db.update('sync_meta', {'value': '65432'});
              await db.close();
            case _RecheckTamper.revocation:
              final db = await databaseFactoryFfi.openDatabase(path);
              await db.insert('meta', {
                'key': 'revoke_pending',
                'value': '{"fixture":true}',
              });
              await db.close();
            case _RecheckTamper.installation:
              await File(
                '$noBackup/community_install.id',
              ).writeAsString(controlV2NewNonce());
            case _RecheckTamper.corruptWorkLogs:
              await File(
                '$noBackup/work_logs/state.json',
              ).writeAsString('invalid fixture bytes');
            case _RecheckTamper.reset:
              final db = await databaseFactoryFfi.openDatabase(
                '$noBackup/campaign_control_v1.db',
              );
              final row = await db.query('control', where: "id='1'");
              final value = jsonDecode(row.single['body'] as String) as Map;
              value['resetState'] = 'InProgress';
              value['resetTargetUuid'] = controlV2NewNonce();
              await db.update('control', {
                'body': jsonEncode(value),
              }, where: "id='1'");
              await db.close();
          }
        }
        await restart();
        await host.command({'op': 'storage_attach'});
        DatabaseStorage.debugNativeBridge = true;
        await startupF6();
        store = await CommunityStore.open(path: path, scopeRoot: scope);
      }
      if (tamper != null) {
        try {
          expect((await bootstrap()).status, isNot(ControlBootstrapStatus.ran));
        } on ControlError {
          // A reset or invalid original can refuse before the store callback.
        }
        expect(await slotFile.exists(), isFalse);
        expect(
          (jsonDecode(await transition.readAsString()) as Map)['operationId'],
          sealedOperation,
        );
        expect(await pin.readAsBytes(), original);
        return;
      }
      final personalBeforeAdoption = fresh ? await LocalDbService.db : null;
      final result = await bootstrap();
      expect(result.status, ControlBootstrapStatus.ran, reason: result.reason);
      if (fresh) {
        expect(personalBeforeAdoption!.isOpen, isFalse);
        expect(
          await (await LocalDbService.db).query(
            'sync_meta',
            where: 'key = ?',
            whereArgs: [LocalDbService.kakaoMemberMetaKey],
          ),
          isNotEmpty,
        );
        await LocalDbService.closeDb();
        original = await pin.readAsBytes();
        final metadata = jsonDecode(utf8.decode(original)) as Map;
        expect(metadata['format'], 2);
        expect(
          (metadata['producerEvidence'] as Map)['native.shared_worklogs'],
          'present',
        );
        expect(await transition.exists(), isFalse);
      }
      final slot = CreationScopeRecord.decode(await slotFile.readAsString())!;
      expect(slot['phase'], 'ACTIVATED');
      expect(slot['dbUuid'], _d);
      final envelope = jsonDecode(slot['intakeEvidence'] as String) as Map;
      if (fresh) {
        expect(envelope['format'], 'legacy-adoption-intake-v2');
      } else {
        expect(
          decodeD370OwnerEnvelope(envelope)['operationId'],
          slot['creationOperationId'],
        );
      }
      if (sealedOperation != null) {
        expect(slot['creationOperationId'], sealedOperation);
      }
      expect(await pin.readAsBytes(), original);
      expect((await client.status()).data['boundDbUuid'], _d);
      await CommunityStore.closeForTest(path);
      await restart();
      expect((await client.status()).data['boundDbUuid'], _d);
      expect(await pin.readAsBytes(), original);
      expect(
        CreationScopeRecord.decode(
          await slotFile.readAsString(),
        )!['creationOperationId'],
        slot['creationOperationId'],
      );
    }

    final name = continueInPlace
        ? '$flow reaches Ready and uploads on the same store'
        : '$flow keeps the pin and D across a new process';
    final timeout = Timeout(Duration(minutes: screenOff || roundTrip ? 8 : reportedS20 ? 5 : 3));
    if (competingCreation) {
      test(
        'D422 S20 waits for a competing creation hold then reaches Ready and uploads',
        run,
        timeout: timeout,
      );
    } else if ((liveContext && !continueInPlace) ||
        flow == 'D422 K20 same account three observations') {
      Future<void> widgetFlow(WidgetTester tester) async {
        try {
          await tester.runAsync(() => run(tester));
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      }

      if (reportedS20 && !officialSave && !promotedCaptureOrigin && !maintenance && !retainedTakeover && !roundTrip && !preservedHeadless) {
        testWidgets(
          'D422 S20 live context keeps the pin and D across a new process',
          widgetFlow,
          timeout: timeout,
        );
      } else {
        testWidgets(name, widgetFlow, timeout: timeout);
      }
    } else if (flow == 'D422 actual change inquiry with original') {
      test(
        'D422 actual change inquiry with original keeps the pin and D across a new process',
        run, timeout: timeout,
      );
    } else {
      test(name, run, timeout: timeout);
    }
  }
}
