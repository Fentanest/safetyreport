// #175/#370 clock seam and diagnostic masking regressions.
//
// 1) The 60-second reconfirmation freshness decision must follow the injected
//    test clock, while production keeps the status reader's monotonic
//    Stopwatch. The test proves the boundary at 59s vs 61s and that
//    `validate()` refuses at 61s without touching native/files.
// 2) A real `AuthFenceWait` code must stay visible in diagnostics instead of
//    collapsing to `code: other`, with a sanitized `error_type`.
// 3) `_bindAdoptedLegacySession` must not turn a pre-`T_begin` fence wait into
//    a connected session when no authority row exists.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_execution.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_storage.dart';

const _binding = (
  owner: '550e8400-e29b-41d4-a716-446655440000',
  dataset: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  connection: '2ae9cc75-a4eb-41f1-a7ec-cc5ed80d88c8',
  grant: 'e6e2fbb3-04ae-49b3-8ab0-1be4b4738152',
  epoch: 316,
  sourceApp: 'safetyreport-mobile',
  sourceMode: 'standalone',
  policy: '2026-10-21.1',
  policyHash:
      'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
);

Map<String, Object?> _statusJson() => {
  'protocol': 1,
  'gate': <String, Object?>{
    'kakao': true,
    'consent': true,
    'can_enter': true,
  },
  'account': {
    'fingerprint': normalContributor(_binding.owner),
    'display_name': 'fixture',
    'hidden_reason': [],
    'recovery_required': false,
    'recovery_epoch': null,
    'consent_epoch': 1,
    'eligibility_revision': '0',
  },
  'contributor': {'status': 'active'},
  'policy': {
    'required_version': _binding.policy,
    'consent_text_sha256': _binding.policyHash,
  },
  'consent': {
    'state': 'active',
    'grant_id': _binding.grant,
    'policy_version': _binding.policy,
    'consent_text_sha256': _binding.policyHash,
  },
  'official_account': {'dataset_key': _binding.dataset},
  'connection': <String, Object?>{
    'status': 'active',
    'bound_to_current_session': true,
    'writer_epoch': _binding.epoch,
    'dataset_key': _binding.dataset,
    'source_app': _binding.sourceApp,
    'source_mode': _binding.sourceMode,
  },
  'server_time': '2026-11-27T00:52:17.450Z',
  'ingest': <String, Object?>{
    'contracts': [2, 3],
    'paused': false,
  },
  'account_upload': {
    'state': 'allowed',
    'reason': null,
    'inquiry_id': null,
    'revision': '0',
    'blocked_at': null,
  },
  'upload_allowed': {
    'can_issue_upload_session': {'allowed': true, 'code': 'allowed'},
    'can_upload_batch': {'allowed': false, 'code': 'upload_session_required'},
  },
};

ReconfirmationStatusReader _reader(DateTime Function()? now) =>
    ReconfirmationStatusReader(
      origin: 'https://fixture.example',
      publicKey: 'fixture-key',
      client: MockClient(
        (_) async => http.Response(jsonEncode(_statusJson()), 200),
      ),
      timeout: const Duration(seconds: 1),
      now: now,
    );

String _hash(String seed) => reconfirmationDigest('test_$seed', seed);

Map<String, Object?> _recordFields() {
  const confirmedAt = '2026-11-26T00:00:00.000Z';
  final fields = <String, Object?>{
    'v': 1,
    'purpose': reconfirmationKey,
    'confirmation_id': '11111111-1111-4111-8111-111111111111',
    'action': 'keep_current_connection',
    'confirmed_at': confirmedAt,
    'original': <String, Object?>{
      'change_id': '22222222-2222-4222-8222-222222222222',
      'operation_id': '33333333-3333-4333-8333-333333333333',
      'fence': _hash('fence'),
      'receipt_key': _hash('receipt_key'),
      'receipt': _hash('receipt'),
      'scope': _hash('scope'),
    },
    'subject': <String, Object?>{
      'installation': '550e8400-e29b-41d4-a716-446655440001',
      'native_pin': _hash('pin'),
      'files': _hash('files'),
      'personal': _hash('personal'),
      'login': _hash('login'),
      'target': _hash('target'),
      'dataset': _hash('dataset'),
      'local_dataset': '550e8400-e29b-41d4-a716-446655440002',
      'db_incarnation': '550e8400-e29b-41d4-a716-446655440003',
      'work_generation': '0',
      'source_generation': '0',
      'journal': _hash('journal'),
    },
    'baseline': <String, Object?>{
      'external': _hash('external'),
      'sql': _hash('sql'),
      'denial_reason': 'kakao_required',
    },
    'server': <String, Object?>{
      'origin': _hash('origin'),
      'connection': _hash('connection'),
      'permissions': _hash('permissions'),
      'session': _hash('login'),
      'server_time': '2026-11-26T00:01:00.000Z',
      'received_at': '2026-11-26T00:01:00.000Z',
    },
  };
  fields['seal'] = <String, Object?>{
    'v': 1,
    'digest': reconfirmationDigest('seal', fields),
    'mac': _hash('mac'),
  };
  return fields;
}

