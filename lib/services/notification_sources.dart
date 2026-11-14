import 'package:shared_preferences/shared_preferences.dart';

import 'app_prefs_keys.dart';

enum NotificationSource { official, kakao, sms }

/// One preference write keeps Kakao and SMS mutually exclusive for the listener.
class NotificationSources {
  // Kotlin SmsRecognitionDiagnostics.LAST_AT uses the Flutter prefix.
  static const smsRecognitionLastAtKey = 'smsRecognitionLastAt';

  static Future<DateTime?> lastRecognizedSmsAt() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final at = prefs.getInt(smsRecognitionLastAtKey);
    return at == null ? null : DateTime.fromMillisecondsSinceEpoch(at);
  }

  final bool official;
  final NotificationSource? message;

  const NotificationSources({
    this.official = true,
    this.message = NotificationSource.kakao,
  });

  bool enabled(NotificationSource source) =>
      source == NotificationSource.official ? official : message == source;

  NotificationSources changed(NotificationSource source, bool enabled) =>
      NotificationSources(
        official: source == NotificationSource.official ? enabled : official,
        message: source == NotificationSource.official
            ? message
            : enabled
            ? source
            : message == source
            ? null
            : message,
      );

  String encode() => '${official ? 1 : 0}:${message?.name ?? 'none'}';

  static NotificationSources decode(String? raw) {
    if (raw == null) return const NotificationSources();
    final values = raw.split(':');
    if (values.length != 2 ||
        !const ['0', '1'].contains(values[0]) ||
        !const ['none', 'kakao', 'sms'].contains(values[1])) {
      throw const FormatException('Invalid notification sources');
    }
    return NotificationSources(
      official: values[0] == '1',
      message: switch (values[1]) {
        'kakao' => NotificationSource.kakao,
        'sms' => NotificationSource.sms,
        _ => null,
      },
    );
  }

  static Future<NotificationSources> load({bool isIOS = false}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (isIOS) {
      return NotificationSources(
        official: false,
        message: (prefs.getBool(AppPrefsKeys.iosSmsRecognitionEnabled) ?? true)
            ? NotificationSource.sms
            : null,
      );
    }
    return decode(prefs.getString(AppPrefsKeys.notificationSources));
  }

  Future<void> save({bool isIOS = false}) async {
    final prefs = await SharedPreferences.getInstance();
    if (isIOS && (official || message == NotificationSource.kakao)) {
      throw StateError('Unsupported iOS notification source');
    }
    final saved = isIOS
        ? await prefs.setBool(
            AppPrefsKeys.iosSmsRecognitionEnabled,
            enabled(NotificationSource.sms),
          )
        : await prefs.setString(AppPrefsKeys.notificationSources, encode());
    if (!saved) {
      throw StateError('Notification sources could not be saved');
    }
  }
}
