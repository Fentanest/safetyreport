import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:community_attestation/community_attestation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:safetyreport/community/attestation/takeover_proof.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/capture/community_capture.dart'
    show sourceReportKeyPrefix;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/upload/community_ingest_client.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _origin = 'http://127.0.0.1:57721';
const _fixtureCloudProjectNumber = 1;

final class _FixtureAttestationProvider implements AttestationProvider {
  _FixtureAttestationProvider(this.publicKey);

  final Map<String, Object?> publicKey;

  @override
  Future<Map<String, Object?>> key() async => {'public_key_jwk': publicKey};

  @override
  Future<Uint8List> sign(Uint8List bytes) =>
      throw UnsupportedError('Case 61 takeover proof uses a nonce token');

  @override
  Future<String> token({
    required int cloudProjectNumber,
    required String requestHash,
  }) async {
    expect(cloudProjectNumber, _fixtureCloudProjectNumber);
    return 'case61-$requestHash';
  }
}

bool case61LocalStackAvailable({String? workdir}) {
  final dir =
      workdir ??
      Platform.environment['SR_CASE61_STACK'] ??
      '.agent-runs/case61-server';
  final config = File('$dir/supabase/config.toml');
  if (!config.existsSync()) return false;
  final contents = config.readAsStringSync();
  return contents.contains('project_id = "sr-case61-integ-local"') &&
      contents.contains('[api]\nenabled = true\nport = 57721');
}

/// Keep all requests on the disposable stack and record the actual register
/// request and response used by the product gate.
final class _LocalRequests extends http.BaseClient {
  _LocalRequests({this.issueFixtureProof});

  final Future<Object?> Function(Map<String, dynamic>)? issueFixtureProof;
  final _http = http.Client();
  final registrations = <Map<String, dynamic>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.origin != _origin) {
      throw StateError('case61_connection_outside_fixture');
    }
    if (request.url.path ==
            '/functions/v1/community-ingest-v3/attestation/session' &&
        issueFixtureProof != null) {
      // Replace the Google decode boundary for this disposable stack. The
      // nonce and takeover registration still traverse the real HTTP routes.
      final body = jsonDecode((request as http.Request).body)
          as Map<String, dynamic>;
      final proof = await issueFixtureProof!(body);
      return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(proof))),
        200,
        headers: {'content-type': 'application/json'},
        request: request,
      );
    }
    final response = await _http.send(request);
    if (!request.url.path.endsWith('/community-account/connections')) {
      return response;
    }
    final captured = await http.Response.fromStream(response);
    final registration = jsonDecode((request as http.Request).body) as Map;
    registrations.add({
      'takeover': registration['takeover'],
      'protocol': registration['protocol'],
      'proof_id': registration['proof_id'],
      'reply': jsonDecode(captured.body),
    });
    return http.StreamedResponse(
      Stream.value(captured.bodyBytes),
      captured.statusCode,
      headers: captured.headers,
      request: request,
    );
  }

  @override
  void close() => _http.close();
}

Future<Object?> _localFixture(
  Map<String, Object?> input, {
  String? stackDir,
}) async {
  final tool = await Process.start(
    'node',
    ['test/native/android_campaign_host/case61_local_stack.mjs'],
    environment: stackDir == null
        ? null
        : {'SR_CASE61_STACK': stackDir},
  );
  final stdout = tool.stdout.transform(utf8.decoder).join();
  final stderr = tool.stderr.transform(utf8.decoder).join();
  tool.stdin.writeln(jsonEncode(input));
  await tool.stdin.close();
  final code = await tool.exitCode;
  if (code != 0) {
    final error = await stderr;
    final safe = error
        .split('\n')
        .firstWhere(
          (line) =>
              line.startsWith('/functions/v1/') ||
              line.startsWith('/auth/v1/') ||
              line.startsWith('local fixture command failed') ||
              line.startsWith('upload scope refused: '),
          orElse: () => 'disposable Supabase fixture unavailable',
        );
    throw StateError('${input['op']}: $safe');
  }
  return jsonDecode(await stdout);
}

