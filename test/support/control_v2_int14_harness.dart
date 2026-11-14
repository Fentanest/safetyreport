import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';

import 'control_v2_native_process.dart';

/// OPTLINK-CONTROL-INT14 shared frame: boot the actual Kotlin host and read
/// actual native state (rows/registry/session) for Dart-side assertions.
///
/// This file contains no ledger/grant/expected-state implementation. Expected
/// values are NEVER sent to the host: the host only receives action/args.
/// Capability/ticket/nonce/session material is never logged; only numeric
/// state (lane sequences, row counts) is extracted for logs.
final class Int14Host {
  Int14Host._(this.process);
  final ControlV2NativeProcess process;

  static Future<Int14Host> boot() async {
    final executable = Platform.environment['SR_CONTROL_V2_HOST'];
    if (executable == null || !File(executable).existsSync()) {
      throw StateError(
        'SR_CONTROL_V2_HOST must name the actual Kotlin v2 launcher',
      );
    }
    return Int14Host._(await ControlV2NativeProcess.start(executable));
  }

  Future<void> close() => process.close();

  Future<Map<String, Object?>> snapshot() async =>
      (await process.command({'op': 'snapshot'})).cast<String, Object?>();

  Future<Map<String, int>> counts() async {
    final raw = await process.command({'op': 'counts'});
    final out = <String, int>{};
    (raw['rows'] as Map?)?.forEach((k, v) {
      if (v is int) out[k as String] = v;
    });
    if (raw['initialized'] == false) return out;
    raw.forEach((k, v) {
      if (v is int) out[k] = v;
    });
    return out;
  }

  /// Numeric lane cursors only — no identity material.
  static Map<String, int> laneCursors(Map<String, Object?> snap, String lane) {
    final lanes = snap['lanes'] as Map?;
    final state = lanes?[lane] as Map?;
    if (state == null) return {};
    return {
      'acceptedThrough': (state['acceptedThrough'] as num).toInt(),
      'nextSeq': (state['nextSeq'] as num?)?.toInt() ?? -1,
    };
  }

  static int intField(Map<String, Object?> snap, String key) =>
      (snap[key] as num?)?.toInt() ?? -1;
}

/// Wire-call recorder: method names, per-request execution attempts, and
/// per-business stage/execute counts (decoded from stage tickets, the same
/// way the product maps nonces to businesses). No payloads, no replies
/// (beyond granted flags and issued handles, used only for exact-once
/// evidence), no verdicts, nothing ever sent back to the host.
final class Int14WireLog {
  final List<String> methods = [];
  final Map<String, int> grantedExecutionsByRequestId = {};
  final Map<String, int> executeAttemptsByRequestId = {};
  final Map<String, String> businessByNonce = {};
  final Map<String, int> stageCountByBusiness = {};
  final Map<String, int> executeCountByBusiness = {};
  final Map<String, Map<String, Object?>> grantedReplyByRequestId = {};
  final Map<String, String> businessByRequestId = {};

  /// Optional pre-invocation observation (actual-state reads only, e.g. to
  /// assert a rollback settled before a notification executes). Never sends
  /// anything to the host.
  Future<void> Function(String method, String? business)? beforeInvoke;

  String? _businessOf(Map<String, Object?> args) {
    final handle = (args['handle'] ?? args['ticket']) as Map?;
    final nonce = handle?['intentNonce'] as String?;
    return nonce == null ? null : businessByNonce[nonce];
  }

  ControlV2Invoker wrap(ControlV2Invoker inner) =>
      (method, args) async {
        methods.add(method);
        if (method == 'stageRequest') {
          final ticket = args['ticket'] as Map;
          final command = args['command'] as Map;
          final business = (command['businessMethod'] as String?) ?? '?';
          businessByNonce[ticket['intentNonce'] as String] = business;
          stageCountByBusiness[business] =
              (stageCountByBusiness[business] ?? 0) + 1;
        }
        final handle = (args['handle'] as Map?);
        final requestId = handle?['requestId'] as String?;
        final business = _businessOf(args);
        if (business != null && requestId != null) {
          businessByRequestId[requestId] = business;
        }
        if (method == 'executeRequest') {
          if (requestId != null) {
            executeAttemptsByRequestId[requestId] =
                (executeAttemptsByRequestId[requestId] ?? 0) + 1;
          }
          if (business != null) {
            executeCountByBusiness[business] =
                (executeCountByBusiness[business] ?? 0) + 1;
          }
        }
        final hook = beforeInvoke;
        if (hook != null) await hook(method, business);
        final reply = await inner(method, args);
        if (method == 'executeRequest' &&
            requestId != null &&
            reply != null) {
          if (reply['grant'] == true && reply['replayed'] != true) {
            grantedExecutionsByRequestId[requestId] =
                (grantedExecutionsByRequestId[requestId] ?? 0) + 1;
          }
          grantedReplyByRequestId[requestId] =
              Map<String, Object?>.from(reply as Map);
        }
        return reply;
      };
}

/// Golden expects for one integration case, read from the contract asset.
/// Used ONLY for Dart-side assertions, never sent to the host.
Map<String, Object?> int14GoldenExpects(int caseId) {
  const candidates = [
    'contracts/campaign-control-v2/golden-transitions.json',
    '../contracts/campaign-control-v2/golden-transitions.json',
  ];
  for (final path in candidates) {
    final file = File(path);
    if (!file.existsSync()) continue;
    final doc = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    for (final scenario in (doc['scenarios'] as List)) {
      final s = scenario as Map<String, dynamic>;
      if (s['caseId'] == caseId && s['executor'] == 'dart_native') {
        return s.cast<String, Object?>();
      }
    }
  }
  throw StateError('golden scenario dart_native case $caseId not found');
}

/// Asserts the "no leftover work" projection shared by the release cases:
/// golden `barrierCount: 0` is the native `barrier` table; golden
/// `bodyCount: 0` is observed as no participant/permit rows and no lingering
/// receipts/heads/outcomes. Numeric projection only.
void int14ExpectNoLeftoverWork(Map<String, int> actualCounts) {
  for (final table in [
    'barrier',
    'participant',
    'permit',
    'operation_receipt',
    'request_head',
    'pending_outcome',
  ]) {
    expect(
      actualCounts[table],
      0,
      reason: 'native table $table must be empty after release cleanup',
    );
  }
}
