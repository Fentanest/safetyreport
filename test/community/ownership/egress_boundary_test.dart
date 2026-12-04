// D95 §7/§8: structure + runtime evidence that community requests reach the raw
// sink ONLY through OwnershipEgress.commitNow (a CommitPermit), and that the
// publication fence / budget behave as specified.
//
// The structural check pins the exact set of files and
// counts of direct send/post/client-construction sites, so a NEW site (or a
// removed one) fails until it is classified here; it does not prove tear-off or
// dynamic-delegate paths. The runtime spy part does exercise the real adapters.
// ignore_for_file: avoid_print
import 'dart:async';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter/services.dart';
import 'package:safetyreport/community/ownership/applied_view.dart';
import 'package:safetyreport/community/ownership/send_coordinator.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3SourceKey;

/// Spy sink: `send` is entered SYNCHRONOUSLY by the egress, so the permit that
/// is active at that instant is observable (MockClient defers its handler).
class SpySink extends http.BaseClient {
  SpySink(this.seen, [this.reply]);
  final List<CommitPermit?> seen;
  final Future<http.Response> Function()? reply;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    // (the synchronous prefix of an async function runs at call time)
    seen.add(OwnershipEgress.debugActivePermit);
    final r = await (reply?.call() ?? Future.value(http.Response('{}', 200)));
    return http.StreamedResponse(Stream.value(r.bodyBytes), r.statusCode);
  }
}

class _RecoveryArguments extends RecursiveAstVisitor<void> {
  bool found = false;

  @override
  void visitNamedExpression(NamedExpression node) {
    if (node.parent is ArgumentList && node.name.label.name == 'recovery') {
      found = true;
    }
    super.visitNamedExpression(node);
  }
}

