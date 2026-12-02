import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:community_attestation/community_attestation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/community_auth_config.dart';
import '../../services/community_auth_service.dart';
import '../../services/work_log.dart';
import '../../services/native_work_scheduler.dart';
import '../community_store.dart' show newUuidV4;
import '../v3/run_identity.dart'
    show healthAttemptIdFromCorr, v3CorrelationPrefsKey;

const diagnosticsHealthPendingPrefix = 'diagnostics_health_pending:';
String diagnosticsHealthPendingKey(String owner) => 'diagnostics_health_pending:$owner';

Map<String, dynamic> parsePendingDiagnosticsHealth(String raw, String owner) {
  final body = jsonDecode(raw);
  const optional = {
    'install_id', 'app_version', 'stage', 'result_code',
    'work_available_count', 'last_work_at_client', 'next_work_at_client',
    'app_standby_bucket', 'battery_restricted', 'attempt_id',
    'client_reported_device',
  };
  bool nullableCode(Object? value) => value == null ||
      value is String && RegExp(r'^[a-z0-9_]+$').hasMatch(value);
  bool nullableText(Object? value) => value == null ||
      value is String && value.isNotEmpty;
  bool utc(Object? value) {
    if (value is! String ||
        !RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$')
            .hasMatch(value)) {
      return false;
    }
    return DateTime.tryParse(value)?.toIso8601String().startsWith(
      value.substring(0, 19),
    ) == true;
  }
  bool nullableTime(Object? value) => value == null || utc(value);
  const required = {
    'contract_version', 'kind', 'owner_user_id', 'report_id',
    'observed_at_client',
  };
  if (body is! Map<String, dynamic> ||
      body.keys.any((key) => !required.contains(key) && !optional.contains(key)) ||
      body['contract_version'] is! int ||
      body['contract_version'] != 1 ||
      body['kind'] != 'health' ||
      owner.isEmpty ||
      body['owner_user_id'] != owner ||
      body['report_id'] is! String ||
      (body['report_id'] as String).isEmpty ||
      !utc(body['observed_at_client']) ||
      ![body['install_id'], body['app_version'], body['attempt_id']]
          .every(nullableText) ||
      (body.containsKey('stage') &&
          !const {'health','bootstrap','work_log'}.contains(body['stage'])) ||
      (body.containsKey('result_code') &&
          (body['result_code'] == null || !nullableCode(body['result_code']))) ||
      body['work_available_count'] != null ||
      !nullableTime(body['last_work_at_client']) ||
      !nullableTime(body['next_work_at_client']) ||
      (body.containsKey('app_standby_bucket') &&
          (body['app_standby_bucket'] == null ||
          !nullableCode(body['app_standby_bucket']))) ||
      (body['battery_restricted'] != null && body['battery_restricted'] is! bool)) {
    throw const FormatException('diagnostics_health_pending');
  }
  if (body.containsKey('client_reported_device')) {
    final device = body['client_reported_device'];
    const limits = {'manufacturer': 80, 'model': 80, 'android_version': 32};
    if (device is! Map ||
        device.length != 5 ||
        !device.keys.every({
          ...limits.keys, 'sdk', 'security_patch_date',
        }.contains) ||
        limits.entries.any((rule) =>
          !nullableText(device[rule.key]) ||
          ((device[rule.key] as String?)?.runes.length ?? 0) > rule.value,
        ) ||
        (device['sdk'] != null &&
            (device['sdk'] is! int || (device['sdk'] as int) <= 0)) ||
        (device['security_patch_date'] != null &&
            (device['security_patch_date'] is! String ||
            !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(device['security_patch_date'] as String)))) {
      throw const FormatException('diagnostics_health_device');
    }
  }
  return body;
}

abstract class DiagnosticsQueue {
  Future<bool> claim(String owner, String lease);
  Future<void> release(String owner, String lease);
  Future<bool> owns(String owner, String lease);
  Future<Map<String, dynamic>?> next(String owner);
  Future<void> ack(String owner, Map<String, dynamic> ack);
  Future<Map<String, dynamic>?> probe(String owner);
  Future<String> resolve(
    String owner,
    String epoch,
    Map<String, dynamic> status,
  );
  Future<void> requestProbe(String owner);
  Future<void> reject(String owner, String code, int? rowIndex);
}

