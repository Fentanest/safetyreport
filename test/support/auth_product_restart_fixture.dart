import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'fixture_first_bind.dart';

/// Real Kotlin-host restart fixture for the authprod restart/recovery tests.
///
/// The host is the 497a3ff5 CampaignV2Host built from git objects (no FakeNative,
/// no seeded native state). "Restart" always replaces the real OS process while
/// keeping the same host directory (ledger file), so health returns to Recovering
/// with the bound DB kept and the old capability/identity gone.
///
/// Failure injection never fabricates a successful grant or an expected native
/// result: [failBeforeNative] throws before the host runs, [failAfterNative]
/// loses delivery only after the host has committed, [unknownReply] returns
/// null after the host ran, and [statusReplies] replays canned status shapes
/// (malformed shapes included).
final class AuthProductRestartFixture {
  AuthProductRestartFixture._(this._executable, RestartHostProcess host)
    : _host = host {
    client = CampaignControlClient(invoke, newRequestId: controlV2NewNonce);
  }

  /// Fixture-owned canonical DB UUID. Written to the real store first; never remapped.
  static const dbUuid = '40000000-0000-4000-8000-000000000001';

  final String _executable;
  RestartHostProcess _host;
  late final CampaignControlClient client;

  /// Before-native typed failure injection (bare PlatformException, like the old
  /// _Flaky). Applies to the next [failBeforeNative] matching RPCs.
  int failBeforeNative = 0;
  String? failBusiness;
  String failRpc = 'executeRequest';

  /// After-native delivery loss: the host runs, then delivery is lost.
  int failAfterNative = 0;
  int unknownReply = 0;

  /// bootstrapDbVerified accounting for the lost-verified test.
  int failAfterVerified = 0;
  int verifiedCalls = 0;

  /// Queued raw status replies (null = lost reply, maps may be malformed).
  /// Each entry is applied to the REAL host reply first: the host always runs,
  /// then delivery corrupts the received reply. Fabricating a reply without
  /// calling the host is prohibited.
  final statusReplies =
      <Map<String, Object?>? Function(Map<String, Object?>)>[];

  /// Optional delay before a matching business executeRequest (overlap tests).
  Duration? delay;

  /// Recorded RPCs: {rpc, business, nonce, seq, disposition}.
  final calls = <Map<String, Object?>>[];

