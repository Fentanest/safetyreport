import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Shares only successful status reads in this isolate, across account and V3
/// transports. 30s bounds normal traffic for one connection to 2 reads/minute
/// (plus an unbound startup read), leaving room below the 30/min account limit.
/// No credentials/results are persisted; a different token/connection is a miss.
class StatusReadCache {
  StatusReadCache({DateTime Function()? now}) : now = now ?? DateTime.now;
  static final shared = StatusReadCache();
  static const ttl = Duration(seconds: 30);
  final DateTime Function() now;
  final _reads = <String, _Read>{};

  String? _control;
  void invalidate() => _reads.clear();

  /// Receipts can announce a changed ownership revision while a successful
  /// status is still warm. Identical control on every batch is not a change.
  void observeControl(Map value) {
    if (!value.containsKey('account_upload')) return;
    final next = jsonEncode(value['account_upload']);
    if (_control != null && _control != next) invalidate();
    _control = next;
  }

  Future<Map<String, Object?>> read({
    required String origin,
    required String publicKey,
    required String token,
    required String? connection,
    required Future<Map<String, Object?>> Function() load,
    void Function(DateTime)? onReceived,
  }) async {
    final key = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              origin.replaceFirst(RegExp(r'/+$'), ''),
              publicKey,
              token,
              connection ?? '',
            ]),
          ),
        )
        .toString();
    final at = now();
    _reads.removeWhere((_, r) => r.until != null && !at.isBefore(r.until!));
    var entry = _reads[key];
    if (entry == null) {
      entry = _Read();
      _reads[key] = entry;
      final own = entry;
      own.value = Future.sync(load).then(
        (value) {
          own.receivedAt = now();
          own.until = own.receivedAt!.add(ttl);
          return jsonEncode(value);
        },
        onError: (Object error, StackTrace stack) {
          if (identical(_reads[key], own)) _reads.remove(key);
          Error.throwWithStackTrace(error, stack);
        },
      );
    }
    // Every consumer gets its own map; callers cannot mutate another gate's
    // evidence. Invalidating also detaches in-flight reads from new callers.
    final value = await entry.value;
    onReceived?.call(entry.receivedAt!);
    return (jsonDecode(value) as Map).cast<String, Object?>();
  }

  static bool changesStatus(String route) => {
    'community-account/consent',
    'community-account/consent-revoke',
    'community-account/connections',
    'community-account/connections-rebind',
    'community-account/connections-revoke',
    'community-account/contributions-delete',
    'community-account/account-change-finish',
    'community-ingest-v3/attestation/session',
  }.contains(route);
}

class _Read {
  late Future<String> value;
  DateTime? receivedAt;
  DateTime? until;
}

/// A joined read may have originated in either transport. Each consumer maps
/// this back to its own public error type; no gate mistake becomes a cast error.
class StatusReadError implements Exception {
  StatusReadError(
    this.source,
    this.code,
    this.status,
    this.retryable,
    this.wait,
  );
  final Object source;
  final String code;
  final int? status;
  final bool retryable;
  final Duration? wait;
}
