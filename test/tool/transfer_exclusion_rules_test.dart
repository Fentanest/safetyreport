// optlink-4.9.1 CREATION-SCOPE §6 T1 (D245/D247/D248/D251): the device-transfer exclusion is generated
// from the contract assets and wired into the manifest. Personal data keeps transferring (D245).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/transfer_family.g.dart';

const _rules = 'android/app/src/main/res/xml/data_extraction_rules.xml';
const _backup = 'android/app/src/main/res/xml/backup_rules.xml';

Set<String> _excluded(String xml, String section) {
  final body = section.isEmpty
      ? xml
      : RegExp('<$section>([\\s\\S]*?)</$section>').firstMatch(xml)!.group(1)!;
  const roots = {
    'database': 'databases/',
    'sharedpref': 'shared_prefs/',
    'file': 'files/',
    'root': '',
  };
  return {
    for (final m in RegExp(
      r'<exclude domain="([a-z]+)" path="([^"]+)" />',
    ).allMatches(body))
      '${roots[m.group(1)]!}${m.group(2)}',
  };
}

void main() {
  test('generated rules match the contract assets (no hand edits)', () async {
    final result = await Process.run('python3', [
      'tool/generate_transfer_exclusion.py',
      '--check',
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  });

  test(
    'the manifest wires both rule files; allowBackup=false alone is not relied on',
    () {
      final manifest = File(
        'android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();
      expect(
        manifest,
        contains('android:dataExtractionRules="@xml/data_extraction_rules"'),
      );
      expect(
        manifest,
        contains('android:fullBackupContent="@xml/backup_rules"'),
      );
    },
  );

  test(
    'device-transfer, cloud-backup and full-backup exclude every shared and secure-storage file',
    () {
      final xml = File(_rules).readAsStringSync();
      final expected = {...transferSharedFiles, ...transferSecureStorageFiles};
      expect(_excluded(xml, 'device-transfer'), expected);
      expect(_excluded(xml, 'cloud-backup'), expected);
      expect(_excluded(File(_backup).readAsStringSync(), ''), expected);
    },
  );

  test(
    'the shared family covers the community DB family, D247 native state and D251 publication receipts',
    () {
      expect(
        transferSharedFiles,
        containsAll([
          'databases/community.db',
          'databases/community.db-wal',
          'databases/community.db.publish-journal',
          'databases/community.db.publish-stage',
          'shared_prefs/community_native_work.xml',
          'shared_prefs/attestation_spike.xml',
          'shared_prefs/UserActionPublication.xml',
          'app_flutter/community_capture_retry.json',
        ]),
      );
      expect(
        transferSecureStorageFiles,
        contains('shared_prefs/FlutterSecureStorage.xml'),
      );
    },
  );

  test('personal data is never excluded or counted as shared (D245)', () {
    final all = {...transferSharedFiles, ...transferSecureStorageFiles};
    for (final personal in [
      'databases/standalone_reports.db',
      'shared_prefs/FlutterSharedPreferences.xml',
      'shared_prefs/NotificationWork.xml',
      'shared_prefs/NativeProcessingRecovery.xml',
    ]) {
      expect(all, isNot(contains(personal)), reason: personal);
    }
    final keys = {for (final (k, _) in transferSharedPrefsKeys) k};
    expect(
      keys,
      containsAll([
        'community_processing_identity_v1',
        'sharing_selected_v1',
        'user_action.items',
      ]),
    );
    for (final personal in [
      'standaloneUsername',
      'standaloneToken',
      'notifications_history',
      'themeMode',
      'appMode',
    ]) {
      expect(keys, isNot(contains(personal)), reason: personal);
    }
  });
}