class NativeDiagnosticsQueue implements DiagnosticsQueue {
  Map<String, Object?> scope(String owner) => {'owner_user_id': owner};
  Future<Map<String, dynamic>?> json(String method, String owner) async {
    final value = await WorkLog.channel.invokeMethod<String>(
      method,
      scope(owner),
    );
    return value == null
        ? null
        : (jsonDecode(value) as Map).cast<String, dynamic>();
  }

  @override
  Future<bool> claim(String owner, String lease) async =>
      await WorkLog.channel.invokeMethod<bool>('workLogClaim', {
        ...scope(owner),
        'lease_id': lease,
      }) ==
      true;
  @override
  Future<void> release(String owner, String lease) =>
      WorkLog.channel.invokeMethod<void>('workLogRelease', {
        ...scope(owner),
        'lease_id': lease,
      });
  @override
  Future<bool> owns(String owner, String lease) async =>
      await WorkLog.channel.invokeMethod<bool>('workLogOwns', {
        ...scope(owner),
        'lease_id': lease,
      }) ==
      true;
  @override
  Future<Map<String, dynamic>?> next(String owner) =>
      json('workLogNextBatch', owner);
  @override
  Future<void> ack(String owner, Map<String, dynamic> ack) =>
      WorkLog.channel.invokeMethod<void>('workLogAck', {
        ...scope(owner),
        'ack': jsonEncode(ack),
      });
  @override
  Future<Map<String, dynamic>?> probe(String owner) =>
      json('workLogProbe', owner);
  @override
  Future<String> resolve(
    String owner,
    String epoch,
    Map<String, dynamic> status,
  ) async =>
      (await WorkLog.channel.invokeMethod<String>('workLogResolveProbe', {
        ...scope(owner),
        'stream_epoch': epoch,
        'ack_seq': status['ack_seq'],
        'stream_exists': status['stream_exists'],
      }))!;
  @override
  Future<void> requestProbe(String owner) =>
      WorkLog.channel.invokeMethod<void>('workLogRequestProbe', scope(owner));
  @override
  Future<void> reject(String owner, String code, int? rowIndex) =>
      WorkLog.channel.invokeMethod<void>('workLogReject', {
        ...scope(owner),
        'code': code,
        'row_index': rowIndex,
      });
}

typedef DiagnosticsSession = ({String owner, String token});

class DiagnosticsFailure implements Exception {
  const DiagnosticsFailure(this.code, {this.rowIndex, this.retrySeconds});
  final String code;
  final int? rowIndex, retrySeconds;
}

