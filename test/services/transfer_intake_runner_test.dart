// optlink-4.9.1 F6 T2/T3 startup step: call order against the native quarantine, raw key record, shared-only
// key reset (personal untouched, D245), resume by phase, and failures surfaced (never folded).
import 'dart:convert';
import 'dart:io' show Directory, File;

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption.dart';
import 'package:safetyreport/services/legacy_transfer_evidence.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _channel = MethodChannel('com.fentanest.app_file_storage/files');

/// D274: no confirmed restart on this host (an empty no-backup root, not an unreadable one).
SharingRestartRequestStore _noRestart() => SharingRestartRequestStore(
  noBackupRoot: (Directory.systemTemp.createTempSync(
    'no_restart',
  )..deleteSync()).path,
);
const _id = '0f8fad5b-d9cb-469f-a165-70867728950e';

Map<String, Object?> _evidence({
  Set<String> present = const {},
  String decisive = 'absent',
  Map<String, Object?> quarantine = const {
    'state': 'none',
    'id': null,
    'phase': null,
  },
}) => {
  'version': 3,
  'sharedFiles': {
    for (final f in transferSharedFiles)
      f: present.contains(f)
          ? {'state': 'present', 'bytes': 10}
          : {'state': 'absent', 'bytes': null},
  },
  'decisive': {
    'nativeControlFamily': decisive,
    'ownerCreationRecord': decisive,
    'attestationSequence': decisive,
    'nativeWorkState': decisive,
  },
  'ledger': 'neverBound',
  'creationReceipt': present.contains('databases/community.db')
      ? {'state': 'present', 'rows': <Object>[]}
      : {'state': 'absent', 'rows': null},
  'quarantine': quarantine,
  'sharedDbIncarnation': {
    'state': 'absent',
    'value': null,
    'reason': 'noSharedDb',
  },
  'userRestart': {'state': 'none', 'id': null},
  'communityRows': {
    'state': 'absent',
    'authorityTable': null,
    'authority': null,
    'deletionPending': null,
    'creationReceipt': null,
  },
};

