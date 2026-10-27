// Explicit debug target; production main does not import or schedule this canary.
import 'dart:async';
import 'dart:convert';
import 'dart:ui' show DartPluginRegistrant;
import 'package:community_attestation/community_attestation.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'community/attestation/local_spike_harness.dart';
import 'community/attestation/attestation_issue.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const _control = MethodChannel(
  'com.fentanest.mysafetyreport/attestation_spike',
);
const _project = int.fromEnvironment('PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER');

@pragma('vm:entry-point')
Future<void> attestationBackgroundMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  await runAttestationSpike();
}

Future<void> runAttestationSpike() async {
  var phase = 'bootstrap';
  try {
    final input = (await _control.invokeMapMethod<String, Object?>('ready'))!;
    final project = (input['cloud_project_number'] as num?)?.toInt() ?? 0;
    final configText = await AndroidAttestationProvider.channel
        .invokeMethod<String>('loadSpikeState', {'name': 'config'});
    if (configText != null) {
      await _runConfiguredSpike(
        input,
        (jsonDecode(configText) as Map).cast<String, dynamic>(),
      );
      return;
    }
    const provider = AndroidAttestationProvider();
    phase = 'key';
    await provider.key();
    final bytes = Uint8List.fromList(
      utf8.encode('headless-spike:${input['attempt_id']}'),
    );
    phase = 'sign';
    final signature = await provider.sign(bytes);
    final verified = await AndroidAttestationProvider.channel
        .invokeMethod<bool>('verify', {'bytes': bytes, 'signature': signature});
    if (verified != true) {
      throw PlatformException(code: 'signature_verification_failed');
    }
    if (project <= 0) {
      await _control.invokeMethod<void>('finish', {
        'ok': true,
        'phase': phase,
        'result_code': 'key_verified_token_not_configured',
      });
      return;
    }
    phase = 'token';
    final hash = sha256.convert(bytes).toString();
    final token = await provider.token(
      cloudProjectNumber: project,
      requestHash: hash,
    );
    phase = 'persist';
    await AndroidAttestationProvider.channel.invokeMethod<void>(
      'persistSpikeToken',
      {'token': token, 'request_hash': hash},
    );
    await _control.invokeMethod<void>('finish', {
      'ok': true,
      'phase': phase,
      'result_code': 'headless_token_obtained',
    });
  } on PlatformException catch (error) {
    final code = RegExp(r'^[a-z0-9_-]{1,80}$').hasMatch(error.code)
        ? error.code
        : 'attestation_unavailable';
    await _control.invokeMethod<void>('finish', {
      'ok': false,
      'phase': phase,
      'result_code': code,
    });
  } catch (_) {
    await _control.invokeMethod<void>('finish', {
      'ok': false,
      'phase': phase,
      'result_code': 'background_session_unavailable',
    });
  }
}