/// JWT-only diagnostics, independent of upload consent/writer/maintenance gates.
class DiagnosticsDelivery {
  DiagnosticsDelivery({
    required this.base,
    required this.session,
    required this.queue,
    required this.client,
    required this.device,
    this.publishableKey = '',
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;
  final Uri base;
  final Future<DiagnosticsSession?> Function({String? rejected}) session;
  final DiagnosticsQueue queue;
  final http.Client client;
  final Future<Map<String, Object?>> Function() device;
  final String publishableKey;
  final DateTime Function() now;
  String? _owner, _lease;
  late SharedPreferences _prefs;

  static Future<String> runForApp() async {
    final config = CommunityAuthConfig.fromEnvironment;
    if (!config.isConfigured || !WorkLog.enabled) return 'not_eligible';
    final auth = CommunityAuthService.instance;
    final client = http.Client();
    try {
      return await DiagnosticsDelivery(
        base: Uri.parse(config.supabaseUrl),
        publishableKey: config.publishableKey,
        session: ({String? rejected}) async {
          final before = await auth.sessionUserId();
          final token = await auth.getAccessTokenResult(rejected: rejected);
          if (before == null ||
              before != await auth.sessionUserId() ||
              token.status != CommunityTokenStatus.ok ||
              token.accessToken == null) {
            return null;
          }
          return (owner: before, token: token.accessToken!);
        },
        queue: NativeDiagnosticsQueue(),
        client: client,
        device: const AndroidAttestationProvider().deviceInfo,
      ).flushAndScheduleRetry();
    } catch (_) {
      return 'deferred';
    } finally {
      client.close();
    }
  }

  /// Preserve pending payloads and retry at the persisted attempt deadline.
  /// A separate unique name retires the old one-minute APPEND chain natively.
  Future<String> flushAndScheduleRetry() async {
    final result = await flush();
    if (result == 'deferred') {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final at = now().millisecondsSinceEpoch;
      final last = _owner == null
          ? null
          : prefs.getInt('diagnostics_last_attempt:$_owner');
      final remaining = last != null && at >= last
          ? diagnosticsInterval.inMilliseconds - (at - last)
          : 0;
      await const NativeWorkScheduler().registerOneOffTask(
        'community-diagnostics-retry-v2',
        diagnosticsTaskName,
        initialDelay: remaining > 0
            ? Duration(milliseconds: remaining)
            : diagnosticsInterval,
      );
    }
    return result;
  }

  Future<bool> _takeQuota(String kind) async {
    final minute = now().millisecondsSinceEpoch ~/ 60000;
    final prefix = 'diagnostics_quota:$_owner:$kind';
    final saved = _prefs.getString(prefix)?.split(':');
    final used = saved != null && saved.first == '$minute'
        ? int.tryParse(saved.last) ?? 0
        : 0;
    final maximum = kind == 'health' ? 2 : 4;
    if (used >= maximum) return false;
    return _prefs.setString(prefix, '$minute:${used + 1}');
  }

  Future<Map<String, dynamic>> _post(
    Map<String, dynamic> body, {
    String suffix = '',
  }) async {
    final owner = _owner!;
    final kind = body['kind'] == 'health' ? 'health' : 'work_log';
    final deadline = _prefs.getInt('diagnostics_retry:$owner:$kind') ?? 0;
    if (deadline > now().millisecondsSinceEpoch) {
      throw DiagnosticsFailure(
        'rate_limited',
        retrySeconds: ((deadline - now().millisecondsSinceEpoch) / 1000).ceil(),
      );
    }
    if (body['owner_user_id'] != owner) {
      throw const DiagnosticsFailure('owner_mismatch');
    }
    final plain = utf8.encode(jsonEncode(body));
    final compressed = gzip.encode(plain);
    if (plain.length > 16384 || compressed.length > 16384) {
      throw const DiagnosticsFailure('body_too_large');
    }
    final root = base.toString().replaceFirst(RegExp(r'/+$'), '');
    for (var attempt = 0; attempt < 2; attempt++) {
      final current = await session(rejected: attempt == 0 ? null : _rejected);
      if (current == null || current.owner != owner) {
        throw const DiagnosticsFailure('unauthorized');
      }
      if (!await queue.owns(owner, _lease!)) {
        throw const DiagnosticsFailure('lease_lost');
      }
      if (!await _takeQuota(body['kind'] == 'health' ? 'health' : 'work_log')) {
        throw const DiagnosticsFailure('rate_limited', retrySeconds: 60);
      }
      final request =
          http.Request(
              'POST',
              Uri.parse('$root/functions/v1/community-diagnostics$suffix'),
            )
            ..headers.addAll({
              'Authorization': 'Bearer ${current.token}',
              'Content-Type': 'application/json',
              'Content-Encoding': 'gzip',
              'X-Diagnostics-Contract-Version': '1',
              if (publishableKey.isNotEmpty) 'apikey': publishableKey,
            })
            ..bodyBytes = compressed;
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 15));
      final bytes = <int>[];
      final clock = Stopwatch()..start();
      final iterator = StreamIterator(response.stream);
      try {
        while (true) {
          final remaining = const Duration(seconds: 15) - clock.elapsed;
          if (remaining <= Duration.zero) {
            throw const DiagnosticsFailure('response_timeout');
          }
          if (!await iterator.moveNext().timeout(remaining)) break;
          final chunk = iterator.current;
          if (bytes.length + chunk.length > 16384) {
            throw const DiagnosticsFailure('invalid_ack');
          }
          bytes.addAll(chunk);
        }
      } finally {
        await iterator.cancel();
      }
      if (response.statusCode == 401 && attempt == 0) {
        _rejected = current.token;
        continue;
      }
      Map<String, dynamic> decoded;
      try {
        decoded = (jsonDecode(utf8.decode(bytes)) as Map)
            .cast<String, dynamic>();
      } catch (_) {
        throw const DiagnosticsFailure('invalid_ack');
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final error = decoded['error'] is Map
            ? decoded['error'] as Map
            : const {};
        final code = error['code'];
        throw DiagnosticsFailure(
          code is String && RegExp(r'^[a-z_]{1,80}$').hasMatch(code)
              ? code
              : 'request_failed',
          rowIndex: error['row_index'] is int
              ? error['row_index'] as int
              : null,
          retrySeconds:
              int.tryParse(response.headers['retry-after'] ?? '') ??
              (error['retry_after_seconds'] is int
                  ? error['retry_after_seconds'] as int
                  : null),
        );
      }
      return decoded;
    }
    throw const DiagnosticsFailure('unauthorized');
  }