/// Review F6 P3-B: a secure storage whose read-back of a quarantine copy returns another value than was written.
class _MisreadingSecure extends FlutterSecureStorage {
  const _MisreadingSecure();
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    final value = await super.read(key: key);
    return key.startsWith('sr_transfer_quarantine_v1:')
        ? '$value-other'
        : value;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> calls;
  late List<Map> args;
  late Object? Function(String) answer;
  setUp(() {
    calls = [];
    args = [];
    answer = (_) => null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          calls.add(call.method);
          args.add((call.arguments as Map?) ?? const {});
          return answer(call.method);
        });
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null),
  );

  TransferIntakeRunner runner() => TransferIntakeRunner(
    newId: () => _id,
    android: true,
    restartRequests: _noRestart(),
    readPersonalChange: () async => TransferRead.absent,
  );

  for (final phase in ['transferEvidence', 'transferQuarantineMove']) {
    test('requires a new read if shared prefs change at $phase', () async {
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({
        if (phase == 'transferQuarantineMove')
          'community_schedule_failure': 'initial',
      });
      final prefs = await SharedPreferences.getInstance();
      answer = (method) async {
        if (method == phase) {
          await prefs.setString('community_schedule_failure', 'late');
        }
        if (method != 'transferEvidence') return null;
        return phase == 'transferQuarantineMove'
            ? _evidence(
                quarantine: {
                  'state': 'inProgress',
                  'id': _id,
                  'phase': 'moving',
                },
              )
            : _evidence();
      };
      final out = await runner().run();
      expect(out.failure, isA<PlatformException>()
          .having((e) => e.details, 'details', 'changedFamily'));
      expect(out.communityAllowed, isFalse);
      expect(out.canReobserveAtStartup, phase == 'transferEvidence');
      expect(calls, isNot(contains('transferQuarantineBegin')));
      expect(calls, isNot(contains('transferReleaseCommunityFence')));
      if (phase == 'transferEvidence') {
        expect(calls, isNot(contains('transferQuarantineMove')));
      } else {
        expect(calls, contains('transferQuarantineMove'));
      }
      expect(calls, isNot(contains('transferQuarantineRecordKeys')));
      expect(prefs.getString('community_schedule_failure'), 'late');
    });
  }

  test('a native transferQuarantineMove refusal before mutation can be read again', () async {
    SharedPreferences.setMockInitialValues({'community_schedule_failure': 'old'});
    answer = (method) {
      if (method == 'transferQuarantineMove') {
        throw PlatformException(code: 'RECOVERY_SOURCE', details: 'changedFamily');
      }
      if (method != 'transferEvidence') return null;
      return _evidence(
        quarantine: {'state': 'inProgress', 'id': _id, 'phase': 'moving'},
      );
    };
    final out = await runner().run();
    expect(out.canReobserveAtStartup, isTrue);
    expect(out.evidence, isNull);
    expect(calls, contains('transferQuarantineMove'));
    expect(calls, isNot(contains('transferQuarantineBegin')));
    expect(calls, isNot(contains('transferQuarantineRecordKeys')));
    expect(calls, isNot(contains('transferReleaseCommunityFence')));
  });

  test('a resumed move that already mutated keeps the fence on a later changedFamily', () async {
    SharedPreferences.setMockInitialValues({'community_schedule_failure': 'old'});
    FlutterSecureStorage.setMockInitialValues({});
    answer = (method) {
      if (method == 'transferQuarantineRecordKeys') {
        throw PlatformException(code: 'RECOVERY_SOURCE', details: 'changedFamily');
      }
      return method == 'transferEvidence'
          ? _evidence(
              quarantine: {'state': 'inProgress', 'id': _id, 'phase': 'moving'},
            )
          : null;
    };
    final out = await runner().run();
    expect(out.canReobserveAtStartup, isFalse);
    expect(out.evidence, isNotNull);
    expect(calls, contains('transferQuarantineMove'));
    expect(calls, isNot(contains('transferQuarantineBegin')));
    expect(calls, isNot(contains('transferReleaseCommunityFence')));
  });

  test('changed native inputs at a read-only release can be observed again', () async {
    SharedPreferences.setMockInitialValues({});
    answer = (method) {
      if (method == 'transferReleaseCommunityFence') {
        throw PlatformException(code: 'RECOVERY_SOURCE', details: 'changedFamily');
      }
      return method == 'transferEvidence' ? _evidence() : null;
    };
    final out = await runner().run();
    expect(out.canReobserveAtStartup, isTrue);
    expect(out.evidence, isNull);
    expect(calls, ['transferFenceCommunity', 'transferEvidence', 'transferReleaseCommunityFence']);
  });

  test(
    'structural evidence failure retains the fence and emits one closed mask',
    () async {
      SharedPreferences.setMockInitialValues({});
      final lines = <String>[];
      final savedSink = RuntimeDiagnostics.sink;
      final savedEnabled = RuntimeDiagnostics.enabled;
      RuntimeDiagnostics.sink = lines.add;
      RuntimeDiagnostics.enabled = true;
      try {
        answer = (method) {
          if (method == 'transferEvidence') {
            throw PlatformException(
              code: 'RECOVERY_SOURCE',
              details: 'unsafePath',
              message: 'private file path',
            );
          }
          return null;
        };
        final result = await runner().run();
        expect(result.communityAllowed, isFalse);
        expect(result.decision, isA<TransferUnresolved>());
        expect(calls, ['transferFenceCommunity', 'transferEvidence']);
        final line = lines.single;
        expect(line, isNot(contains('private file path')));
        final record = jsonDecode(line.substring('SR_U2 '.length)) as Map;
        expect(record['failure_mask'], 1 << 8);
        expect(record['phase'], 'ledger_not_read');
        expect(record['stage'], 'error');
        expect(
          () => RuntimeDiagnostics.emit(
            RuntimeDiagEvent.bootstrap,
            RuntimeDiagStage.error,
            failureMask: 1 << 16,
          ),
          throwsArgumentError,
        );
      } finally {
        RuntimeDiagnostics.sink = savedSink;
        RuntimeDiagnostics.enabled = savedEnabled;
      }
    },
  );

  test(
    'resumed quarantine: a copy that does not read back the same value stops before record: nothing reset, fence kept',
    () async {
      SharedPreferences.setMockInitialValues({
        'community_processing_identity_v1': 'old-phone',
      });
      FlutterSecureStorage.setMockInitialValues({'community_session_v1': 's'});
      answer = (m) => m == 'transferEvidence'
          ? _evidence(
              present: {'databases/community.db'},
              quarantine: {
                'state': 'inProgress',
                'id': _id,
                'phase': 'moving',
              },
            )
          : null;
      final out = await TransferIntakeRunner(
        newId: () => _id,
        android: true,
        secure: const _MisreadingSecure(),
        restartRequests: _noRestart(),
        readPersonalChange: () async => TransferRead.absent,
      ).run();
      expect(
        out.failure,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'secure_quarantine_copy_unconfirmed',
        ),
      );
      expect(out.communityAllowed, isFalse);
      expect(
        calls,
        [
          'transferFenceCommunity',
          'transferEvidence',
          'transferQuarantineMove',
        ],
        reason:
            'no begin, no record, no reset, no complete, and the fence is not released',
      );
      expect(
        (await const FlutterSecureStorage().readAll())['community_session_v1'],
        's',
        reason:
            'the original stays until a confirmed copy exists; the next start resumes',
      );
      expect(
        (await SharedPreferences.getInstance()).getString(
          'community_processing_identity_v1',
        ),
        'old-phone',
      );
    },
  );

  test(
    'CS25 copied shared files: issue 151 never calls transferQuarantineBegin, releases fence as NotTransferred',
    () async {
      SharedPreferences.setMockInitialValues({
        'community_processing_identity_v1': 'old-phone',
        'sharing_selected_v1': true,
        'standaloneUsername': 'personal-kept',
        'themeMode': 'dark',
      });
      FlutterSecureStorage.setMockInitialValues({
        'community_session_v1': 's',
        'community_consent_history_v1:acct': 'h',
        'standalone_password': 'personal-secure-kept',
      });
      answer = (m) => m == 'transferEvidence'
          ? _evidence(present: {'databases/community.db'})
          : null;
      final out = await runner().run();
      expect(out.failure, isNull, reason: "${out.failure}");
      expect(out.communityAllowed, isTrue);
      expect(out.decision, isA<NotTransferred>());
      expect(calls, [
        'transferFenceCommunity',
        'transferEvidence',
        'transferReleaseCommunityFence',
      ]);
      expect(args.last['allowSharedWork'], isTrue);
      expect(calls, isNot(contains('transferQuarantineBegin')));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys(), {
        'community_processing_identity_v1',
        'sharing_selected_v1',
        'standaloneUsername',
        'themeMode',
      }, reason: 'no keys are deleted or moved when T2/T3 is disabled');
      expect(await const FlutterSecureStorage().readAll(), {
        'community_session_v1': 's',
        'community_consent_history_v1:acct': 'h',
        'standalone_password': 'personal-secure-kept',
      });
    },
  );

  test(
    'CS29 historical in-progress moving quarantine: move → raw keys → reset shared keys only → complete',
    () async {
      SharedPreferences.setMockInitialValues({
        'community_processing_identity_v1': 'old-phone',
        'sharing_selected_v1': true,
        'standaloneUsername': 'personal-kept',
        'themeMode': 'dark',
      });
      FlutterSecureStorage.setMockInitialValues({
        'community_session_v1': 's',
        'community_consent_history_v1:acct': 'h',
        'standalone_password': 'personal-secure-kept',
      });
      answer = (m) => m == 'transferEvidence'
          ? _evidence(
              present: {'databases/community.db'},
              quarantine: {
                'state': 'inProgress',
                'id': _id,
                'phase': 'moving',
              },
            )
          : null;
      final out = await runner().run();
      expect(out.failure, isNull, reason: "${out.failure}");
      expect(out.communityAllowed, isTrue);
      expect(out.decision, isA<TransferResume>());
      expect(calls, [
        'transferFenceCommunity',
        'transferEvidence',
        'transferQuarantineMove',
        'transferQuarantineRecordKeys',
        'transferQuarantineComplete',
        'transferReleaseCommunityFence',
      ]);
      expect(calls, isNot(contains('transferQuarantineBegin')));
      final recorded =
          jsonDecode(utf8.decode(args[3]['keys'] as Uint8List)) as Map;
      expect((recorded['prefs'] as Map).keys.toSet(), {
        'community_processing_identity_v1',
        'sharing_selected_v1',
      });
      expect((recorded['secure'] as Map).keys.toSet(), {
        'community_session_v1',
        'community_consent_history_v1:acct',
      });
      // Review F6 P3-3: no secret value in the on-disk record; the values stay Keystore-protected.
      final recordText = utf8.decode(args[3]['keys'] as Uint8List);
      expect(recordText, isNot(contains('"s"')));
      expect(recordText, isNot(contains('"h"')));
      expect((recorded['secure'] as Map)['community_session_v1'], {
        'keptIn': 'secureStorage',
        'key': TransferIntakeRunner.secureQuarantineKey(
          _id,
          'community_session_v1',
        ),
      });
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys(), {
        'standaloneUsername',
        'themeMode',
      }, reason: 'personal prefs untouched (D245)');
      expect(
        await const FlutterSecureStorage().readAll(),
        {
          'standalone_password': 'personal-secure-kept',
          TransferIntakeRunner.secureQuarantineKey(_id, 'community_session_v1'):
              's',
          TransferIntakeRunner.secureQuarantineKey(
            _id,
            'community_consent_history_v1:acct',
          ): 'h',
        },
        reason:
            'originals reset, raw values kept under the quarantine namespace, personal untouched',
      );
    },
  );

  test(
    'CS26 only shared prefs keys came along: issue 151 never initiates keys-only quarantine',
    () async {
      SharedPreferences.setMockInitialValues({
        'community_gate_cache_v1': '{}',
        'appMode': 'standalone',
      });
      FlutterSecureStorage.setMockInitialValues({});
      answer = (m) => m == 'transferEvidence' ? _evidence() : null;
      final out = await runner().run();
      expect(out.decision, isA<NotTransferred>());
      expect(out.communityAllowed, isTrue);
      expect(calls, [
        'transferFenceCommunity',
        'transferEvidence',
        'transferReleaseCommunityFence',
      ]);
      expect(calls, isNot(contains('transferQuarantineBegin')));
      expect((await SharedPreferences.getInstance()).getKeys(), {
        'community_gate_cache_v1',
        'appMode',
      });
    },
  );

  test(
    'same phone (a decisive store present): nothing is quarantined or reset',
    () async {
      SharedPreferences.setMockInitialValues({'community_gate_cache_v1': '{}'});
      FlutterSecureStorage.setMockInitialValues({'community_session_v1': 's'});
      answer = (m) => m == 'transferEvidence'
          ? _evidence(present: {'databases/community.db'}, decisive: 'present')
          : null;
      final out = await runner().run();
      expect(out.decision, isA<NotTransferred>());
      expect(calls, [
        'transferFenceCommunity',
        'transferEvidence',
        'transferReleaseCommunityFence',
      ]);
      expect((await SharedPreferences.getInstance()).getKeys(), {
        'community_gate_cache_v1',
      });
    },
  );

  test('CS29 resume while moving: same id, no second begin', () async {
    SharedPreferences.setMockInitialValues({'community_gate_cache_v1': '{}'});
    FlutterSecureStorage.setMockInitialValues({});
    answer = (m) => m == 'transferEvidence'
        ? _evidence(
            decisive: 'present',
            quarantine: {'state': 'inProgress', 'id': _id, 'phase': 'moving'},
          )
        : null;
    await runner().run();
    expect(calls, [
      'transferFenceCommunity',
      'transferEvidence',
      'transferQuarantineMove',
      'transferQuarantineRecordKeys',
      'transferQuarantineComplete',
      'transferReleaseCommunityFence',
    ]);
    expect(args.skip(2).take(3).map((a) => a['id']).toSet(), {_id});
  });

  test(
    'CS29 resume after keys were recorded: never records again, only resets and completes',
    () async {
      SharedPreferences.setMockInitialValues({'community_gate_cache_v1': '{}'});
      FlutterSecureStorage.setMockInitialValues({});
      answer = (m) => m == 'transferEvidence'
          ? _evidence(
              quarantine: {
                'state': 'inProgress',
                'id': _id,
                'phase': 'keysRecorded',
              },
            )
          : null;
      await runner().run();
      expect(calls, [
        'transferFenceCommunity',
        'transferEvidence',
        'transferQuarantineComplete',
        'transferReleaseCommunityFence',
      ]);
      expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    },
  );

  test(
    'a failing resumed quarantine step is surfaced: community stays closed, keys untouched, next start resumes',
    () async {
      SharedPreferences.setMockInitialValues({'community_gate_cache_v1': '{}'});
      FlutterSecureStorage.setMockInitialValues({});
      answer = (m) => switch (m) {
        'transferEvidence' => _evidence(
          present: {'databases/community.db'},
          quarantine: {'state': 'inProgress', 'id': _id, 'phase': 'moving'},
        ),
        'transferQuarantineMove' => throw PlatformException(
          code: 'FILE_STORAGE',
        ),
        _ => null,
      };
      final out = await runner().run();
      expect(out.communityAllowed, isFalse);
      expect(out.failure, isA<PlatformException>());
      expect(
        calls.last,
        'transferQuarantineMove',
        reason: 'the fence is NOT released after a failure',
      );
      expect((await SharedPreferences.getInstance()).getKeys(), {
        'community_gate_cache_v1',
      });
    },
  );

  test(
    'evidence read failure or malformed reply is never "not transferred"',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      answer = (m) => m == 'transferEvidence'
          ? throw PlatformException(code: 'FILE_STORAGE')
          : null;
      final failed = await runner().run();
      expect(failed.decision, isA<TransferUnresolved>());
      expect(failed.communityAllowed, isFalse);
      answer = (m) => m == 'transferEvidence' ? {'version': 3} : null;
      final malformed = await runner().run();
      expect(malformed.decision, isA<TransferUnresolved>());
      expect(malformed.communityAllowed, isFalse);
    },
  );

  test(
    'iOS: the boundary is not established, nothing is decided or moved',
    () async {
      final out = await TransferIntakeRunner(android: false).run();
      expect(out.decision, isA<TransferUnresolved>());
      expect(calls, isEmpty);
    },
  );

  test(
    'main runs T2/T3 before every shared consumer and closes the community side when it did not finish',
    () {
      final main = File('lib/main.dart').readAsStringSync();
      final body = main.substring(main.indexOf('_mainWithoutWorkLog() async'));
      final personal = body.indexOf('await reportProvider.init()');
      final firstFrame = body.indexOf('runApp(const StartupLoadingApp())');
      final shared = body.indexOf('return () => CommunityAssembly.startForeground(');
      expect(
        firstFrame,
        greaterThan(body.indexOf('SecureStorageMigration.checkReady()')),
      );
      expect(personal, greaterThan(firstFrame));
      expect(shared, greaterThan(personal));
      expect(body.indexOf('unawaited(gate.refreshPersonal())'), inInclusiveRange(personal, shared));
      // D204: main no longer reserves the sharing status check for every phone; it follows the sharing judgment.
      expect(body, isNot(contains('NativeWorkScheduler.ensureStatusCheck()')));
      expect(body.substring(0, shared), isNot(contains('CommunityStore.open()')));
      final assembly = File('lib/community/community_assembly.dart').readAsStringSync();
      final startup = assembly.substring(assembly.indexOf('static Future<void> startForeground('));
      final recorded = startup.indexOf('MainProcessTransferEvidence.record(transfer)');
      expect(recorded, greaterThan(startup.indexOf('if (!transfer.communityAllowed)')));
      expect(startup.indexOf('return openStartupStore('), greaterThan(recorded));
    },
  );

  test(
    'the community fence is set before T2 and stays when it cannot be set or released',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      answer = (m) => m == 'transferFenceCommunity'
          ? throw PlatformException(code: 'FILE_STORAGE')
          : null;
      final noFence = await runner().run();
      expect(noFence.communityAllowed, isFalse);
      expect(calls, [
        'transferFenceCommunity',
      ], reason: 'no T2 read without the fence');
      calls.clear();
      answer = (m) => switch (m) {
        'transferEvidence' => _evidence(decisive: 'present'),
        'transferReleaseCommunityFence' => throw PlatformException(
          code: 'FILE_STORAGE',
        ),
        _ => null,
      };
      final notReleased = await runner().run();
      expect(notReleased.decision, isA<NotTransferred>());
      expect(
        notReleased.communityAllowed,
        isFalse,
        reason: 'an unreleased fence keeps the community side closed',
      );
    },
  );

  test(
    'complete quarantine: the outcome keeps the decided evidence and the manifest records read next to it',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      const manifests = [
        {'state': 'absent', 'value': null, 'reason': 'noSharedDb'},
      ];
      answer = (m) => switch (m) {
        'transferEvidence' => _evidence(
          decisive: 'present',
          quarantine: {'state': 'complete', 'id': _id, 'phase': null},
        ),
        'transferManifestIncarnations' => manifests,
        _ => null,
      };
      final out = await runner().run();
      expect(out.decision, isA<NotTransferred>());
      expect(out.failure, isNull);
      expect(out.communityAllowed, isTrue);
      expect(out.evidence, isNotNull);
      expect(out.evidence!.quarantine, TransferQuarantineState.complete);
      expect(out.manifestIncarnations, manifests);
      expect(out.manifestFailure, isNull);
      expect(calls, [
        'transferFenceCommunity',
        'transferEvidence',
        'transferManifestIncarnations',
        'transferReleaseCommunityFence',
      ]);
      expect(args[2], isEmpty, reason: 'no-argument call is still a map');
      // The outcome feeds the adapter directly (no re-read): D246 sees absent.
      final transfer = legacyTransferEvidenceFromF6(
        decision: out.decision,
        evidence: out.evidence,
        manifestIncarnations: out.manifestIncarnations,
        manifestFailure: out.manifestFailure,
      );
      expect(
        (transfer.quarantine as CompleteQuarantineManifests).incarnationsRead,
        RecoveryIntakeReadStatus.absent,
      );
    },
  );

  test(
    'a failing manifest read keeps the community open but rejects D246',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      answer = (m) => switch (m) {
        'transferEvidence' => _evidence(
          quarantine: {'state': 'complete', 'id': _id, 'phase': null},
        ),
        'transferManifestIncarnations' => throw PlatformException(
          code: 'FILE_STORAGE',
        ),
        _ => null,
      };
      final out = await runner().run();
      expect(
        out.communityAllowed,
        isTrue,
        reason: 'legacy-adoption input only',
      );
      expect(out.manifestFailure, isA<PlatformException>());
      expect(out.manifestIncarnations, isEmpty);
      final transfer = legacyTransferEvidenceFromF6(
        decision: out.decision,
        evidence: out.evidence,
        manifestIncarnations: out.manifestIncarnations,
        manifestFailure: out.manifestFailure,
      );
      expect(
        (transfer.quarantine as CompleteQuarantineManifests).incarnationsRead,
        RecoveryIntakeReadStatus.unreadable,
      );
    },
  );
}