Future<void> _runConfiguredSpike(
  Map<String, Object?> input,
  Map<String, dynamic> config,
) async {
  const provider = AndroidAttestationProvider();
  final client = http.Client();
  final harness = LocalSpikeHarness(config, client);
  final attemptId = input['attempt_id'] as String;
  var phase = 'key', resultCode = 'attestation_unavailable';
  String? reasonCode;
  var accepted = false, diagnosticsAcked = false;
  Map<String, Object?> device = {};
  try {
    device = await provider.deviceInfo();
    final key = await provider.key();
    final bytes = Uint8List.fromList(utf8.encode('headless-spike:$attemptId'));
    phase = 'sign';
    final signature = await provider.sign(bytes);
    if (await AndroidAttestationProvider.channel.invokeMethod<bool>('verify', {
          'bytes': bytes,
          'signature': signature,
        }) !=
        true) {
      throw const SpikeHarnessFailure('signature_verification_failed');
    }
    phase = 'nonce';
    final challenge = await harness.nonce(key);
    final hash = challenge['request_hash'];
    if (hash is! String || !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(hash)) {
      throw const SpikeHarnessFailure('invalid_request_hash');
    }
    phase = 'token';
    final token = await provider.token(
      cloudProjectNumber: (input['cloud_project_number'] as num).toInt(),
      requestHash: hash,
    );
    phase = 'session';
    // This endpoint owns the ONE Google decode. Never also export/decode this token.
    await harness.session(
      attemptId: attemptId,
      challenge: challenge,
      token: token,
      device: device,
    );
    accepted = true;
    resultCode = 'session_accepted';
  } on SpikeHarnessFailure catch (e) {
    resultCode = e.code;
    reasonCode = e.reason;
  } on PlatformException catch (e) {
    resultCode = RegExp(r'^[a-z0-9_-]{1,80}$').hasMatch(e.code)
        ? e.code
        : 'attestation_unavailable';
  } catch (_) {
    resultCode = 'session_request_failed';
  }
  try {
    final previous = await AndroidAttestationProvider.channel
        .invokeMethod<String>('loadSpikeState', {'name': 'outbox'});
    final outbox = previous == null
        ? <String, dynamic>{'batches': <dynamic>[]}
        : (jsonDecode(previous) as Map).cast<String, dynamic>();
    final batches = outbox['batches'] as List;
    // Canary-only bounded outbox. Never overwrite unacknowledged runs or another owner's records.
    batches.removeWhere(
      (b) => b['health_acked'] == true && b['work_log_acked'] == true,
    );
    if (batches.length >= 16) {
      throw const SpikeHarnessFailure('diagnostics_backlog');
    }
    final batch = harness.diagnosticsBatch(
      attemptId: attemptId,
      accepted: accepted,
      failureCode: resultCode,
      failurePhase: phase,
      device: device,
    );
    batches.add(batch);
    Future<void> persist() =>
        AndroidAttestationProvider.channel.invokeMethod<void>(
          'saveSpikeState',
          {'name': 'outbox', 'json': jsonEncode(outbox)},
        );
    await persist();
    for (final pending in batches) {
      if (pending['owner_user_id'] != config['account_id']) continue;
      await harness.sendDiagnostics(
        (pending as Map).cast<String, dynamic>(),
        persist,
      );
    }
    diagnosticsAcked =
        batch['health_acked'] == true && batch['work_log_acked'] == true;
  } catch (_) {
    // Upload verdict is independent of diagnostics failure. Durable rows remain queued.
  } finally {
    client.close();
  }
  await AndroidAttestationProvider.channel.invokeMethod<void>(
    'saveSpikeState',
    {
      'name': 'result',
      'json': jsonEncode({
        'attempt_id': attemptId,
        'phase': phase,
        'result_code': reasonCode ?? resultCode,
        'error_code': resultCode,
        'session_accepted': accepted,
        'diagnostics_acked': diagnosticsAcked,
      }),
    },
  );
  try {
    await AttestationIssueStore.save(
      config['account_id'] as String,
      accepted ? null : AttestationIssue(code: resultCode, reason: reasonCode),
    );
  } catch (_) {
    // The native run result and diagnostics ACK remain authoritative.
  }
  await _control.invokeMethod<void>('finish', {
    'ok': accepted,
    'phase': phase,
    'result_code': reasonCode ?? resultCode,
    'diagnostics_acked': diagnosticsAcked,
  });
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: AttestationSpikeScreen()));
}

class AttestationSpikeScreen extends StatefulWidget {
  const AttestationSpikeScreen({super.key});
  @override
  State<AttestationSpikeScreen> createState() => _AttestationSpikeScreenState();
}

class _AttestationSpikeScreenState extends State<AttestationSpikeScreen> {
  String _status = '시험 Worker를 예약하면 화면을 닫아도 실행합니다.';
  bool _busy = false;
  Timer? _timer;
  Future<void> _refresh() async {
    try {
      final rows = await AndroidAttestationProvider.channel
          .invokeListMethod<Object?>('spikeStatus');
      if (!mounted || rows == null || rows.isEmpty) return;
      final row = rows.last as Map;
      final code = row['result_code'];
      setState(() {
        _status = code == 'headless_token_obtained'
            ? '표준 요청 토큰 발급 완료 · 서버 판정 확인 전'
            : row['state'] == 'FAILED'
            ? '증명 불가 기기/요청 실패 (${code ?? 'unknown'})\n단계: ${row['phase'] ?? 'bootstrap'}\n진단 ACK: ${row['diagnostics_acked'] == true ? '확인' : '대기'}'
            : '작업: ${row['state']}\n결과: ${code ?? '대기'}';
      });
    } on PlatformException catch (error) {
      if (mounted) setState(() => _status = '상태 확인 실패 (${error.code})');
    }
  }

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('앱 증명 · 로컬 시험')),
    body: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('debug 별도 앱 · 운영 원문/계정 사용 없음'),
          const SizedBox(height: 16),
          Text(_status),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _busy
                ? null
                : () async {
                    setState(() => _busy = true);
                    try {
                      await const AndroidAttestationProvider().scheduleSpike(
                        cloudProjectNumber: _project > 0 ? _project : null,
                      );
                      if (mounted) {
                        setState(
                          () => _status = 'WorkManager 예약 접수 · 실행 결과 대기',
                        );
                      }
                    } on PlatformException catch (error) {
                      if (mounted) {
                        setState(() => _status = '예약 실패 (${error.code})');
                      }
                    } finally {
                      if (mounted) {
                        setState(() => _busy = false);
                      }
                    }
                  },
            child: const Text('화면 없는 증명 시험 시작'),
          ),
          const SizedBox(height: 16),
          const Text(
            '토큰은 화면·로그에 표시하지 않습니다. 앱 인식과 기기 무결성 판정은 로컬 서버에서 한 번만 확인합니다.',
          ),
        ],
      ),
    ),
  );
}