ReconfirmationRecord _record() =>
    ReconfirmationRecord.parse(jsonEncode(_recordFields()));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late List<String> lines;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('reconfirmation-clock-');
    lines = [];
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = lines.add;
    RecentFailureBuffer.resetForTest();
    CommunityAccountClient.versionForTest = '2.7.8';
  });

  tearDown(() async {
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = null;
    RecentFailureBuffer.resetForTest();
    CommunityAccountClient.versionForTest = null;
    await temp.delete(recursive: true);
  });

  Map<String, Object?> record(String line) =>
      (jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1)) as Map)
          .cast<String, Object?>();

  test('injected clock moves the 60s evidence boundary at 59s and 61s', () async {
    final t0 = DateTime.utc(2026, 12, 11, 12);
    var clock = t0;
    final status = await _reader(() => clock).read(
      bearer: 'fixture-bearer',
      binding: _binding,
      current: () async => true,
    );
    final proof = (
      status: status,
      expiresAt: t0.add(const Duration(minutes: 5)),
      sessionCurrent: () async => true,
    );

    expect(status.age, Duration.zero);
    clock = t0.add(const Duration(seconds: 59));
    expect(
      reconfirmationExecutionIsFresh(proof: proof, now: () => clock),
      isTrue,
      reason: '59s is still inside the 60s freshness window',
    );
    expect(status.age, const Duration(seconds: 59));

    clock = t0.add(const Duration(seconds: 61));
    expect(status.age, const Duration(seconds: 61));
    expect(
      reconfirmationExecutionIsFresh(proof: proof, now: () => clock),
      isFalse,
      reason: '61s must expire the evidence',
    );
    expect(
      reconfirmationEvidenceIsFresh(
        age: status.age,
        expiresAt: proof.expiresAt,
        now: clock,
      ),
      isFalse,
    );
  });

  test('production reader keeps monotonic age without an injected clock', () async {
    final status = await _reader(null).read(
      bearer: 'fixture-bearer',
      binding: _binding,
      current: () async => true,
    );
    // The server timestamp is 2026-11-27: a wall-clock age would be days, the
    // monotonic Stopwatch age is the few milliseconds this read took.
    expect(status.age.isNegative, isFalse);
    expect(status.age, lessThan(const Duration(seconds: 5)));
    expect(
      status.receivedAt.difference(DateTime.now().toUtc()).abs(),
      lessThan(const Duration(seconds: 5)),
    );
  });

  test('61s refuses validate() with reconfirmation_changed', () async {
    final t0 = DateTime.utc(2026, 12, 11, 12);
    var clock = t0;
    final shared = File('${temp.path}/community.db')..writeAsStringSync('');
    final personal = File('${temp.path}/personal.db')..writeAsStringSync('');
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
    });
    final execution = await ReconfirmationExecution.open(
      shared: shared.path,
      record: _record(),
      reader: OwnerLegacyIntakeReader(personalDbPath: personal.path),
      now: () => clock,
    );
    final status = await _reader(() => clock).read(
      bearer: 'fixture-bearer',
      binding: _binding,
      current: () async => true,
    );
    execution.proofForTest = (
      status: status,
      expiresAt: t0.add(const Duration(minutes: 5)),
      sessionCurrent: () async => true,
    );

    clock = t0.add(const Duration(seconds: 59));
    expect(execution.fresh, isTrue);

    clock = t0.add(const Duration(seconds: 61));
    expect(execution.fresh, isFalse);
    await expectLater(
      execution.validate(),
      throwsA(
        isA<AuthFenceWait>().having(
          (error) => error.code,
          'code',
          'reconfirmation_changed',
        ),
      ),
    );
  });

  test('a closed fence code is not masked as other in diagnostics', () {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authTransition,
      RuntimeDiagStage.error,
      code: 'reconfirmation_changed',
      error: const AuthFenceWait('reconfirmation_changed'),
    );
    final row = record(lines.single);
    expect(row['code'], 'reconfirmation_changed');
    expect(row['error_type'], 'AuthFenceWait');
    expect(row.containsKey('code_ref'), isFalse);

    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authTransition,
      RuntimeDiagStage.error,
      code: 'session_latch_busy',
      error: const AuthFenceWait('session_latch_busy'),
    );
    expect(record(lines.last)['code'], 'session_latch_busy');

    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authTransition,
      RuntimeDiagStage.error,
      code: '/data/user/0/secret-account',
      error: StateError('/data/user/0/secret-account'),
    );
    final unknown = record(lines.last);
    expect(unknown['code'], 'other');
    expect(unknown['error_type'], 'StateError');
    expect(
      unknown['code_ref'],
      matches(r'^h:[0-9a-f]{16}$'),
    );
    expect(lines.last, isNot(contains('secret-account')));
  });

  test('storage/timeout/io failures keep their own error class', () {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authTransition,
      RuntimeDiagStage.error,
      code: 'reconfirmation_changed',
      error: const DatabaseStorageBusy(),
    );
    expect(record(lines.last)['error'], 'sqlite_busy');

    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authTransition,
      RuntimeDiagStage.error,
      code: 'reconfirmation_changed',
      error: TimeoutException('synthetic'),
    );
    expect(record(lines.last)['error'], 'timeout');

    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authTransition,
      RuntimeDiagStage.error,
      code: 'reconfirmation_changed',
      error: const FileSystemException('synthetic'),
    );
    expect(record(lines.last)['error'], 'io');
  });

  test('a pre-begin fence wait without an authority row is rethrown', () {
    const wait = AuthFenceWait('reconfirmation_changed');
    expect(
      () => CommunityAuthService.rethrowUncommittedLegacyWait(
        wait,
        hasAuthority: false,
      ),
      throwsA(isA<AuthFenceWait>()),
    );
    // A committed row or no wait at all keeps the old "observe and return"
    // behaviour.
    expect(
      () => CommunityAuthService.rethrowUncommittedLegacyWait(
        wait,
        hasAuthority: true,
      ),
      returnsNormally,
    );
    expect(
      () => CommunityAuthService.rethrowUncommittedLegacyWait(
        null,
        hasAuthority: false,
      ),
      returnsNormally,
    );
  });
}
