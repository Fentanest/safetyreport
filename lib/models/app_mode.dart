enum AppMode { server, standalone }

extension AppModeX on AppMode {
  static AppMode fromString(String? s) => AppMode.values.firstWhere(
        (m) => m.name == s,
        orElse: () => AppMode.server,
      );
}