Future<String> deleteOnCase61Stack({String? stackDir}) async {
  final fixture = await _localFixture(
    {'op': 'prepare'},
    stackDir: stackDir,
  ) as Map;
  final token = (fixture['session'] as Map)['access_token'] as String;
  final formerOverrides = HttpOverrides.current;
  HttpOverrides.global = null;
  final client = _LocalRequests();
  try {
    final result = await CommunityAccountClient(
      supabaseUrl: _origin,
      publishableKey: fixture['publishable'] as String,
      client: client,
    ).deleteContributions(accessToken: token);
    expect(result.deletionId, isNotEmpty);
    return result.deletionId;
  } finally {
    client.close();
    HttpOverrides.global = formerOverrides;
    await _localFixture(
      {'op': 'remove', 'uid': fixture['uid']},
      stackDir: stackDir,
    );
  }
}

Future<Map<String, Object?>> verifyCase61Relink({
  required Future<void> Function(String member) coldRestart,
  required Future<T> Function<T>(Future<T> Function(CommunityStore)) withStore,
}) async {
  final fixture = await _localFixture({'op': 'prepare'}) as Map;
  final session = fixture['session'] as Map;
  final token = session['access_token'] as String;
  final key = fixture['publishable'] as String;
  final uid = fixture['uid'] as String;
  final member = fixture['member'] as String;
  final official = 'case61-${uid.substring(0, 8)}';
  final report = 'CASE61${DateTime.now().microsecondsSinceEpoch}';
  final previousOverrides = HttpOverrides.current;
  HttpOverrides.global = null;
  final requests = _LocalRequests(
    issueFixtureProof: (body) => _localFixture({
      'op': 'issueTakeoverProof',
      'uid': uid,
      'authSessionId': fixture['sessionId'],
      'body': body,
    }),
  );
  final account = CommunityAccountClient(
    supabaseUrl: _origin,
    publishableKey: key,
    client: requests,
  );
  final manifest = CommunityIngestClient(
    supabaseUrl: _origin,
    publishableKey: key,
    httpClient: requests,
  );
  final formerRefresh = CommunityUploadHooks.refreshServerCompleted;
  try {
    final first = await account.registerConnection(
      accessToken: token,
      sourceMode: 'standalone',
      platform: 'android',
      deviceLabel: 'case61 previous writer',
      datasetKey: datasetKeyForOfficialId(official),
      connectionSecret: base64Url
          .encode(List.filled(32, 7))
          .replaceAll('=', ''),
    );
    final prior =
        await _localFixture({
              'op': 'upload',
              'fixture': fixture,
              'connection': first.connectionId,
              'report': report,
              'revision': 1,
            })
            as Map;
    expect(prior['accepted'], true, reason: 'initial fixture upload');
    expect(prior['rowCount'], 1);
    await _localFixture({
      'op': 'publish',
      'fixture': fixture,
      'report': report,
    });
    requests.registrations.clear();

    await coldRestart(member);
    return await withStore((store) async {
      final ownerBefore = await LocalDbService.dbOwner();
      expect(ownerBefore, member);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(AppPrefsKeys.sharingSelected, true);
      await prefs.setString(AppPrefsKeys.standaloneUsername, official);
      const storage = FlutterSecureStorage();
      await storage.write(
        key: CommunityAuthService.sessionKey,
        value: jsonEncode({
          'v': 1,
          'access_token': token,
          'refresh_token': session['refresh_token'],
          'expires_at': session['expires_at'],
          'user_id': uid,
          'login_instance': fixture['sessionId'],
          'kakao_id': member,
          'display_name': 'case61',
          'has_email': false,
          'connected_at': DateTime.now().toUtc().toIso8601String(),
          'state': 'active',
        }),
      );
      final config = CommunityAuthConfig.validate(
        url: _origin,
        key: key,
        allowLoopbackHttp: true,
      );
      final auth = CommunityAuthService(
        config: config,
        storage: storage,
        client: requests,
      );
      late final CommunityGate gate;
      final sharing = assembleSharingStatus(
        store: store,
        requireFreshSharing: () => gate.requireFresh(),
        sessionFingerprint: auth.sessionFingerprint,
      );
      AuthControlSharing.bind(
        service: sharing,
        mayQueryServer: sharing.mayQueryServer,
        isSharingActive: sharing.isSharingActive,
      );
      await auth.load();
      gate = CommunityGate(
        config: config,
        auth: auth,
        store: store,
        secureStorage: storage,
        accountClient: account,
        officialAccountId: () async => official,
        appMode: () => 'standalone',
        deviceLabel: () => 'case61 restarted writer',
        platformName: () => 'android',
        takeoverProofForTest: ({
          required store,
          required owner,
          required authGeneration,
          required dataset,
          required binding,
          required current,
        }) => acquireTakeoverProof(
          store: store,
          config: config,
          accessToken: token,
          owner: owner,
          authGeneration: authGeneration,
          dataset: dataset,
          binding: binding,
          current: current,
          client: requests,
          provider: _FixtureAttestationProvider(
            (fixture['publicKey'] as Map).cast<String, Object?>(),
          ),
          cloudProjectNumber: _fixtureCloudProjectNumber,
        ),
      );
      final conflicts = <WriterConflict>{};
      void observe() {
        if (gate.writerConflict case final conflict?) conflicts.add(conflict);
      }

      gate.addListener(observe);
      CommunityUploadHooks.refreshServerCompleted = () async =>
          (await CommunityWiring.refreshManifest(
            store,
            client: manifest,
            token: () async => token,
          )).isOk;
      try {
        await gate.refreshForSharingStart();
        expect(gate.writerConflict, isNotNull);
        expect(await gate.requestTakeover(), isTrue);
        final answer = gate.state;
        final context = await store.activeContext();
        expect(answer.canEnter, true, reason: answer.state);
        expect(context, isNotNull);
        expect(requests.registrations.map((r) => r['takeover']), [false, true]);
        final registration = requests.registrations.last;
        expect(registration['protocol'], 3);
        expect(registration['proof_id'], isA<String>().having(
          (id) => id.isNotEmpty, 'nonempty', isTrue,
        ));
        // The active writer context becomes available after the gate refresh.
        // This is the same manifest check that precedes collection on a new writer.
        final refreshed = await CommunityWiring.refreshManifest(
          store,
          client: manifest,
          token: () async => token,
        );
        expect(refreshed.isOk, true, reason: refreshed.status.name);
        final keys = await store.db.query(
          'server_completed',
          columns: ['key_prefix'],
        );
        final after =
            await _localFixture({
                  'op': 'upload',
                  'fixture': fixture,
                  'connection': context!['connection_id'],
                  'report': report,
                  'revision': 2,
                })
                as Map;
        final reply = registration['reply'] as Map;
        final data = reply['connection'] as Map? ?? reply;
        return {
          'firstRegistrationTakeover': requests.registrations.first['takeover'] == true,
          'supersededPrevious': data['superseded_previous'] == true,
          'writerConflictShownCount': conflicts.length,
          'firstUploadAcceptedWithSameKeyFingerprint':
              after['accepted'] == true &&
              after['fingerprint'] == prior['fingerprint'],
          'serverCompletedFromManifest': keys.any(
            (row) => row['key_prefix'] == sourceReportKeyPrefix(report),
          ),
          'sameReportNewServerRowCount':
              (after['rowCount'] as int) - (prior['rowCount'] as int),
          'localOwnerRecordChanged':
              ownerBefore != await LocalDbService.dbOwner(),
          'consentRequiredAfterRelink': answer.state == 'consent_required',
        };
      } finally {
        gate.dispose();
      }
    });
  } finally {
    CommunityUploadHooks.refreshServerCompleted = formerRefresh;
    AuthControlSharing.unbind();
    requests.close();
    HttpOverrides.global = previousOverrides;
    await _localFixture({'op': 'remove', 'uid': uid});
  }
}
