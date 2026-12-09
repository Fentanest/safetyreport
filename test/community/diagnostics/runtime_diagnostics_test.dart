import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' show AuthFenceWait;
import 'package:safetyreport/community/attestation/handshake.dart'
    show AttestationExchangeFailure;
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;
import 'package:safetyreport/community/v3/persistence.dart' show V3StorageWait;

class _Poison implements Exception {
  @override
  String toString() => throw StateError('must not inspect exception text');
}

class _PoisonMap extends MapBase<String, Object?> {
  @override
  Object? operator [](Object? key) => throw StateError('untrusted map access');
  @override
  void operator []=(String key, Object? value) => throw UnimplementedError();
  @override
  Iterable<String> get keys => throw UnimplementedError();
  @override
  void clear() => throw UnimplementedError();
  @override
  Object? remove(Object? key) => throw UnimplementedError();
}

void main() {
  final lines = <String>[];
  setUp(() {
    lines.clear();
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = lines.add;
    RecentFailureBuffer.resetForTest();
  });
  tearDown(() {
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = null;
    RecentFailureBuffer.resetForTest();
  });
  Map<String, Object?> record(String line) =>
      (jsonDecode(line.substring('SR_U2 '.length)) as Map)
          .cast<String, Object?>();

  test('a coalesced native upload driver has a distinct closed reason', () {
    RuntimeDiagnostics.resetUploadStallsForTest();
    RuntimeDiagnostics.uploadStall(
      UploadStallPhase.nativeEntry,
      error: const AuthFenceWait('driver_Coalesced'),
    );
    expect(record(lines.single), containsPair('code', 'driver_Coalesced'));
    expect(record(lines.single), containsPair('phase', 'nativeEntry'));
    expect(record(lines.single), containsPair('error', 'auth_fence_wait'));
  });

  test('a busy upload lease keeps its own reason but other fences stay generic', () {
    RuntimeDiagnostics.resetUploadStallsForTest();
    RuntimeDiagnostics.uploadStall(
      UploadStallPhase.nativeEntry,
      error: const AuthFenceWait('busy_other_run'),
    );
    expect(record(lines.single), containsPair('code', 'busy_other_run'));
    expect(record(lines.single), containsPair('error', 'busy_other_run'));

    RuntimeDiagnostics.resetUploadStallsForTest();
    RuntimeDiagnostics.uploadStall(
      UploadStallPhase.nativeEntry,
      error: const AuthFenceWait('db_unverified'),
    );
    expect(record(lines.last), containsPair('code', 'db_unverified'));
    expect(record(lines.last), containsPair('error', 'auth_fence_wait'));
  });

  test('an expected gate wait is observed; a broken pump is an error', () {
    RuntimeDiagnostics.resetUploadStallsForTest();
    RuntimeDiagnostics.uploadGateWait(
      UploadStallPhase.sharingActive,
      code: 'sharing_not_allowed',
    );
    final wait = record(lines.single);
    expect(wait['event'], 'uploadStall');
    expect(wait['stage'], 'observed');
    expect(wait['code'], 'sharing_not_allowed');
    expect(wait.containsKey('error'), isFalse);

    RuntimeDiagnostics.resetUploadStallsForTest();
    RuntimeDiagnostics.uploadStall(
      UploadStallPhase.sharingActive,
      code: 'upload_sharing_unbound',
    );
    final broken = record(lines.last);
    expect(broken['event'], 'uploadStall');
    expect(broken['stage'], 'error');
    expect(broken['code'], 'upload_sharing_unbound');
  });

  test(
    'failure locations keep only the first app frame and share the upload run',
    () async {
      const token = 'private-account.token';
      final stack = StackTrace.fromString('''
#0      fail (package:http/src/$token.dart:12:2)
#1      fail (/data/private/$token.dart:10:4)
#2      fail (package:safetyreport/private-directory/normal_observation.dart:58:42)
#3      fail (package:community_attestation/other_location.dart:20:1)
''');
      final error = _Poison();
      await RuntimeDiagnostics.uploadFailureScope(() async {
        await RuntimeDiagnostics.scope(() async {
          RuntimeDiagnostics.failureLocation(
            RuntimeDiagFailureStage.unitBody,
            error,
            stack,
          );
        }, caller: 'auth_business');
        RuntimeDiagnostics.failureLocation(
          RuntimeDiagFailureStage.upload,
          error,
          stack,
        );
      });
      const fields = {
        'v',
        'pid',
        'source',
        'seq',
        'event',
        'stage',
        'run',
        'error',
        'error_type',
        'file',
        'line',
      };
      final body = record(lines[0]), upload = record(lines[1]);
      expect(body.keys.toSet(), fields);
      expect(upload.keys.toSet(), fields);
      expect(body, containsPair('event', 'failureLocation'));
      expect(body, containsPair('stage', 'unitBody'));
      expect(upload, containsPair('stage', 'upload'));
      expect(body, containsPair('error', 'other'));
      expect(body, containsPair('error_type', '_Poison'));
      expect(body, containsPair('file', 'normal_observation.dart'));
      expect(body, containsPair('line', 58));
      expect(body['run'], isA<int>());
      expect(upload['run'], body['run']);
      final encoded = lines.join();
      for (final text in [
        token,
        'package:',
        '/data/',
        'private-directory',
        'other_location.dart',
        'must not inspect exception text',
      ]) {
        expect(encoded, isNot(contains(text)));
      }
    },
  );

  test('failure locations keep the exception class without an app frame', () {
    final trace = StackTrace.fromString(
      '#0      fail (package:flutter/src/private.dart:10:4)',
    );
    final failure = PlatformException(
      code: 'request_error',
      message: 'secret-message',
      details: {'account': 'secret-account'},
    );
    for (final stage in [
      RuntimeDiagFailureStage.unitChildJoin,
      RuntimeDiagFailureStage.unitFinalize,
      RuntimeDiagFailureStage.unitCleanup,
      RuntimeDiagFailureStage.uploadPreflight,
    ]) {
      RuntimeDiagnostics.failureLocation(stage, failure, trace);
      final result = record(lines.last);
      expect(result, containsPair('stage', stage.name));
      expect(result, containsPair('error', 'platform'));
      expect(result, containsPair('error_type', 'PlatformException'));
      expect(result, isNot(contains('file')));
      expect(result, isNot(contains('line')));
    }
    expect(lines.join(), isNot(contains('secret')));
  });

  test('failure locations classify a failed cast as a type error', () {
    final Object? missing = <String, Object?>{}['absent'];
    try {
      expect(missing as String, isA<String>());
    } on TypeError catch (error, trace) {
      RuntimeDiagnostics.failureLocation(
        RuntimeDiagFailureStage.unitBody,
        error,
        trace,
      );
    }

    final result = record(lines.single);
    expect(result, containsPair('error', 'type'));
    expect(result, containsPair('error_type', '_TypeError'));
  });

  test(
    'closed vocabulary and hash-only refs reject sensitive raw text in every field',
    () {
      const secret = '123e4567-e89b-42d3-a456-426614174000';
      const token = 'eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJzeW50aGV0aWMifQ.signature';
      const path = '/data/user/0/fixture/databases/community.db';
      for (final canary in [
        secret,
        token,
        path,
        'account-canary@example.invalid',
      ]) {
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.authTransition,
          RuntimeDiagStage.tBegin,
          code: canary,
          target: canary,
          phase: canary,
          unit: canary,
          method: canary,
          operation: canary,
          db: canary,
          handle: canary,
          parent: canary,
          request: canary,
          ledger: canary,
          process: canary,
          engine: canary,
          error: PlatformException(
            code: canary,
            message: '$canary $path $token',
            details: canary,
          ),
        );
        expect(lines.last, isNot(contains(canary)));
        final row = record(lines.last);
        expect(row['stage'], 'T_begin');
        expect(row['code'], 'other');
        expect(row['target'], 'other');
        expect(row['error'], 'platform');
        for (final entry in row.entries.where((e) => e.key.endsWith('_ref'))) {
          expect(entry.value, matches(r'^h:[0-9a-f]{16}$'));
        }
      }
      final output = lines.join('\n');
      expect(
        RegExp(
          r'\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b',
        ).hasMatch(output),
        isFalse,
      );
      expect(RegExp(r'\beyJ[\w-]+\.[\w-]+\.[\w-]+').hasMatch(output), isFalse);
      expect(
        RegExp(r'/(?:data|home|storage|sdcard|tmp)/').hasMatch(output),
        isFalse,
      );
      expect(RegExp(r'[\w.+-]+@[\w.-]+\.[a-z]+').hasMatch(output), isFalse);
    },
  );

  test(
    'fixed-size refs are stable; isolate sequence and channel IDs preserve ordering',
    () {
      for (final stage in [RuntimeDiagStage.call, RuntimeDiagStage.reply]) {
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.channel,
          stage,
          channel: RuntimeDiagChannel.campaignControl,
          call: 42,
          method: 'beginWrite',
          code: 'Granted',
          db: 'db-canary',
          request: 'request-canary',
          grant: stage == RuntimeDiagStage.reply,
          replayed: false,
        );
      }
      final a = record(lines[0]), b = record(lines[1]);
      expect(b['seq'] as int, greaterThan(a['seq'] as int));
      expect(b['source'], a['source']);
      expect(b['pid'], a['pid']);
      expect(b['call'], a['call']);
      expect(b['db_ref'], a['db_ref']);
      expect(b['request_ref'], a['request_ref']);
      expect(b['grant'], isTrue);
      expect(
        RuntimeDiagnostics.nextCall(),
        lessThan(RuntimeDiagnostics.nextCall()),
      );
    },
  );

  test(
    'native snapshot emits only typed recovery counts and hashed identity',
    () {
      RuntimeDiagnostics.nativeSnapshot({
        'health': 'Ready',
        'boundDbUuid': 'db-secret',
        'ledgerEpoch': 'ledger-secret',
        'processEpoch': 'process-secret',
        'engineId': 'engine-secret',
        'lastRecovery': {
          'participants': 3,
          'permits': 2,
          'barriers': 1,
          'token': 'secret',
        },
        'path': '/home/secret',
        'payload': {'token': 'secret'},
      });
      final row = record(lines.single);
      expect(row['event'], 'nativeState');
      expect(row['participants'], 3);
      expect(row['permits'], 2);
      expect(row['barriers'], 1);
      expect(lines.single, isNot(contains('secret')));
      lines.clear();
      RuntimeDiagnostics.nativeSnapshot({
        'lastRecovery': {
          'participants': -1,
          'permits': 'secret',
          'barriers': true,
        },
      });
      expect(record(lines.single).keys, isNot(contains('participants')));
      expect(record(lines.single).keys, isNot(contains('permits')));
      expect(record(lines.single).keys, isNot(contains('barriers')));
    },
  );

  test(
    'poison exception/map and failing sink never escape the observation boundary',
    () {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.authInstall,
        RuntimeDiagStage.error,
        error: _Poison(),
      );
      expect(record(lines.single)['error'], 'other');
      RuntimeDiagnostics.nativeSnapshot(_PoisonMap());
      RuntimeDiagnostics.workerReady(1, _PoisonMap());
      RuntimeDiagnostics.control(
        RuntimeDiagStage.call,
        2,
        'status',
        _PoisonMap(),
      );
      RuntimeDiagnostics.sink = (_) => throw _Poison();
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.authInstall,
        RuntimeDiagStage.start,
      );
      RuntimeDiagnostics.enabled = false;
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.authInstall,
        RuntimeDiagStage.error,
        error: _Poison(),
      );
      expect(lines, hasLength(1));
    },
  );

  test(
    'default stdout path uses one release-visible payload tag; disabled means no output',
    () {
      RuntimeDiagnostics.sink = null;
      runZoned(
        () {
          RuntimeDiagnostics.emit(
            RuntimeDiagEvent.authInstall,
            RuntimeDiagStage.start,
          );
          RuntimeDiagnostics.enabled = false;
          RuntimeDiagnostics.emit(
            RuntimeDiagEvent.authInstall,
            RuntimeDiagStage.start,
          );
        },
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => lines.add(line),
        ),
      );
      expect(lines, hasLength(1));
      expect(lines.single, startsWith('SR_U2 {'));
      expect(record(lines.single)['event'], 'authInstall');
    },
  );

  test('auth startup reports only known prefixed bootstrap refusals', () {
    const privateCode = 'bootstrap_/data/private';
    for (final event in [RuntimeDiagEvent.authInstall, RuntimeDiagEvent.authRecovery]) {
      RuntimeDiagnostics.emit(event, RuntimeDiagStage.error,
        code: 'bootstrap_legacy_read_malformed');
      RuntimeDiagnostics.emit(event, RuntimeDiagStage.error, code: privateCode);
    }
    expect(lines.map((line) => record(line)['code']), [
      'bootstrap_legacy_read_malformed', 'other',
      'bootstrap_legacy_read_malformed', 'other',
    ]);
    expect(lines.join(), isNot(contains(privateCode)));
  });

  test(
    'D124 caller tags: caller/trigger/run on every line inside a scope, run numbers per caller',
    () async {
      final lines = <String>[];
      RuntimeDiagnostics.sink = lines.add;
      addTearDown(() => RuntimeDiagnostics.sink = null);
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.unit,
        RuntimeDiagStage.entered,
        unit: 'U-C.local',
      );
      await RuntimeDiagnostics.scope(
        () async {
          RuntimeDiagnostics.emit(
            RuntimeDiagEvent.unit,
            RuntimeDiagStage.entered,
            unit: 'U-C.local',
          );
          await Future<void>.delayed(Duration.zero);
          await RuntimeDiagnostics.scope(() async {
            // nested without a caller: keeps the outer caller and run, sets only the trigger
            RuntimeDiagnostics.emit(
              RuntimeDiagEvent.unit,
              RuntimeDiagStage.ended,
              unit: 'U-C.local',
            );
          }, trigger: 'legacy_scan');
        },
        caller: 'auth_business',
        trigger: 'install',
      );
      await RuntimeDiagnostics.scope(() async {
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.unit,
          RuntimeDiagStage.entered,
          unit: 'U-C.local',
        );
      }, caller: 'auth_business');
      await RuntimeDiagnostics.scope(
        () async {
          RuntimeDiagnostics.emit(
            RuntimeDiagEvent.unit,
            RuntimeDiagStage.entered,
            unit: 'U-N',
          );
        },
        caller: 'slice',
        trigger: 'not-in-the-vocabulary',
      );
      Map<String, Object?> rec(int i) =>
          jsonDecode(lines[i].substring('SR_U2 '.length))
              as Map<String, Object?>;
      expect(
        rec(0).containsKey('caller'),
        isFalse,
        reason: 'outside any scope: untagged (unchanged behavior)',
      );
      expect(rec(1)['caller'], 'auth_business');
      expect(rec(1)['trigger'], 'install');
      final run1 = rec(1)['run'] as int;
      expect(rec(2)['caller'], 'auth_business');
      expect(rec(2)['trigger'], 'legacy_scan');
      expect(rec(2)['run'], run1);
      expect(rec(3)['caller'], 'auth_business');
      expect(rec(3)['trigger'], 'other');
      expect(rec(3)['run'], run1 + 1, reason: 'a new scope is a new run');
      expect(rec(4)['caller'], 'slice');
      expect(rec(4)['trigger'], 'other');
      expect(
        rec(4).containsKey('trigger_ref'),
        isTrue,
        reason: 'unknown text is a hash, never raw',
      );
      expect(lines.join(), isNot(contains('not-in-the-vocabulary')));
    },
  );
  test(
    'worker facts accept only closed reasons and numeric facts, never queue identity',
    () {
      RuntimeDiagnostics.backgroundCheck('raw-sensitive-account-token');
      expect(lines, isEmpty);
      RuntimeDiagnostics.backgroundCheck(
        'http_error',
        actualHttp: false,
        httpStatus: 503,
        failures: 2,
        lastSuccessAgeSeconds: 60,
        pendingBefore: 3,
        pendingAfter: 3,
      );
      final value = record(lines.single);
      expect(value['event'], RuntimeDiagEvent.backgroundCheck.name);
      expect(value['actual_http'], false);
      expect(
        value.keys.toSet().difference({
          'v',
          'pid',
          'source',
          'seq',
          'event',
          'reason',
          'actual_http',
          'http_status',
          'failures',
          'last_success_age_s',
          'pending_before',
          'pending_after',
        }),
        isEmpty,
      );
      expect(value.containsKey('scope'), false);
      expect(value.containsKey('owner'), false);
      expect(lines.single, isNot(contains('raw-sensitive')));
    },
  );

  test(
    'a db_unverified authority read after a successful sharing check is workerAuthority',
    () async {
      final progress = UploadProgress(now: () => DateTime.utc(2026, 1, 2));
      await expectLater(
        RuntimeDiagnostics.traceUploadRun(progress, 'manual', () async {
          await RuntimeDiagnostics.uploadStep(
            UploadStep.sharingCheck,
            () async => true,
          );
          await RuntimeDiagnostics.uploadStep(
            UploadStep.workerAuthority,
            () async => throw const AuthFenceWait('db_unverified'),
          );
        }),
        throwsA(isA<AuthFenceWait>()),
      );
      final end = record(
        lines.lastWhere(
          (line) =>
              line.contains('"event":"uploadRun"') &&
              line.contains('"stage":"ended"'),
        ),
      );
      expect(end['outcome'], 'exception');
      expect(end['reason'], 'auth_fence_wait');
      expect(end['failed_step'], 'workerAuthority');
      expect(end['failed_step'], isNot('sharingCheck'));
    },
  );

  group('Q8 storage wait diagnostics', () {
    test('a storage wait keeps the original failure, cause and back-off', () {
      const wait = V3StorageWait(
        original: 'normal_admission_busy',
        cause: 'db_unverified',
        retryAfter: Duration(seconds: 47),
      );
      expect(wait.code, 'storage_wait');
      expect(wait.retryable, isTrue);
      expect(wait.original, 'normal_admission_busy');
      expect(wait.cause, 'db_unverified');
      expect(wait.retryAfter, const Duration(seconds: 47));
      expect(RuntimeDiagnostics.uploadErrorCode(wait), 'storage_wait');
      const defaultWait = V3StorageWait();
      expect(defaultWait.retryAfter, const Duration(seconds: 30));
    });

    test('a V3 failure is never classified as an attestation exchange', () {
      expect(
        RuntimeDiagnostics.uploadErrorCode(
          const V3Failure('normal_admission_busy', retryable: true),
        ),
        'normal_admission_busy',
      );
      expect(
        RuntimeDiagnostics.uploadErrorCode(
          const V3Failure('ingest_stopped', retryable: false),
        ),
        'v3_failure',
      );
      expect(
        RuntimeDiagnostics.uploadErrorCode(
          const AuthFenceWait('db_unverified'),
        ),
        'db_unverified',
      );
      expect(
        RuntimeDiagnostics.uploadErrorCode(
          const AttestationExchangeFailure(
            'attestation_failed',
            retryable: false,
          ),
        ),
        'attestation_exchange',
      );
    });

    test('the v3 storage codes are stall reasons without widening share-start',
        () {
      for (final code in [
        'storage_wait',
        'normal_writer_closed',
        'cloud_cooldown',
      ]) {
        expect(RuntimeDiagnostics.knownShareStartCode(code), isNull);
      }
      RuntimeDiagnostics.resetUploadStallsForTest();
      RuntimeDiagnostics.uploadStall(
        UploadStallPhase.v3Execution,
        code: 'storage_wait',
      );
      expect(record(lines.single)['code'], 'storage_wait');
    });

    test('a failed retry write logs one closed storage-wait detail record', () {
      RuntimeDiagnostics.resetUploadStallsForTest();
      const wait = V3StorageWait(
        original: 'normal_admission_busy',
        cause: 'db_unverified',
      );
      void stall() => RuntimeDiagnostics.uploadStall(
        UploadStallPhase.v3Execution,
        code: wait.code,
        error: wait,
        originalCode: wait.original,
        causeCode: wait.cause,
      );
      stall();
      final row = record(lines.single);
      expect(row['event'], 'uploadStall');
      expect(row['phase'], 'v3Execution');
      expect(row['code'], 'storage_wait');
      expect(row['error'], 'storage_wait');
      expect(row['original'], 'normal_admission_busy');
      expect(row['cause'], 'db_unverified');
      expect(row['error'], isNot('attestation_exchange'));
      expect(row.containsKey('original_ref'), isFalse);
      expect(row.containsKey('cause_ref'), isFalse);
      // The existing 30s per-phase suppression still applies.
      stall();
      expect(lines, hasLength(1));
    });

    test('unknown detail codes close to other without refs', () {
      RuntimeDiagnostics.resetUploadStallsForTest();
      RuntimeDiagnostics.uploadStall(
        UploadStallPhase.v3Execution,
        code: 'storage_wait',
        originalCode: 'raw-user-text',
        causeCode: 'another-user-text',
      );
      final row = record(lines.single);
      expect(row['original'], 'other');
      expect(row['cause'], 'other');
      expect(row.containsKey('original_ref'), isFalse);
      expect(row.containsKey('cause_ref'), isFalse);
      expect(lines.single, isNot(contains('raw-user-text')));
    });

    test('the upload run summary keeps storage_wait as its reason', () async {
      RuntimeDiagnostics.resetUploadStallsForTest();
      final progress = UploadProgress(now: () => DateTime.utc(2026, 1, 2));
      await expectLater(
        RuntimeDiagnostics.traceUploadRun(progress, 'manual', () async {
          throw const V3StorageWait(
            original: 'normal_admission_busy',
            cause: 'db_unverified',
          );
        }),
        throwsA(isA<V3StorageWait>()),
      );
      final end = record(
        lines.lastWhere((line) => line.contains('"stage":"ended"')),
      );
      expect(end['event'], 'uploadRun');
      expect(end['outcome'], 'exception');
      expect(end['reason'], 'storage_wait');
      expect(end['reason'], isNot('other'));
      expect(end['reason'], isNot('attestation_exchange'));
    });
  });

  group('RecentFailureBuffer', () {
    test('time/step/code 한 줄로 합치고 같은 항목은 건수를 센다', () {
      RecentFailureBuffer.clock = () => DateTime(2026, 12, 9, 10, 30, 45);
      final item = {
        'event': 'uploadStall',
        'stage': 'error',
        'phase': 'preflight',
        'code': 'timeout',
      };
      RecentFailureBuffer.record(item);
      RecentFailureBuffer.record(item);
      expect(
        RecentFailureBuffer.summary(),
        '- 2026-12-09 10:30 | uploadStall/preflight | code=timeout (2건)',
      );
    });

    test('최근 5종만 최신순으로 남긴다', () {
      var minute = 0;
      RecentFailureBuffer.clock = () => DateTime(2026, 12, 9, 10, minute++);
      for (var i = 0; i < 7; i++) {
        RecentFailureBuffer.record({
          'event': 'uploadStall',
          'stage': 'error',
          'phase': 'preflight',
          'code': 'code$i',
        });
      }
      final summary = RecentFailureBuffer.summary().split('\n');
      expect(summary, hasLength(5));
      expect(summary.first, contains('code=code6'));
      expect(summary.last, contains('code=code2'));
    });

    test('failureLocation 은 file:line 만 덧붙인다', () {
      RecentFailureBuffer.clock = () => DateTime(2026, 12, 9, 10, 30);
      RecentFailureBuffer.record({
        'event': 'failureLocation',
        'stage': 'upload',
        'error': 'other',
        'file': 'upload_run.dart',
        'line': 58,
      });
      expect(
        RecentFailureBuffer.summary(),
        '- 2026-12-09 10:30 | failureLocation/upload | code=other | upload_run.dart:58 (1건)',
      );
    });

    test('예외 메시지·신고번호·차량번호·아이디·토큰은 요약에 들어가지 않는다', () {
      final error = PlatformException(
        code: 'secret-code',
        message: '신고번호 1234567 차량 12가3456 아이디 owner@example.invalid',
        details: {'token': 'secret-token'},
      );
      RuntimeDiagnostics.resetUploadStallsForTest();
      RuntimeDiagnostics.uploadStall(
        UploadStallPhase.preflight,
        code: 'timeout',
        error: error,
      );
      final summary = RecentFailureBuffer.summary();
      expect(summary, contains('uploadStall/preflight'));
      expect(summary, contains('code=timeout'));
      for (final forbidden in [
        '신고번호',
        '1234567',
        '12가3456',
        'owner@example.invalid',
        'secret-token',
        'secret-code',
      ]) {
        expect(summary, isNot(contains(forbidden)));
      }
    });

    test('허용 목록에 없는 코드는 closed 기본값으로 낮춘다', () {
      RuntimeDiagnostics.resetUploadStallsForTest();
      RuntimeDiagnostics.uploadStall(
        UploadStallPhase.preflight,
        code: 'raw-user-text',
      );
      expect(RecentFailureBuffer.summary(), contains('code=blocked'));
      expect(lines.single, isNot(contains('raw-user-text')));
    });
  });
}