  /// nonce -> {business, capability} for every staged business command.
  final staged = <String, Map<String, Object?>>{};

  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) async {
    String? business = _businessOf(method, args);
    if (business == null) {
      final earlyNonce = _nonceOf(method, args);
      if (earlyNonce != null) {
        final entry = staged[earlyNonce];
        if (entry != null) business = entry['business'] as String?;
      }
    }
    final nonce = _nonceOf(method, args);
    if (method == 'status' && statusReplies.isNotEmpty) {
      final corrupt = statusReplies.removeAt(0);
      final real = await _host.invoke(method, args);
      final shaped = corrupt(real!.cast<String, Object?>());
      calls.add({
        'rpc': 'status',
        'business': null,
        'nonce': null,
        'seq': null,
        'disposition': shaped == null ? 'injected-loss' : 'injected-malformed',
      });
      return shaped as Map<Object?, Object?>?;
    }
    if (failBeforeNative > 0 &&
        method == failRpc &&
        (failBusiness == null || business == failBusiness)) {
      failBeforeNative--;
      calls.add({
        'rpc': method,
        'business': business,
        'nonce': nonce,
        'seq': _seqOf(args),
        'disposition': 'failBeforeNative',
      });
      throw PlatformException(code: 'Unavailable');
    }
    Map<Object?, Object?>? reply;
    try {
      reply = await _host.invoke(method, args);
    } catch (error) {
      calls.add({
        'rpc': method,
        'business': business,
        'nonce': nonce,
        'seq': _seqOf(args),
        'disposition': 'host_error:${error.toString().split('(').first}',
      });
      rethrow;
    }
    if (method == 'stageRequest') {
      final command = (args['command'] as Map).cast<String, Object?>();
      final ticket = (args['ticket'] as Map).cast<String, Object?>();
      final b = command['businessMethod'] as String;
      final n = ticket['intentNonce'] as String;
      final payload = (command['payload'] as Map).cast<String, Object?>();
      staged[n] = {
        'business': b,
        'capability': payload['capability'],
        'processEpoch': ticket['processEpoch'],
      };
      if (b == 'bootstrapDbVerified') verifiedCalls++;
      calls.add({
        'rpc': method,
        'business': b,
        'nonce': n,
        'seq': args['expectedNext'],
        'disposition': (reply!['disposition']),
      });
      return reply;
    }
    if (method == 'resolveRequest' ||
        method == 'executeRequest' ||
        method == 'consumeRequest' ||
        method == 'ackRequest') {
      final handle = (args['handle'] as Map?)?.cast<String, Object?>();
      final ticket = (args['ticket'] as Map?)?.cast<String, Object?>();
      final n = (handle?['intentNonce'] ?? ticket?['intentNonce']) as String?;
      String? b = business;
      if (n != null) {
        final entry = staged[n];
        if (entry != null) b = entry['business'] as String?;
      }
      final seq = handle?['seq'];
      if (method == 'executeRequest' &&
          (failBusiness == null || b == failBusiness)) {
        final d = delay;
        if (d != null) await Future<void>.delayed(d);
        if (failAfterVerified > 0 && b == 'bootstrapDbVerified') {
          failAfterVerified--;
          calls.add({
            'rpc': method,
            'business': b,
            'nonce': n,
            'seq': seq,
            'disposition': 'failAfterVerified',
          });
          throw StateError('test_delivery_lost_after_native_commit');
        }
        if (failAfterNative > 0) {
          failAfterNative--;
          calls.add({
            'rpc': method,
            'business': b,
            'nonce': n,
            'seq': seq,
            'disposition': 'failAfterNative',
          });
          throw StateError('test_delivery_lost_after_native_commit');
        }
        if (unknownReply > 0) {
          unknownReply--;
          calls.add({
            'rpc': method,
            'business': b,
            'nonce': n,
            'seq': seq,
            'disposition': 'unknownReply',
          });
          return null;
        }
      }
      final disposition = reply == null
          ? 'missing'
          : (reply['disposition'] ?? reply['code']);
      calls.add({
        'rpc': method,
        'business': b,
        'nonce': n,
        'seq': seq,
        'disposition': disposition,
      });
      return reply;
    }
    return reply;
  }

  String? _businessOf(String method, Map<String, Object?> args) {
    if (method == 'stageRequest') {
      return (args['command'] as Map)['businessMethod'] as String?;
    }
    return null;
  }

  String? _nonceOf(String method, Map<String, Object?> args) {
    if (method == 'stageRequest') {
      return ((args['ticket'] as Map)['intentNonce']) as String?;
    }
    final handle = args['handle'];
    if (handle is Map) return handle['intentNonce'] as String?;
    final ticket = args['ticket'];
    if (ticket is Map) return ticket['intentNonce'] as String?;
    return null;
  }

  Object? _seqOf(Map<String, Object?> args) {
    final handle = args['handle'];
    if (handle is Map) return handle['seq'];
    return null;
  }

  /// Recorded calls for one business RPC (e.g. executeRequest/bootstrapActualEnd).
  List<Map<String, Object?>> callsFor(String rpc, String business) => [
    for (final c in calls)
      if (c['rpc'] == rpc && c['business'] == business) c,
  ];

  /// Distinct staged intent nonces for one business method.
  Set<String> noncesFor(String business) => {
    for (final c in calls)
      if (c['business'] == business && c['nonce'] is String)
        c['nonce'] as String,
  };

  /// Real OS process replacement on the same host directory.
  Future<void> restartHostProcess() async {
    final directory = _host.directory;
    await _host.kill();
    _host = await RestartHostProcess.attach(_executable, directory);
  }

  static Future<AuthProductRestartFixture> create({
    bool androidChannel = false,
    String database = dbUuid,
    bool bind = true,
  }) async {
    final executable = Platform.environment[
      androidChannel ? 'SR_CONTROL_RECOVERY_HOST' : 'SR_CONTROL_V2_HOST'
    ];
    if (executable == null || !File(executable).existsSync()) {
      throw StateError('actual_native_host_required');
    }
    final fixture = AuthProductRestartFixture._(
      executable,
      await RestartHostProcess.start(executable),
    );
    if (!bind) return fixture;
    try {
      final result = await AuthControlBootstrap(
        firstBind: FixtureFirstBind(),
        client: fixture.client,
        bootstrapDb: () async => database,
        newId: controlV2NewNonce,
      ).run(endCapabilityOnFailure: true);
      if (result.status != ControlBootstrapStatus.ran) {
        throw StateError('existing_fixture_db_not_verified');
      }
      return fixture;
    } catch (_) {
      await fixture.dispose();
      rethrow;
    }
  }

  Future<void> dispose() => _host.close();

  /// Direct host ops (new_session/use_session/snapshot) for session tests.
  Future<Map<String, Object?>> hostCommand(Map<String, Object?> input) =>
      _host.command(input);
}