  String? _rejected;

  bool _utc(Object? value) {
    if (value is! String || value.length < 20 || !value.endsWith('Z')) {
      return false;
    }
    final parsed = DateTime.tryParse(value);
    return parsed != null &&
        parsed.toIso8601String().substring(0, 19) == value.substring(0, 19);
  }

  Future<void> _health(DiagnosticsSession initial) async {
    final key = 'diagnostics_health_pending:${initial.owner}';
    final saved = _prefs.getString(key);
    Map<String, dynamic> body;
    if (saved != null) {
      body = (jsonDecode(saved) as Map).cast<String, dynamic>();
    } else {
      final info = await device();
      Map<String, Object?> work = const {};
      try {
        work =
            await WorkLog.channel.invokeMapMethod<String, Object?>(
              'workStatus',
            ) ??
            const {};
      } catch (_) {}
      final bootstrapFailed =
          _prefs.containsKey('community_bootstrap_failure') ||
          work['last_outcome'] == 'bootstrap_failed';
      String? iso(Object? value) => value is num
          ? DateTime.fromMillisecondsSinceEpoch(
              value.toInt(),
              isUtc: true,
            ).toIso8601String()
          : null;
      String? text(String key, int max) {
        final value = info[key];
        return value is String && value.isNotEmpty
            ? String.fromCharCodes(value.runes.take(max))
            : null;
      }

      final override = _prefs.getString(
        'diagnostics_health_override:${initial.owner}',
      );
      body = {
        'contract_version': 1,
        'kind': 'health',
        'owner_user_id': initial.owner,
        'install_id': info['install_id'],
        'report_id': newUuidV4(),
        'observed_at_client': now().toUtc().toIso8601String(),
        'app_version': info['app_version'],
        'stage': bootstrapFailed
            ? 'bootstrap'
            : override != null
            ? 'work_log'
            : 'health',
        'result_code': bootstrapFailed
            ? 'bootstrap_failed'
            : override ?? 'checkpoint',
        // Queue discovery is not the v3 manifest target count. Unknown must stay unknown.
        'work_available_count': null,
        'last_work_at_client': iso(work['last_at_ms']),
        'next_work_at_client': iso(work['next_at_ms']),
        'app_standby_bucket': info['app_standby_bucket'] ?? 'unknown',
        'battery_restricted': info['battery_restricted'],
        // B2 join: health.attempt_id = upload session attempt_id. The v3
        // lane publishes the current pair through the prefs bridge; absent
        // means no upload session yet (null, exactly as before).
        'attempt_id': healthAttemptIdFromCorr(
          _prefs.getString(v3CorrelationPrefsKey(initial.owner)),
        ),
        'client_reported_device': {
          'manufacturer': text('manufacturer', 80),
          'model': text('model', 80),
          'android_version': text('android_version', 32),
          'sdk': info['sdk'],
          'security_patch_date':
              RegExp(r'^\d{4}-\d{2}-\d{2}$')
                  .hasMatch('${info['security_patch'] ?? ''}')
              ? info['security_patch']
              : null,
        },
      };
      if (!await _prefs.setString(key, jsonEncode(body))) {
        throw const DiagnosticsFailure('local_state_unavailable');
      }
    }
    final ack = await _post(body);
    if (ack['contract_version'] is! int ||
        ack['contract_version'] != 1 ||
        ack['kind'] != 'health' ||
        ack['report_id'] != body['report_id'] ||
        !_utc(ack['received_at'])) {
      throw const DiagnosticsFailure('invalid_ack');
    }
    if (!await _prefs.remove(key)) {
      throw const DiagnosticsFailure('local_state_unavailable');
    }
    final overrideKey = 'diagnostics_health_override:${initial.owner}';
    if (_prefs.getString(overrideKey) == body['result_code']) {
      await _prefs.remove(overrideKey);
    }
  }