bool _hasRecoveryArgument(String source) {
  final visitor = _RecoveryArguments();
  parseString(content: source, throwIfDiagnostics: false).unit.accept(visitor);
  return visitor.found;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  OwnershipEgress.debugRecordSubmissions = true;
  // D95 §7 + D100-3 structure scan (source scan; see the header note).
  Iterable<File> productionFiles() => [
    for (final e in Directory('lib/community').listSync(recursive: true))
      if (e is File && e.path.endsWith('.dart')) e,
    File('lib/services/community_auth_service.dart'),
  ];
  String code(File f) =>
      f.readAsStringSync().replaceAll(RegExp(r'//[^\n]*'), '');

  test(
    'structure: every direct send/post/client-construction site is classified',
    () {
      final counts = <String, int>{};
      for (final f in productionFiles()) {
        final src = code(f);
        final n =
            RegExp(r'\.(?:send|post)\(').allMatches(src).length +
            RegExp(r'http\.Client\(\)').allMatches(src).length +
            RegExp(r'CloudHttpClient\(').allMatches(src).length;
        if (n > 0) counts[f.path] = n;
      }
      // path -> (count, class). Classes:
      //  SINK     the one raw sink (CommitPermit required)
      //  DOMAIN   calls V3Api.post -> V3Http -> egress (no raw client)
      //  FACTORY  `?? http.Client()` / construction of the raw client that is
      //           handed ONLY to OwnershipEgress (sendViaEgress / V3Http sink)
      //  TEST     test-only wrapper (@visibleForTesting), nothing in lib builds it
      //  OUT      not a community-ingest/account/auth request (diagnostics,
      //           progress reporters, local attestation spike)
      const expected = <String, (int, String)>{
        'lib/community/ownership/send_coordinator.dart': (1, 'SINK'),
        'lib/community/v3/upload.dart': (2, 'DOMAIN'),
        'lib/community/v3/binding_recovery.dart': (
          2,
          'DOMAIN exact receipt/request recovery',
        ),
        'lib/community/v3/upload_gate.dart': (1, 'DOMAIN'),
        'lib/community/v3/normal_superseded_recovery.dart': (
          2,
          'DOMAIN superseded report-state/receipt recovery',
        ),
        'lib/community/v3/app_runtime.dart': (1, 'FACTORY'),
        'lib/community/attestation/takeover_proof.dart': (1, 'FACTORY'),
        // status source: `?? http.Client()` handed only to CommunityAccountClient -> egress
        'lib/community/upload/community_uploader.dart': (2, 'FACTORY'),
        'lib/community/upload/community_ingest_client.dart': (1, 'FACTORY'),
        'lib/community/gate/community_account_client.dart': (1, 'FACTORY'),
        'lib/services/community_auth_service.dart': (1, 'FACTORY'),
        'lib/community/cloud_availability.dart': (4, 'TEST wrapper'),
        'lib/community/diagnostics/diagnostics_delivery.dart': (2, 'OUT'),
        'lib/community/report/progress_reporter.dart': (1, 'OUT'),
        'lib/community/report/setup_progress_reporter.dart': (1, 'OUT'),
        'lib/community/attestation/local_spike_harness.dart': (1, 'OUT'),
        // SendPort.send(null): same-app isolate signal that tells the open upload
        // panel to reload the stored attestation reason. No network request.
        'lib/community/attestation/attestation_issue.dart': (
          1,
          'OUT isolate signal (SendPort), not a network send',
        ),
      };
      expect(counts, {for (final e in expected.entries) e.key: e.value.$1});
    },
  );

  test('D100-3: no tear-off of send/post anywhere in production code', () {
    // `x.send,` / `x.post;` / `x.send)` (a method reference) hides a call site
    // from the call-site scan above.
    final tearOffs = <String>[];
    for (final f in productionFiles()) {
      final src = code(f);
      for (final m in RegExp(
        r'\.(?:send|post|postUrl|postEnvelopeBytes)\b(?!\s*[(<])',
      ).allMatches(src)) {
        tearOffs.add(
          '${f.path}: ...${src.substring(m.start, (m.end + 12).clamp(0, src.length))}',
        );
      }
    }
    expect(tearOffs, isEmpty);
  });

  test(
    'D100-3: the raw client is private to the egress; CloudHttpClient is never built in lib',
    () {
      final sc = code(File('lib/community/ownership/send_coordinator.dart'));
      expect(sc.contains('http.Client _sink'), isTrue);
      expect(
        RegExp(
          r'(?:http\.)?(?:Client|BaseClient)\??\s+get\s+[a-z]',
        ).hasMatch(sc),
        isFalse,
        reason:
            'OwnershipEgress must not expose its raw client through a getter',
      );
      for (final f in productionFiles()) {
        if (f.path.endsWith('cloud_availability.dart')) continue;
        expect(code(f).contains('CloudHttpClient('), isFalse, reason: f.path);
      }
      expect(
        RegExp(
          r'http\.Client\??\s+get\s+[a-z]',
        ).hasMatch(code(File('lib/community/ownership/egress_http.dart'))),
        isFalse,
      );
    },
  );

  test('recovery argument check distinguishes a record field from a call', () {
    expect(
      _hasRecoveryArgument('final evidence = (recovery: true,);'),
      isFalse,
    );
    expect(
      _hasRecoveryArgument('final packet = FrozenPacket(recovery: true);'),
      isTrue,
    );
  });

  test(
    'EM-P3-B: public raw http client holders are pinned; V3Http/challenge hold none',
    () {
      final pat = RegExp(
        r'final\s+(?:http\.)?\b(?:Client|BaseClient)\??\s+(?!_)\w+|\b(?:http\.)?(?:Client|BaseClient)\??\s+get\s+(?!_)\w+',
      );
      final found = <String, int>{};
      for (final f in productionFiles()) {
        final n = pat.allMatches(code(f)).length;
        if (n > 0) found[f.path] = n;
      }
      // Classes: TEST (cloud wrapper / counting wrapper kept for tests),
      // OUT (diagnostics, attestation spike), FACTORY (runtime that owns the
      // client it hands to V3Http). A new public raw-client field/getter anywhere
      // else (e.g. on V3Http or ChallengeHttpTransport) fails this scan.
      expect(
        found.keys.toSet().intersection({
          'lib/community/v3/client.dart',
          'lib/community/challenge/challenge_http.dart',
          'lib/community/ownership/send_coordinator.dart',
          'lib/community/ownership/egress_http.dart',
          'lib/community/gate/community_account_client.dart',
          'lib/community/upload/community_ingest_client.dart',
          'lib/services/community_auth_service.dart',
        }),
        isEmpty,
      );
      expect(found, {
        'lib/community/cloud_availability.dart': 1,
        'lib/community/diagnostics/diagnostics_delivery.dart': 1,
        'lib/community/attestation/local_spike_harness.dart': 1,
        'lib/community/v3/app_runtime.dart': 1,
        // private `http.Client Function()? _openClient` seam (the regex sees the type name)
      });
    },
  );

  test(
    'EM-P3-B: authority constructors are reachable only from their owners',
    () {
      // (pattern) -> files allowed to contain it in production code
      final allowed = <RegExp, Set<String>>{
        RegExp(r'AppliedView\.issue\('): {
          'lib/community/ownership/applied_view.dart',
          'lib/community/ownership/upload_gate.dart',
        },
        RegExp(r'\bOwnershipReady\('): {
          'lib/community/ownership/send_coordinator.dart', // a `case` pattern, no construction
          'lib/community/ownership/applied_view.dart',
          'lib/community/ownership/upload_gate.dart',
        },
        RegExp(r'\bOwnershipEgress\('): {
          'lib/community/ownership/send_coordinator.dart',
          'lib/community/ownership/egress_http.dart',
          'lib/community/v3/client.dart',
        },
        RegExp(r'\bFrozenPacket\('): {
          'lib/community/ownership/send_coordinator.dart',
          'lib/community/v3/client.dart',
          'lib/community/challenge/challenge_http.dart',
          'lib/community/gate/community_account_client.dart',
          'lib/community/upload/community_ingest_client.dart',
          'lib/services/community_auth_service.dart',
        },
      };
      const recoveryOwners = {
        'lib/community/ownership/send_coordinator.dart',
        'lib/community/challenge/challenge_http.dart',
      };
      final offenders = <String>[];
      for (final f in productionFiles()) {
        final fullSource = f.readAsStringSync();
        if (!recoveryOwners.contains(f.path) &&
            fullSource.contains('recovery:') &&
            _hasRecoveryArgument(fullSource)) {
          offenders.add('${f.path}: recovery argument');
        }
        final src = code(f);
        for (final e in allowed.entries) {
          if (e.key.hasMatch(src) && !e.value.contains(f.path)) {
            offenders.add('${f.path}: ${e.key.pattern}');
          }
        }
      }
      expect(offenders, isEmpty);
    },
  );

  test(
    'EM-P3-A: the submission log records nothing unless a test enables it',
    () async {
      OwnershipEgress.debugRecordSubmissions = false;
      addTearDown(() => OwnershipEgress.debugRecordSubmissions = true);
      final before = OwnershipEgress.debugSubmitted.length;
      final seen = <CommitPermit?>[];
      final egress = OwnershipEgress(
        sink: SpySink(seen),
        origin: 'https://x.invalid',
        publicKey: 'p',
      );
      for (var i = 0; i < 5; i++) {
        final p = FrozenPacket(
          kind: EgressKind.readControl,
          route: 'community-account/status',
          body: const {'protocol': 1},
        );
        await (await egress.submit(
          p,
          await egress.prepareAttempt(
            p,
            current: () async => true,
            token: ({rejected}) async => 't',
          ),
        )).response;
      }
      expect(seen, hasLength(5), reason: 'the sink still saw every permit');
      expect(
        OwnershipEgress.debugSubmitted.length,
        before,
        reason: 'no unbounded production log',
      );
    },
  );

  test(
    'registry is closed: unknown routes are refused, every route is classified',
    () {
      expect(RoutePolicy.classify('community-ingest-v3/unknown'), isNull);
      expect(RoutePolicy.classify('community-ingest-v3/'), isNull);
      for (final r in RoutePolicy.registeredRoutes) {
        expect(RoutePolicy.classify(r), isNotNull, reason: r);
      }
      expect(
        RoutePolicy.classify(
          'community-ingest-v3/challenge/11111111-1111-4111-8111-111111111111/received',
        ),
        EgressKind.received,
      );
      expect(
        RoutePolicy.classify('community-ingest-v3/challenge/x/received'),
        isNull,
      );
    },
  );

  AppliedView view({
    String acr = '9',
    Set<String> excluded = const {},
    DateTime? deadline,
  }) => AppliedView.issue(
    owner: 'o',
    dbIncarnation: 'db',
    loginInstance: 'l',
    accountControlRevision: acr,
    snapshotRevision: '1',
    excluded: excluded,
    owed: const {},
    validityDeadline:
        deadline ?? DateTime.now().toUtc().add(const Duration(hours: 1)),
  );

  Future<(OwnershipEgress, List<CommitPermit?>)> spyEgress({
    OwnershipReadiness Function()? readiness,
    SendBudget? budget,
    Future<void> Function()? onSinkEntered,
  }) async {
    final seen = <CommitPermit?>[];
    final egress = OwnershipEgress(
      sink: SpySink(seen),
      origin: 'https://x.invalid',
      publicKey: 'p',
      readiness: () async => (readiness ?? () => OwnershipReady(view()))(),
      fenceKey: 'spy-${DateTime.now().microsecondsSinceEpoch}',
      budget: budget,
    );
    return (egress, seen);
  }

  FrozenPacket envelope({String acr = '9', String src = 'r'}) => FrozenPacket(
    kind: EgressKind.v3Envelope,
    route: 'community-ingest-v3',
    body: {
      'request_id': 'q',
      'account_control_revision': acr,
      'events': [
        {'source_report_id': src},
      ],
    },
    compressed: true,
  );

  Future<PreparedAttempt> prep(OwnershipEgress e, FrozenPacket p) =>
      e.prepareAttempt(
        p,
        current: () async => true,
        token: ({rejected}) async => 't',
      );

  test(
    'every raw entry carries a one-use CommitPermit; spy count == submissions',
    () async {
      final (egress, seen) = await spyEgress();
      final before = OwnershipEgress.debugSubmitted.length;
      for (final route in [
        ('community-ingest-v3', EgressKind.v3Envelope),
        ('community-ingest-v3/campaign/manifest', EgressKind.manifestPage),
        (
          'community-ingest-v3/campaign/manifest/commit',
          EgressKind.manifestCommit,
        ),
        ('community-ingest-v3/campaign/reconcile', EgressKind.reconcile),
        ('community-ingest', EgressKind.v2Raw),
        ('community-account/status', EgressKind.readControl),
        ('community-ingest-v3/ownership-status', EgressKind.readControl),
        ('community-ingest-v3/attestation/nonce', EgressKind.authPrep),
      ]) {
        final p = FrozenPacket(
          kind: route.$2,
          route: route.$1,
          body: {'account_control_revision': '9', 'events': const []},
        );
        await (await egress.submit(p, await prep(egress, p))).response;
      }
      expect(seen, hasLength(8));
      expect(seen.every((p) => p != null), isTrue);
      expect(OwnershipEgress.debugSubmitted.length - before, 8);
      expect(OwnershipEgress.debugActivePermit, isNull);
    },
  );

  test(
    'commitNow is synchronous: a refused packet never reaches the sink',
    () async {
      final (egress, seen) = await spyEgress(
        readiness: () => OwnershipReady(view(excluded: {'x'})),
      );
      // excluded source: held
      var p = envelope(src: 'never-hashed-as-null');
      // a different key is not held; an unusable id IS held (no 'null' hashing)
      p = FrozenPacket(
        kind: EgressKind.v3Envelope,
        route: 'community-ingest-v3',
        body: {
          'account_control_revision': '9',
          'events': [<String, Object?>{}],
        },
      );
      await expectLater(
        egress.submit(p, await prep(egress, p)),
        throwsA(
          isA<V3Failure>().having((e) => e.code, 'code', 'ownership_blocked'),
        ),
      );
      expect(seen, isEmpty);
    },
  );

  test(
    'ACR / stamp mismatch => NeedsRebuild, never patched, never sent',
    () async {
      final (egress, seen) = await spyEgress();
      final p = envelope(acr: '8');
      await expectLater(
        egress.submit(p, await prep(egress, p)),
        throwsA(
          isA<V3Failure>().having(
            (e) => e.code,
            'code',
            'ownership_rebuild_required',
          ),
        ),
      );
      final stale = FrozenPacket(
        kind: EgressKind.v3Envelope,
        route: 'community-ingest-v3',
        body: {'account_control_revision': '9', 'events': const []},
        preparationStamp: 'old-stamp',
      );
      await expectLater(
        egress.submit(stale, await prep(egress, stale)),
        throwsA(isA<V3Failure>()),
      );
      expect(seen, isEmpty);
    },
  );

  test(
    'Unknown / RefreshRequired / Blocked / expired view hold fresh mutations',
    () async {
      for (final r in <OwnershipReadiness>[
        const OwnershipUnknown('x'),
        const OwnershipRefreshRequired('x'),
        const OwnershipBlockedReadiness(),
        OwnershipReady(
          view(
            deadline: DateTime.now().toUtc().subtract(
              const Duration(seconds: 1),
            ),
          ),
        ),
      ]) {
        final (egress, seen) = await spyEgress(readiness: () => r);
        final p = envelope();
        await expectLater(
          egress.submit(p, await prep(egress, p)),
          throwsA(isA<V3Failure>()),
          reason: '$r',
        );
        expect(seen, isEmpty);
      }
    },
  );

  group('budget reservation / consumption', () {
    test('refusal returns the reservation; committed stays 0', () async {
      final budget = SliceSendBudget(
        maxRequests: 2,
        deadline: DateTime.now().toUtc().add(const Duration(minutes: 1)),
      );
      final (egress, seen) = await spyEgress(
        readiness: () => OwnershipReady(view(excluded: {'zz'})),
        budget: budget,
      );
      final p = FrozenPacket(
        kind: EgressKind.v3Envelope,
        route: 'community-ingest-v3',
        body: {'account_control_revision': '1', 'events': const []},
      );
      final prepared = await prep(egress, p);
      expect(budget.outstanding, 1);
      await expectLater(egress.submit(p, prepared), throwsA(isA<V3Failure>()));
      expect(budget.outstanding, 0);
      expect(budget.committed, 0);
      expect(seen, isEmpty);
    });

    test(
      'parallel reservations never exceed the limit; consume only at the sink',
      () async {
        final budget = SliceSendBudget(
          maxRequests: 2,
          deadline: DateTime.now().toUtc().add(const Duration(minutes: 1)),
        );
        final (egress, seen) = await spyEgress(budget: budget);
        final p = envelope();
        final a = await prep(egress, p), b = await prep(egress, p);
        await expectLater(prep(egress, p), throwsA(isA<V3Failure>()));
        await (await egress.submit(p, a)).response;
        await (await egress.submit(p, b)).response;
        expect(budget.committed, 2);
        expect(seen, hasLength(2));
      },
    );

    test(
      'deadline passed between reserve and commit consumes nothing',
      () async {
        var now = DateTime.now().toUtc();
        final budget = SliceSendBudget(
          maxRequests: 2,
          deadline: now.add(const Duration(seconds: 5)),
          clock: () => now,
        );
        final (egress, seen) = await spyEgress(budget: budget);
        final p = envelope();
        final a = await prep(egress, p);
        now = now.add(const Duration(seconds: 6));
        await expectLater(egress.submit(p, a), throwsA(isA<V3Failure>()));
        expect(budget.committed, 0);
        expect(budget.outstanding, 0);
        expect(seen, isEmpty);
      },
    );

    test(
      'control (ownership-status) reads are counted separately, never free',
      () async {
        final budget = SliceSendBudget(
          maxRequests: 1,
          maxControl: 2,
          deadline: DateTime.now().toUtc().add(const Duration(minutes: 1)),
        );
        final (egress, _) = await spyEgress(budget: budget);
        final read = FrozenPacket(
          kind: EgressKind.readControl,
          route: 'community-ingest-v3/ownership-status',
          body: {'protocol': 3},
        );
        for (var i = 0; i < 2; i++) {
          await (await egress.submit(read, await prep(egress, read))).response;
        }
        await expectLater(prep(egress, read), throwsA(isA<V3Failure>()));
        expect(budget.controlCommitted, 2);
        expect(budget.committed, 0);
      },
    );
  });

  group('publication fence / await injection', () {
    test(
      'a publisher waits for an in-progress commit window; the next sender sees it',
      () async {
        final order = <String>[];
        final entered = Completer<void>(), release = Completer<void>();
        final key = 'fence-${DateTime.now().microsecondsSinceEpoch}';
        final fence = PublicationFence.forDb(key);
        final sending = fence.exclusive(() async {
          order.add('send-window-open');
          entered.complete();
          await release.future;
          order.add('send-window-closed');
        });
        await entered.future;
        final publishing = fence.exclusive(() async => order.add('publish'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(order, [
          'send-window-open',
        ], reason: 'publish waits for the window');
        release.complete();
        await sending;
        await publishing;
        expect(order, ['send-window-open', 'send-window-closed', 'publish']);
      },
    );

    test(
      'publication committed BEFORE the final window rejects; AFTER it is in-flight',
      () async {
        // Readiness is read INSIDE the fence. Order 1: exclusion published first.
        var ready = OwnershipReady(view());
        final key = 'fence-${DateTime.now().microsecondsSinceEpoch}';
        final seen = <CommitPermit?>[];
        final egress = OwnershipEgress(
          sink: MockClient((r) async {
            seen.add(OwnershipEgress.debugActivePermit);
            return http.Response('{}', 200);
          }),
          origin: 'https://x.invalid',
          publicKey: 'p',
          readiness: () async => ready,
          fenceKey: key,
        );
        final p = envelope();
        final prepared = await prep(egress, p); // all async preparation done
        await PublicationFence.forDb(key).exclusive(() async {
          ready = OwnershipReady(view(excluded: {...excludedFor('r')}));
        });
        await expectLater(
          egress.submit(p, prepared),
          throwsA(isA<V3Failure>()),
        );
        expect(seen, isEmpty);
        // Order 2: submit first -> in-flight; a later publication does not undo it
        // and does not wait for the response (the fence is released).
        ready = OwnershipReady(view());
        final p2 = envelope();
        final sub = await egress.submit(p2, await prep(egress, p2));
        var published = false;
        await PublicationFence.forDb(
          key,
        ).exclusive(() async => published = true);
        expect(
          published,
          isTrue,
          reason: 'fence is free while the response is awaited',
        );
        await sub.response;
        expect(seen, hasLength(1));
      },
    );

    test(
      'after the raw submission a later publication does not block the response',
      () async {
        final gate = Completer<http.Response>();
        final key = 'fence-${DateTime.now().microsecondsSinceEpoch}';
        final egress = OwnershipEgress(
          sink: SpySink(<CommitPermit?>[], () => gate.future),
          origin: 'https://x.invalid',
          publicKey: 'p',
          readiness: () async => OwnershipReady(view()),
          fenceKey: key,
        );
        final p = envelope();
        final sub = await egress.submit(p, await prep(egress, p));
        var ran = false;
        await PublicationFence.forDb(key).exclusive(() async => ran = true);
        expect(ran, isTrue);
        gate.complete(http.Response('{}', 200));
        expect((await sub.response).statusCode, 200);
      },
    );
  });

  test(
    'V3Http adapter: status, ownership-status, envelope all enter the sink with a permit',
    () async {
      final seen = <CommitPermit?>[];
      final api = V3Http(
        origin: 'https://x.invalid',
        publicKey: 'p',
        client: SpySink(seen),
        token: ({rejected}) async => 't',
        current: () async => true,
      );
      await api.post('community-account/status', {'protocol': 1});
      await api.post('community-ingest-v3/ownership-status', {'protocol': 3});
      await api.post('community-ingest-v3', {
        'events': const [],
      }, compressed: true);
      await expectLater(
        api.post('community-ingest-v3/not-registered', {}),
        throwsA(isA<ArgumentError>()),
      );
      expect(seen, hasLength(3));
      expect(seen.every((p) => p != null), isTrue);
    },
  );

  group('D100-1 process-wide (native) publication fence', () {
    tearDown(() {
      PublicationFence.backend = null;
      PublicationFence.waitLimit = const Duration(seconds: 30);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NativePublicationBackend.channel, null);
    });

    test(
      'two engines (separate in-isolate mutexes) exclude each other through the native lease',
      () async {
        // Emulates the JVM singleton + file lock of OwnershipPublicationFence.java:
        // one holder at a time, shared by every "engine".
        String? holder;
        final calls = <String>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(NativePublicationBackend.channel, (
              call,
            ) async {
              final id = (call.arguments as Map)['lease_id'] as String;
              calls.add(call.method);
              if (call.method == 'ownershipPublicationAcquire') {
                if (holder != null && holder != id) return false;
                holder = id;
                return true;
              }
              if (call.method == 'ownershipPublicationRelease') {
                if (holder == id) holder = null;
                return null;
              }
              throw MissingPluginException();
            });
        PublicationFence.backend = const NativePublicationBackend();
        final engineA = PublicationFence.forDb(
          'engine-A-${DateTime.now().microsecondsSinceEpoch}',
        );
        final engineB = PublicationFence.forDb(
          'engine-B-${DateTime.now().microsecondsSinceEpoch}',
        );
        final order = <String>[];
        final entered = Completer<void>(), release = Completer<void>();
        final sending = engineA.exclusive(() async {
          order.add('A-open');
          entered.complete();
          await release.future;
          order.add('A-closed');
        });
        await entered.future;
        final publishing = engineB.exclusive(
          () async => order.add('B-publish'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(order, [
          'A-open',
        ], reason: 'the other engine waits on the native lease');
        release.complete();
        await sending;
        await publishing;
        expect(order, ['A-open', 'A-closed', 'B-publish']);
        expect(holder, isNull, reason: 'every window releases its lease');
        expect(
          calls.where((c) => c == 'ownershipPublicationRelease'),
          hasLength(2),
        );
      },
    );

    test(
      'an unreachable native backend FAILS CLOSED (no window, no send)',
      () async {
        PublicationFence.backend =
            const NativePublicationBackend(); // no channel handler
        final fence = PublicationFence.forDb(
          'closed-${DateTime.now().microsecondsSinceEpoch}',
        );
        var ran = false;
        await expectLater(
          fence.exclusive(() async => ran = true),
          throwsA(
            isA<V3Failure>().having(
              (e) => e.code,
              'code',
              'ownership_fence_unavailable',
            ),
          ),
        );
        expect(ran, isFalse);
        // and a later window still works once the backend is reachable again
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              NativePublicationBackend.channel,
              (call) async => true,
            );
        await fence.exclusive(() async => ran = true);
        expect(ran, isTrue);
      },
    );

    test(
      'a held native lock beyond the wait limit is busy, never taken over',
      () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              NativePublicationBackend.channel,
              (call) async => false,
            );
        PublicationFence.backend = const NativePublicationBackend();
        PublicationFence.waitLimit = const Duration(milliseconds: 50);
        var ran = false;
        await expectLater(
          PublicationFence.forDb(
            'busy-${DateTime.now().microsecondsSinceEpoch}',
          ).exclusive(() async => ran = true),
          throwsA(
            isA<V3Failure>().having(
              (e) => e.code,
              'code',
              'ownership_fence_busy',
            ),
          ),
        );
        expect(ran, isFalse);
      },
    );
  });
}

Set<String> excludedFor(String id) => {_key(id)};
String _key(String id) => v3SourceKey(id);