/// Minimal JSON-lines adapter to the actual Kotlin host process. Owns its
/// directory so a restart can replace the OS process on the same ledger file.
final class RestartHostProcess {
  RestartHostProcess._(this.process, this.directory, this._javaTmp) {
    _lines = StreamIterator(
      process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    _errors = process.stderr.drain<void>();
  }

  final Process process;
  final Directory directory;
  final Directory _javaTmp;
  late final StreamIterator<String> _lines;
  late final Future<void> _errors;
  Future<void> _tail = Future<void>.value();
  Future<void>? _javaTmpCleanup;

  static Future<RestartHostProcess> start(String executable) async {
    final directory = await Directory.systemTemp.createTemp('dart-restart-v2-');
    try {
      return await attach(executable, directory);
    } catch (_) {
      await directory.delete(recursive: true);
      rethrow;
    }
  }

  static Future<RestartHostProcess> attach(
    String executable,
    Directory directory,
  ) async {
    // Keep each JVM's scratch beside the Python and Kotlin process-cut
    // fixtures. The ledger directory must survive replacement of the JVM.
    final owner = Directory(
      '${Directory.current.path}/.agent-runs/child-jvm-tmp',
    );
    await owner.create(recursive: true);
    final javaTmp = await owner.createTemp('jvm-tmp-');
    try {
      final inherited = Platform.environment['JAVA_TOOL_OPTIONS'];
      final path = javaTmp.path.replaceAll("'", "'\"'\"'");
      final options = [
        if (inherited != null && inherited.isNotEmpty) inherited,
        "-Djava.io.tmpdir='$path'",
      ].join(' ');
      final process = await Process.start(
        executable,
        [directory.path],
        environment: {'JAVA_TOOL_OPTIONS': options},
      );
      return RestartHostProcess._(process, directory, javaTmp);
    } catch (_) {
      await javaTmp.delete(recursive: true);
      rethrow;
    }
  }

  Future<void> _removeJavaTmpAfterExit() =>
      _javaTmpCleanup ??= process.exitCode.then((_) async {
        await _javaTmp.delete(recursive: true);
      });

  /// Kill the JVM abruptly and preserve its ledger for the replacement process.
  Future<void> kill() async {
    process.kill(ProcessSignal.sigkill);
    try {
      await process.exitCode;
      await _lines.cancel();
      await _errors;
    } finally {
      await _removeJavaTmpAfterExit();
    }
  }

  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) async {
    return command({'method': method, 'args': args});
  }

  Future<Map<String, Object?>> command(Map<String, Object?> input) {
    final before = _tail;
    final finished = Completer<void>();
    _tail = finished.future;
    return () async {
      await before;
      try {
        process.stdin.writeln(jsonEncode(input));
        await process.stdin.flush();
        if (!await _lines.moveNext()) throw StateError('native_host_closed');
        final response = jsonDecode(_lines.current);
        if (response is! Map || response.keys.any((k) => k is! String)) {
          throw StateError('native_host_invalid_reply');
        }
        return response.cast<String, Object?>();
      } finally {
        finished.complete();
      }
    }();
  }

  Future<void> close() async {
    try {
      await _tail;
      await process.stdin.close();
      final exit = await process.exitCode;
      await _lines.cancel();
      await _errors;
      await directory.delete(recursive: true);
      if (exit != 0) throw StateError('native_host_failed_$exit');
    } finally {
      await _removeJavaTmpAfterExit();
    }
  }
}