  Future<String> flush() async {
    final initial = await session();
    if (initial == null) return 'waiting_auth';
    _owner = initial.owner;
    _lease = newUuidV4();
    _prefs = await SharedPreferences.getInstance();
    await _prefs.reload();
    if (!await queue.claim(_owner!, _lease!)) return 'deferred';
    var healthComplete = false;
    try {
      // The native owner lease serializes this persisted floor across engines.
      // This is attempt spacing, so failures and queued work cannot spin up a
      // minute retry loop. Nothing is dequeued or ACKed when deferred here.
      final key = 'diagnostics_last_attempt:$_owner';
      await _prefs.reload();
      final at = now().millisecondsSinceEpoch;
      final last = _prefs.getInt(key);
      if (last != null &&
          at >= last &&
          at - last < diagnosticsInterval.inMilliseconds) {
        return 'deferred';
      }
      if (!await _prefs.setInt(key, at)) return 'deferred';
      // Health has a reserved quota and never inherits the log retry deadline.
      try {
        await _health(initial);
        healthComplete = true;
      } on DiagnosticsFailure catch (e) {
        final seconds = (e.retrySeconds ?? 60).clamp(1, 3600);
        await _prefs.setInt(
          'diagnostics_retry:$_owner:health',
          now().millisecondsSinceEpoch + seconds * 1000,
        );
        if (e.code == 'unauthorized' || e.code == 'owner_mismatch') {
          return 'waiting_auth';
        }
      } catch (_) {
        await _prefs.setInt(
          'diagnostics_retry:$_owner:health',
          now().millisecondsSinceEpoch + 60000,
        );
      }
      for (var batchNumber = 0; batchNumber < 2; batchNumber++) {
        final probe = await queue.probe(_owner!);
        if (probe != null) {
          final status = await _post({
            'contract_version': 1,
            'kind': 'stream_status',
            'owner_user_id': _owner,
            'install_id': probe['install_id'],
            'stream_epoch': probe['stream_epoch'],
            'batch_id': probe['batch_id'],
          }, suffix: '/stream-status');
          if (status['contract_version'] is! int ||
              status['contract_version'] != 1 ||
              status['kind'] != 'stream_status' ||
              status['stream_exists'] is! bool ||
              (status['stream_exists'] == true &&
                  (status['ack_seq'] is! int ||
                      (status['ack_seq'] as int) < 0))) {
            throw const DiagnosticsFailure('invalid_ack');
          }
          final resolved = await queue.resolve(
            _owner!,
            probe['stream_epoch'] as String,
            status,
          );
          if (resolved == 'stream_conflict') {
            await _prefs.setString(
              'diagnostics_health_override:$_owner',
              'stream_conflict',
            );
          }
        }
        final batch = await queue.next(_owner!);
        if (batch == null) {
          return healthComplete &&
                  !_prefs.containsKey('diagnostics_health_override:$_owner')
              ? 'executed'
              : 'deferred';
        }
        try {
          final ack = await _post(batch);
          await queue.ack(_owner!, ack);
        } on DiagnosticsFailure catch (e) {
          if (['ack_conflict', 'stale_batch_unknown'].contains(e.code)) {
            await queue.requestProbe(_owner!);
            continue;
          }
          if (e.code == 'body_too_large' || e.code == 'invalid_row') {
            await queue.reject(_owner!, e.code, e.rowIndex);
            continue;
          }
          if ([
            'invalid_payload',
            'invalid_gap',
            'batch_conflict',
          ].contains(e.code)) {
            await queue.reject(_owner!, e.code, null);
            return 'deferred';
          }
          rethrow;
        }
      }
      return 'deferred';
    } on DiagnosticsFailure catch (e) {
      if (e.code == 'unauthorized' || e.code == 'owner_mismatch') {
        return 'waiting_auth';
      }
      final seconds = (e.retrySeconds ?? 60).clamp(1, 3600);
      await _prefs.setInt(
        'diagnostics_retry:$_owner:work_log',
        now().millisecondsSinceEpoch + seconds * 1000,
      );
      return 'deferred';
    } catch (_) {
      return 'deferred';
    } finally {
      await queue.release(_owner!, _lease!);
    }
  }
}
