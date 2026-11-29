import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/services.dart'
    show PlatformException, MissingPluginException;

import '../community/reconfirmation/reconfirmation_record.dart'
    show reconfirmationKeys, reconfirmationMatch, reconfirmationUuid;
import 'app_storage_scope.dart';

/// Phone-only display for a known actual change. This key never participates
/// in proof, intake, server requests, support links or exported sharing data.
abstract final class OfficialAccountChangeDisplay {
  static const _displayStorageKey = 'official_account_change_display_v1';
  static const _storage = FlutterSecureStorage(
    aOptions: appSecureStorageOptions,
    iOptions: appIosSecureStorageOptions,
  );

  static Future<void> remember({
    required String changeId,
    required String previousUsername,
    required String targetUsername,
  }) async {
    final previous = previousUsername.trim().toLowerCase();
    final target = targetUsername.trim().toLowerCase();
    if (previous.isEmpty || target.isEmpty || previous == target) return;
    if (!reconfirmationMatch(reconfirmationUuid, changeId)) {
      throw const FormatException('official_account_change_display');
    }
    try {
      await _storage.write(
        key: _displayStorageKey,
        value: jsonEncode({
          'v': 1,
          'change_id': changeId,
          'previous_username': previousUsername,
        }),
      );
    } on PlatformException {
      // Optional display. The scoped change is independent of this value.
    } on MissingPluginException {
      // Some platforms have no local display store.
    }
  }

  static Future<String?> readPrevious(String? changeId) async {
    if (!reconfirmationMatch(reconfirmationUuid, changeId)) return null;
    try {
      final raw = await _storage.read(key: _displayStorageKey);
      if (raw == null) return null;
      final value = jsonDecode(raw);
      if (!reconfirmationKeys(value, {'v', 'change_id', 'previous_username'}) ||
          value is! Map ||
          value['v'] is! int ||
          value['v'] != 1 ||
          value['change_id'] != changeId ||
          value['previous_username'] is! String ||
          (value['previous_username'] as String).trim().isEmpty) {
        return null;
      }
      return value['previous_username'] as String;
    } on FormatException {
      return null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}
