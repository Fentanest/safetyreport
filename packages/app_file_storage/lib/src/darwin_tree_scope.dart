import 'dart:async';

final _treeScope = Object();
List<int> get darwinTreePermits =>
    (Zone.current[_treeScope] as List<int>?) ?? const [];
Future<T> withDarwinTreePermit<T>(int permit, Future<T> Function() body) =>
    runZoned(
      body,
      zoneValues: {
        _treeScope: List<int>.unmodifiable([...darwinTreePermits, permit]),
      },
    );
