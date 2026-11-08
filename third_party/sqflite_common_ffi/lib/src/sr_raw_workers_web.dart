// SR patch P7: raw workers are not supported on the web (no isolates there).
Map<String, Object?> srRawRegister(String hostId) =>
    throw UnsupportedError('sr_raw_unsupported');
Future<Object?> srRawStart(
  Map args, {
  required bool Function(String path) refused,
  required Object Function() quiescedError,
}) => throw UnsupportedError('sr_raw_unsupported');
Map<String, Object?> srRawSettle(Map args, String hostId) =>
    throw UnsupportedError('sr_raw_unsupported');
Future<Object?> srRawStop(Map args) =>
    throw UnsupportedError('sr_raw_unsupported');
void srRawForget(Map args) => throw UnsupportedError('sr_raw_unsupported');
Map<String, Object?> srRawStats() =>
    throw UnsupportedError('sr_raw_unsupported');

/// SR patch P9: no raw workers on the web.
void Function()? srRawChanged;
int srRawLoad() => 0;

/// SR patch P10: no raw workers on the web.
Future<Map<String, String>> srRawQuiesceAll() async => const {};

/// SR patch P9/P10: no raw workers on the web.
Map<String, String> srRawStates() => const {};
