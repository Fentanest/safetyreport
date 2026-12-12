import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final _uuidPattern = RegExp(
  r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}',
);

Object? normalizeTraceValue(Object? value) {
  if (value is String) {
    return value.replaceAll(_uuidPattern, '<uuid>');
  }
  if (value is Map) {
    final entries = value.entries.toList()
      ..sort((a, b) => a.key.toString().compareTo(b.key.toString()));
    return {
      for (final entry in entries)
        entry.key.toString(): normalizeTraceValue(entry.value),
    };
  }
  if (value is Iterable) {
    return [for (final item in value) normalizeTraceValue(item)];
  }
  return value;
}

class NativeChannelTrace {
  NativeChannelTrace(this._messenger, {Object? Function(MethodCall call)? reply})
    : _reply = reply;

  final TestDefaultBinaryMessenger _messenger;
  final Object? Function(MethodCall call)? _reply;
  final List<Map<String, Object?>> calls = [];
  final List<MethodChannel> _installed = [];

  void install(Iterable<String> channelNames) {
    for (final name in channelNames) {
      final channel = MethodChannel(name);
      _installed.add(channel);
      _messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add({
          'channel': name,
          'method': call.method,
          'args': normalizeTraceValue(call.arguments),
        });
        return _reply?.call(call);
      });
    }
  }

  void dispose() {
    for (final channel in _installed) {
      _messenger.setMockMethodCallHandler(channel, null);
    }
    _installed.clear();
  }
}

void expectJsonSnapshot(Object? actual, String name) {
  final file = File('test/refactor_baseline/snapshots/$name');
  if (!file.existsSync()) {
    fail(
      'missing snapshot ${file.path}\n'
      '${const JsonEncoder.withIndent('  ').convert(actual)}',
    );
  }
  final expected = jsonDecode(file.readAsStringSync());
  expect(jsonDecode(jsonEncode(actual)), expected);
}
