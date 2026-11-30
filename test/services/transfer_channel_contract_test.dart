// S20 device defect (DEVICE-S20-PREVIEW-E2E): transferFenceCommunity was sent with no arguments and the plugin cast
// null to Map, so the community store never opened. The argument contract now lives in ONE Dart table
// (TransferChannel) mirrored by Kotlin TransferQuarantine.argumentKeys; this keeps the two equal and checks that the
// runner sends exactly those keys (the real Kotlin dispatch is exercised by PluginTransferDispatchTest).
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, Set<String>> _kotlinTable() {
  final source = File(
    'packages/app_file_storage/android/src/main/kotlin/com/fentanest/app_file_storage/TransferQuarantine.kt',
  ).readAsStringSync();
  final block = RegExp(
    r'val argumentKeys: Map<String, Set<String>> = mapOf\(([\s\S]*?)\n    \)',
  ).firstMatch(source)!.group(1)!;
  return {
    for (final m in RegExp(
      r'"(\w+)" to (?:setOf\(([^)]*)\)|emptySet\(\))',
    ).allMatches(block))
      m.group(1)!: {
        for (final k in RegExp(r'"(\w+)"').allMatches(m.group(2) ?? ''))
          k.group(1)!,
      },
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the Dart and Kotlin argument tables are the same', () {
    final kotlin = _kotlinTable();
    expect(kotlin, hasLength(14));
    expect(kotlin[TransferChannel.awaitCommunityFence], {'ticket'});
    expect(kotlin, TransferChannel.argumentKeys);
  });

  test('arguments() refuses an unknown method, a missing or an extra key', () {
    expect(TransferChannel.arguments(TransferChannel.fenceCommunity), isEmpty);
    expect(
      () => TransferChannel.arguments('transferOther'),
      throwsArgumentError,
    );
    expect(
      () => TransferChannel.arguments(TransferChannel.quarantineMove),
      throwsArgumentError,
    );
    expect(
      () => TransferChannel.arguments(TransferChannel.fenceCommunity, {'x': 1}),
      throwsArgumentError,
    );
  });

  test(
    'the runner sends every transfer call as a map with exactly its keys',
    () async {
      const channel = MethodChannel('com.fentanest.app_file_storage/files');
      final sent = <(String, Object?)>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            sent.add((call.method, call.arguments));
            return switch (call.method) {
              'transferEvidence' => {
                'formatVersion': 1,
                'decisive': {
                  for (final k in [
                    'controlFiles',
                    'nativeLedger',
                    'recordFamily',
                    'installationId',
                    'attestationKey',
                    'attestationSequence',
                    'nativeWorkState',
                  ])
                    k: 'unreadable',
                },
                'ledger': 'unreadable',
                'cRowMismatch': 'unreadable',
                'personalAccountChange': 'unreadable',
                'sharedFamily': {'state': 'absent', 'present': <String>[]},
                'quarantine': {'state': 'none', 'id': null, 'phase': null},
                'sharedDbIncarnation': {
                  'state': 'absent',
                  'value': null,
                  'reason': 'noSharedDb',
                },
              },
              _ => null,
            };
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      await TransferIntakeRunner(
        android: true,
        // D274: no confirmed restart (an absent no-backup root on this host).
        restartRequests: SharingRestartRequestStore(
          noBackupRoot:
              '${Directory.systemTemp.path}/no_restart_contract_absent',
        ),
      ).run();
      expect(
        sent.map((c) => c.$1),
        containsAll(['transferFenceCommunity', 'transferEvidence']),
      );
      for (final (method, arguments) in sent) {
        expect(
          arguments,
          isA<Map>(),
          reason: '$method is never sent without a map',
        );
        expect(
          (arguments as Map).keys.toSet(),
          TransferChannel.argumentKeys[method],
          reason: method,
        );
      }
    },
  );
}
